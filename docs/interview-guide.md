# Technical Interview Guide — FPGA DSP Accelerator (Fixed-Point FIR)

## 1. Architecture & Fixed-Point Decisions
- **Q1.15 Format**: Represents signed numbers in `[-1.0, +0.99996948]` using 16 bits (`1` sign bit + `15` fractional bits). Multiplying two Q1.15 values produces a `Q2.30` signed 32-bit product.
- **40-bit (`Q10.30`) Guard-Bit Accumulator**: Adding 8 integer guard bits above the 32-bit product guarantees zero internal accumulator overflow for up to `2^8 = 256` taps even under worst-case full-scale inputs and coefficients.
- **Round-Half-Up + Symmetric Saturation**: Before shifting right by 15 (`>>> 15`), adding `2^14 = 16384` rounds to the nearest LSB (reducing quantization error variance by 4× vs truncation). Saturation clamps overflowed sums to `+32767` / `-32768` rather than letting two's-complement wraparound inject catastrophic full-scale clicks into the signal.

## 2. Why Transposed-Form Pipelined FIR Beats Sequential & Direct-Form
- **Direct-form parallel FIR** multiplies delayed inputs `x[n-k] * h[k]` and sums all `N_TAPS` products in an adder tree of depth `log2(N_TAPS)`, lengthening the critical path as `N_TAPS` grows.
- **Transposed-form FIR (`fir_pipe_axis`)** broadcasts `x[n]` to all `N_TAPS` multipliers simultaneously and places a 40-bit register between EVERY tap adder: `acc[k] <= acc[k+1] + x[n]*h[k]`. Every single pipeline stage is strictly **1 multiplier + 1 adder**, keeping Fmax high (`110.29 MHz`) independent of tap count!
- **Measured Quartus Surprise**: `fir_seq_axis` only hit `81.99 MHz` (failing 100 MHz timing by `-2.196 ns`) because selecting `delay[tap_idx]` and `coeffs[tap_idx]` via 16:1 multiplexers added routing + LUT delay in series with the DSP multiplier. `fir_pipe_axis` removed those muxes and achieved `110.29 MHz` (`+0.933 ns` slack) — a **24.2× real throughput advantage (`110.29 MSPS` vs `4.56 MSPS`)**!

## 3. Real Bug Caught & Fixed During Verification
During randomized AXI4-Stream backpressure (`RANDOM_BP`) testing, `fir_seq_axis` duplicated output samples. Root cause: `m_axis_tvalid <= 1'b0` on `m_axis_tvalid && m_axis_tready` was checked only inside `ST_IDLE`. When a stalled output remained valid while `fir_seq_axis` moved into `ST_MAC` for the next sample, `m_axis_tvalid` stayed stuck high for 16 cycles! Moving the `if (m_axis_tvalid && m_axis_tready) m_axis_tvalid <= 1'b0;` handshake clear outside the FSM `case` statement eliminated the bug cleanly and brought all `1,601` checks to 0-LSB error.

## 4. Technical Interview Questions & Detailed Answers
1. **Why use a 40-bit accumulator for a 16-tap Q1.15 FIR instead of 32 bits?**
   Each product is 32 bits (`Q2.30`), and summing `N` products requires `ceil(log2(N))` extra integer guard bits (`4` bits for 16 taps; `8` bits for up to 256 taps) to prevent intermediate wraparound before the final saturation stage.
2. **Why is saturation preferred over wraparound in DSP hardware?**
   Wraparound turns `+1.01` into `-0.99` (a massive 2.0 full-scale discontinuity that injects wideband impulse noise across the entire spectrum). Saturation clips smoothly to `+0.99997`, confining distortion to gentle harmonic clipping.
3. **Explain the difference between Direct-Form and Transposed-Form FIR filters.**
   Direct-form delays the input `x[n]` and sums weighted delayed samples in a tree. Transposed-form broadcasts `x[n]` to all taps and delays the partial sums through registered adders—implementing the exact same transfer function `H(z)` with a constant 1-MAC critical path.
4. **How does `fir_pipe_axis` handle AXI4-Stream downstream backpressure (`m_axis_tready == 0`)?**
   `out_stall = m_axis_tvalid && !m_axis_tready` freezes both `s_axis_tready` (`= !out_stall`) and the entire transposed systolic pipeline simultaneously, ensuring zero dropped or duplicated samples.
5. **What is the group delay of a 16-tap symmetric linear-phase FIR filter?**
   `(N_TAPS - 1) / 2 = 7.5` samples, constant across all frequencies (zero phase distortion!).
6. **Why did `fir_pipe_axis` use 32 9-bit multipliers on Cyclone IV E for 16 taps?**
   Cyclone IV E's Embedded Multiplier blocks are counted in 9-bit elements; each 16×16 signed multiplier consumes two 9-bit elements (`16 taps × 2 = 32` elements).
7. **How could you cut the DSP count in half for a symmetric low-pass FIR?**
   Exploit `h[k] == h[N-1-k]` using a **folded direct-form pre-adder**: compute `(x[n-k] + x[n-(N-1-k)]) * h[k]`, cutting 16×16 multipliers from 16 down to 8 (matching modern Xilinx DSP48E1/E2 built-in pre-adders!).
8. **Why is `round-half-up` (`+ 2^14`) slightly biased, and what is the unbiased alternative?**
   Halfway values (`0.5`) always round toward `+∞`, creating a tiny `+0.5 LSB` DC offset on exact tie cases. **Convergent rounding (round-half-to-even)** checks if the discarded bits equal exact `0.5` and rounds to the nearest even LSB, giving zero statistical bias.
9. **What limits the stopband attenuation of a Q1.15 FIR filter?**
   Two factors: (a) the window function (Hamming gives ~53 dB theoretical sidelobe attenuation) and (b) coefficient quantization noise (`~6.02 × 16 ≈ 96 dB` floor for 16-bit Q1.15). Here the Hamming window dominates over Q1.15 quantization.
10. **Why did `fir_seq_axis` report a Quartus warning `constant value overflow` on `-16'sd32768`?**
    In Verilog/SystemVerilog, `-16'sd32768` is parsed as unary minus applied to positive `16'sd32768` (which exceeds `+32767` in 16 bits, though yielding the correct `0x8000` bit pattern). Writing `16'sh8000` avoids the literal sign-overflow warning cleanly.
11. **What happens if coefficients are updated via `cfg_wr_en` while a stream is active?**
    Coefficients change mid-convolution causing a brief `N_TAPS`-sample transient. For glitch-free dynamic updates in production, use double-buffered shadow coefficient registers swapped atomically on `TLAST`.
12. **How do you measure SNR accurately on a filtered sinusoid?**
    Account for the filter's exact linear-phase group delay (`(N_TAPS - 1)/2 = 7.5` samples) when aligning the clean reference waveform to the RTL output and discard the initial `N_TAPS` startup transient samples.
13. **Why is the sequential FIR faster to area-scale to 128 taps than the parallel FIR?**
    Sequential FIR always uses 1 DSP (2× 9-bit elements) regardless of tap count—only delay/coefficient RAM depth grows—whereas parallel FIR scales linearly (`2 * N_TAPS` 9-bit DSP elements).
14. **How would you pipeline `fir_seq_axis` to close 100 MHz timing?**
    Register the 16:1 delay-line and coefficient mux outputs before feeding the DSP multiplier (`1` extra pipeline stage -> `19` cycles/sample, pushing Fmax well above 120 MHz).
15. **How did you verify 0-LSB numerical agreement between Python and RTL?**
    `models/fir_golden.py` mirrors the exact integer arithmetic (`np.int64` dot product, `+ 16384`, arithmetic `>> 15`, clamp to `[-32768, 32767]`) and compares every single output sample from `vvp` against the golden vector across all 6 test suites (`1,601/1,601` exact matches).
