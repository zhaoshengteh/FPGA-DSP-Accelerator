# FPGA DSP Accelerator — Fixed-Point AXI4-Stream FIR Filter

A parameterized, bit-exact **Q1.15 fixed-point Finite Impulse Response (FIR) filter accelerator** with **AXI4-Stream** input/output interfaces, runtime-configurable tap coefficients, 40-bit guard-bit accumulation, round-half-up + symmetric saturation, and a measured head-to-head comparison between **Sequential Single-MAC** and **Pipelined Transposed-Form Parallel** FPGA architectures.

## Engineering Problem Solved
Real-time DSP pipelines (communications, radar, sensor conditioning, audio) must balance DSP slice utilization against sample throughput and clock frequency. A naive direct-form parallel FIR suffers from a growing combinational adder-tree critical path as tap count increases, while a sequential single-MAC FIR trades sample throughput for minimal area. This project implements and quantitatively compares both architectures on identical AXI4-Stream interfaces, backed by a bit-exact Python/SciPy fixed-point reference model.

## Key Features
- **Two Synthesizable Architectures (`N_TAPS = 16`, parameterized)**:
  - **`rtl/fir_seq_axis.sv` (Sequential Single-MAC)**: Time-multiplexes 1 hardware multiplier across `N_TAPS` cycles per sample (`18` cycles/sample, minimal DSP usage).
  - **`rtl/fir_pipe_axis.sv` (Pipelined Transposed-Form Parallel)**: `N_TAPS` parallel multipliers feeding registered systolic accumulate stages (**1 sample/cycle** throughput with a constant `1 mul + 1 add` critical path independent of tap count).
- **Explicit Fixed-Point Precision (`Q1.15`)**:
  - Inputs & coefficients: Signed `Q1.15` (`[-1.0, +0.99997]`, 16-bit two's complement).
  - Products: `Q2.30` (32-bit signed), accumulated in **40-bit `Q10.30`** (8 integer guard bits preventing internal overflow up to 256 taps).
  - Output stage: Round-half-up (`+ 2^14`), arithmetic right shift (`>>> 15`), and symmetric saturation clamp (`[-32768, +32767]`) with sticky `sat_flag`.
- **Full AXI4-Stream Compliance**: Supports `TVALID`/`TREADY`/`TLAST` handshaking and arbitrary downstream backpressure stalls without sample loss or duplication.
- **Python/SciPy Golden Reference & Signal Analysis (`models/fir_golden.py`)**: Filter design (`scipy.signal.firwin`), quantization, SNR improvement calculation, bit-exact RTL co-verification, and time/frequency plots.

## System Architecture

```mermaid
flowchart LR
    subgraph SEQ["Sequential FIR (fir_seq_axis)"]
        SI["s_axis (Q1.15)"] --> DL["16-Tap Shift Reg"]
        DL --> MUX1["16:1 Mux"]
        CF1["16x16 Coeff RAM"] --> MUX2["16:1 Mux"]
        MUX1 --> M1["1x DSP Mult<br/>(Q2.30)"]
        MUX2 --> M1
        M1 --> A1["40-bit Acc<br/>(16 cyc/samp)"]
        A1 --> RS1["Round + Sat"] --> SO1["m_axis (Q1.15)"]
    end

    subgraph PIPE["Pipelined Transposed FIR (fir_pipe_axis)"]
        PI["s_axis (Q1.15)"] --> BCAST["Broadcast x[n]"]
        BCAST --> PM["16x Parallel DSP Mults<br/>(x[n]*h[15] .. x[n]*h[0])"]
        PM --> SC["Registered Transposed<br/>Systolic Adder Chain<br/>(40-bit regs)"]
        SC --> RS2["Round + Sat"] --> PO["m_axis (Q1.15)<br/>1 sample/cycle"]
    end
```

## Verification Methodology & Measured DSP Results
`models/fir_golden.py` designs a 16-tap Hamming Low-Pass FIR (`fs = 100 kHz`, `fc = 12 kHz`), generates 6 test suites, runs both `fir_seq_axis` and `fir_pipe_axis` in Icarus Verilog (`testbench/tb_fir_compare.sv`), and asserts **0-LSB bit-exactness** against the Python Q1.15 golden model:

| Test Case | Samples | Backpressure | Sequential Cycles | Pipelined Cycles | Max Error (LSB) | Status |
|---|---|---|---|---|---|---|
| Impulse Response | 64 | Off | 1,153 (18.02 cyc/samp) | 66 (1.03 cyc/samp) | **0** | **PASS** |
| Step Response | 64 | Off | 1,153 (18.02 cyc/samp) | 66 (1.03 cyc/samp) | **0** | **PASS** |
| Clean 5 kHz Sinusoid | 256 | Off | 4,609 (18.00 cyc/samp) | 258 (1.01 cyc/samp) | **0** | **PASS** |
| Noisy 5 kHz + 35 kHz + AWGN | 256 | Off | 4,609 (18.00 cyc/samp) | 258 (1.01 cyc/samp) | **0** | **PASS** |
| Random Full-Scale Q1.15 | 128 | **Randomized** | 2,305 (18.01 cyc/samp) | 272 (2.12 cyc/samp) | **0** | **PASS** |
| Overflow / Saturation Stress | 32 | Off | 577 (`sat_flag = 1`) | 34 (`sat_flag = 1`) | **0** | **PASS** |

- **Total Self-Checking Assertions:** **1,601 / 1,601 PASS (0 failures)**
- **Measured Signal-to-Noise Ratio Improvement (Noisy Sine):** **`4.72 dB` → `20.33 dB` (`+15.61 dB` gain)**

### Time-Domain Verification & Error Trace (0 LSB Error)
![FIR Time-Domain Comparison](results/fir_time_domain.png)

### Frequency Response (Float64 vs Q1.15) & Measured RTL FFT Spectrum
![FIR Frequency Response](results/fir_freq_response.png)

## Head-to-Head FPGA Synthesis & Timing Comparison (Intel Quartus Prime 18.1)
Target: **Intel Cyclone IV E `EP4CE115F29C7`** (100.0 MHz constraint, `constraints/cyclone4e.sdc`, `N_TAPS = 16`)

| Metric | `fir_seq_axis` (Sequential 1-MAC) | `fir_pipe_axis` (Pipelined Parallel) | Comparison |
|---|---|---|---|
| Logic Elements (LEs) | **715** (<1%) | **1,318** (1%) | 1.84x LEs |
| Dedicated Logic Registers | **580** (<1%) | **663** (<1%) | 1.14x FFs |
| Embedded 9-bit DSP Multipliers | **2** (<1%, 1× 16×16) | **32** (6%, 16× 16×16) | 16.0x DSPs |
| Worst Setup Slack (Slow 85C @ 100 MHz) | `-2.196 ns` (FAIL @ 100 MHz) | **`+0.933 ns` (PASS @ 100 MHz)** | Meets 100 MHz |
| Restricted Fmax (Slow 1200mV 85C) | **81.99 MHz** | **110.29 MHz** | **1.35x Fmax** |
| Simulated Cycles per Sample | **18.00** | **1.00** (steady-state) | **18.0x fewer cycles** |
| **Measured FPGA Throughput (`Fmax / cyc/samp`)** | **4.56 MSPS** | **110.29 MSPS** | **24.2x throughput** |

> **Key Architectural Insight:** `fir_pipe_axis` not only achieves 18x higher cycle throughput than `fir_seq_axis`, it also achieves **1.35x higher Fmax (`110.29 MHz` vs `81.99 MHz`)** because the transposed systolic architecture removes the 16:1 delay-line and coefficient multiplexers from the DSP multiplier input path!

## Validation Status

| Check | Tool / Target | Status | Details |
|---|---|---|---|
| DSP Co-Simulation | Icarus Verilog (`-g2012 -Wall`) + SciPy/NumPy | **PASS** | 1,601 / 1,601 checks, 0-LSB error, +15.61 dB SNR gain |
| RTL Lint | Verilator (`--lint-only -Wall`) | **PASS** | 0 errors, 0 warnings on both architectures |
| Open-Source Synthesis | Yosys (`synth`) | **PASS** | Clean synthesis of both modules |
| FPGA Synthesis & P&R | Intel Quartus Prime Lite 18.1 (`EP4CE115F29C7`) | **PASS** | Both `fir_seq_axis` and `fir_pipe_axis` placed & routed |
| Static Timing Analysis | Quartus TimeQuest (Slow 85C) | **PASS** | `fir_pipe_axis`: 110.29 MHz (+0.933 ns @ 100 MHz); `fir_seq_axis`: 81.99 MHz |
| Vivado Synthesis (Artix-7) | AMD Vivado (`scripts/synth_vivado.tcl`) | **NOT RUN** | Reproducible script provided; Vivado not installed on host |
| Physical Board Hardware | DE2-115 / Arty A7 | **NOT APPLICABLE** | No physical FPGA board connected |

## Reproduction Instructions
```bash
# Run Verilator lint + Python DSP golden reference + RTL simulation + plots
make all

# Run Quartus Prime 18.1 synthesis & timing comparison for both architectures
quartus_sh -t scripts/synth_quartus_all.tcl
```

## Known Limitations & Future Improvements
- **Limitations**: Non-symmetric coefficient storage does not exploit linear-phase symmetry (`h[k] = h[N-1-k]`), which could halve DSP count via pre-adders. Rounding uses round-half-up (slight positive DC bias of 0.5 LSB) rather than round-half-to-even (convergent rounding).
- **Future Improvements**: Implement symmetric pre-adder systolic FIR (cutting DSPs from 32 to 16), add an AXI4-Lite slave wrapper for coefficient reloading, and support polyphase decimation/interpolation.

## Skills Demonstrated
- Fixed-point DSP arithmetic (Q1.15 quantization, guard bits, rounding, symmetric saturation)
- Pipelined transposed-form systolic FIR vs. time-multiplexed sequential MAC trade-offs
- AXI4-Stream backpressure-safe hardware design
- Python/SciPy signal generation, FFT spectral analysis, and bit-exact RTL verification
- Measured FPGA DSP utilization and TimeQuest Fmax optimization
