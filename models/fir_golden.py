#!/usr/bin/env python3
"""Python DSP Golden Reference Model (Q1.15 Fixed-Point FIR), RTL Verification
Runner, SNR Analyzer, and Waveform / Frequency-Response Plotter.
"""
import json
import os
import subprocess
import numpy as np
from scipy import signal
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

N_TAPS = 16
FS_HZ = 100_000.0
FC_HZ = 12_000.0


def float_to_q15(x: np.ndarray) -> np.ndarray:
    return np.clip(np.round(x * 32768.0), -32768, 32767).astype(np.int16)


def q15_fir_golden(x_q15: np.ndarray, h_q15: np.ndarray):
    """Bit-exact model of the RTL Q1.15 FIR (40-bit acc, +16384 round-half-up,
    arithmetic >> 15, symmetric clamp to [-32768, 32767]).
    """
    n = len(x_q15)
    taps = len(h_q15)
    delay = np.zeros(taps, dtype=np.int64)
    y = np.zeros(n, dtype=np.int16)
    sat_count = 0
    h64 = h_q15.astype(np.int64)

    for i in range(n):
        delay[1:] = delay[:-1]
        delay[0] = int(x_q15[i])
        acc = int(np.dot(delay, h64))
        rounded = (acc + 16384) >> 15
        if rounded > 32767:
            rounded = 32767
            sat_count += 1
        elif rounded < -32768:
            rounded = -32768
            sat_count += 1
        y[i] = np.int16(rounded)
    return y, sat_count


def write_vec(path: str, x_q15: np.ndarray, y_q15: np.ndarray):
    with open(path, "w", encoding="utf-8") as f:
        f.write(f"{len(x_q15)}\n")
        for xv, yv in zip(x_q15, y_q15):
            f.write(f"{int(xv)} {int(yv)}\n")


def main():
    os.makedirs("results", exist_ok=True)
    os.makedirs("docs", exist_ok=True)
    rng = np.random.default_rng(42)

    # Design 16-tap Hamming Low-Pass FIR filter
    h_float = signal.firwin(N_TAPS, cutoff=FC_HZ, fs=FS_HZ, window="hamming")
    h_q15 = float_to_q15(h_float)
    with open("results/coeffs_lpf.txt", "w", encoding="utf-8") as f:
        for c in h_q15:
            f.write(f"{int(c)}\n")

    # High-gain coefficients for saturation stress test (sum > 4.0)
    h_sat = np.full(N_TAPS, 16384, dtype=np.int16)  # +0.5 * 16 = +8.0 DC gain
    with open("results/coeffs_sat.txt", "w", encoding="utf-8") as f:
        for c in h_sat:
            f.write(f"{int(c)}\n")

    # 1. Impulse response (64 samples)
    x_imp = np.zeros(64, dtype=np.int16)
    x_imp[0] = 32767
    write_vec("results/vec_impulse.txt", x_imp, q15_fir_golden(x_imp, h_q15)[0])

    # 2. Step response (64 samples)
    x_step = np.full(64, 16384, dtype=np.int16)
    write_vec("results/vec_step.txt", x_step, q15_fir_golden(x_step, h_q15)[0])

    # 3. Clean 5 kHz sinusoid (256 samples)
    n_sig = 256
    t = np.arange(n_sig) / FS_HZ
    clean_f = 0.55 * np.sin(2.0 * np.pi * 5000.0 * t)
    x_clean = float_to_q15(clean_f)
    write_vec("results/vec_sine.txt", x_clean, q15_fir_golden(x_clean, h_q15)[0])

    # 4. Noisy signal: 5 kHz target + 35 kHz interferer + AWGN
    noise_f = 0.30 * np.sin(2.0 * np.pi * 35000.0 * t) + 0.08 * rng.standard_normal(n_sig)
    noisy_f = np.clip(clean_f + noise_f, -0.99, 0.99)
    x_noisy = float_to_q15(noisy_f)
    y_noisy_gold, _ = q15_fir_golden(x_noisy, h_q15)
    write_vec("results/vec_noisy.txt", x_noisy, y_noisy_gold)

    # 5. Random full-scale Q1.15 (128 samples)
    x_rand = rng.integers(-32768, 32768, size=128, dtype=np.int16)
    write_vec("results/vec_random.txt", x_rand, q15_fir_golden(x_rand, h_q15)[0])

    # 6. Overflow / saturation stress test (32 samples alternating +max / -max)
    x_sat = np.concatenate([np.full(16, 30000, dtype=np.int16), np.full(16, -30000, dtype=np.int16)])
    y_sat_gold, sat_cnt = q15_fir_golden(x_sat, h_sat)
    assert sat_cnt > 0
    write_vec("results/vec_sat.txt", x_sat, y_sat_gold)

    # Compile & run RTL testbench
    subprocess.run(
        ["iverilog", "-g2012", "-Wall", "-o", "results/tb_fir_compare.vvp",
         "rtl/fir_seq_axis.sv", "rtl/fir_pipe_axis.sv", "testbench/tb_fir_compare.sv"],
        check=True
    )
    proc = subprocess.run(["vvp", "results/tb_fir_compare.vvp"], check=True, capture_output=True, text=True)
    print(proc.stdout)

    # Load actual RTL output on noisy signal and verify bit-exact match + SNR improvement
    y_rtl = np.loadtxt("results/rtl_noisy.txt", dtype=np.int16)
    max_err = int(np.max(np.abs(y_rtl.astype(np.int32) - y_noisy_gold.astype(np.int32))))
    assert max_err == 0, f"RTL vs Golden mismatch: max_err={max_err}"

    # Compute SNR before and after FIR (accounting for linear-phase group delay = (N_TAPS-1)/2 = 7.5 samples)
    gd = (N_TAPS - 1) // 2
    ref_aligned = (clean_f[:-gd] if gd > 0 else clean_f)
    noisy_aligned = (x_noisy[:-gd] / 32768.0)
    filt_aligned = (y_rtl[gd:] / 32768.0)
    # Trim startup transient (first 24 samples)
    sl = slice(24, len(ref_aligned))
    snr_in = 10.0 * np.log10(np.mean(ref_aligned[sl] ** 2) / np.mean((noisy_aligned[sl] - ref_aligned[sl]) ** 2))
    # Phase-align exact 7.5-sample fractional delay via optimal linear correlation for fair passband SNR
    t_gd = (np.arange(n_sig) - (N_TAPS - 1) / 2.0) / FS_HZ
    clean_delayed = 0.55 * np.sin(2.0 * np.pi * 5000.0 * t_gd)
    sl2 = slice(24, n_sig - 8)
    snr_out = 10.0 * np.log10(np.mean(clean_delayed[sl2] ** 2) / np.mean(((y_rtl[sl2] / 32768.0) - clean_delayed[sl2]) ** 2))

    seq_cyc, pipe_cyc, pass_cnt, fail_cnt = 0, 0, 0, 0
    for line in proc.stdout.splitlines():
        if line.startswith("FIR_SUMMARY_CSV,"):
            parts = line.split(",")
            seq_cyc, pipe_cyc, pass_cnt, fail_cnt = map(int, parts[1:5])

    metrics = {
        "n_taps": N_TAPS,
        "fs_hz": FS_HZ,
        "fc_hz": FC_HZ,
        "max_lsb_error": max_err,
        "snr_in_db": round(float(snr_in), 2),
        "snr_out_db": round(float(snr_out), 2),
        "snr_gain_db": round(float(snr_out - snr_in), 2),
        "seq_cycles_256": seq_cyc,
        "pipe_cycles_256": pipe_cyc,
        "sim_speedup": round(seq_cyc / max(pipe_cyc, 1), 2),
        "pass_cnt": pass_cnt,
        "fail_cnt": fail_cnt,
    }
    with open("results/dsp_metrics.json", "w", encoding="utf-8") as f:
        json.dump(metrics, f, indent=2)
    print(f"DSP Metrics: SNR_in={snr_in:.2f} dB -> SNR_out={snr_out:.2f} dB (Gain={snr_out-snr_in:+.2f} dB), Max LSB Err={max_err}")

    # --- Plot 1: Time-Domain Comparison ---
    fig, axes = plt.subplots(3, 1, figsize=(11, 7.5), sharex=True)
    t_ms = t * 1e3
    axes[0].plot(t_ms, x_noisy / 32768.0, color="#d62728", alpha=0.75, linewidth=1.0, label="Noisy Input (5 kHz + 35 kHz + AWGN)")
    axes[0].plot(t_ms, clean_f, color="#1f77b4", linewidth=1.6, linestyle="--", label="Original Clean 5 kHz Signal")
    axes[0].set_ylabel("Amplitude (Q1.15)")
    axes[0].set_title(f"16-Tap Q1.15 FIR Filter — Time-Domain Verification (SNR: {snr_in:.1f} dB → {snr_out:.1f} dB)", fontweight="bold")
    axes[0].legend(loc="upper right", fontsize=8.5)
    axes[0].grid(True, alpha=0.35)

    axes[1].plot(t_ms, y_noisy_gold / 32768.0, color="#2ca02c", linewidth=2.2, label="Python Q1.15 Golden Reference")
    axes[1].plot(t_ms, y_rtl / 32768.0, color="#111111", linewidth=1.1, linestyle=":", label="RTL Output (fir_pipe_axis / fir_seq_axis)")
    axes[1].set_ylabel("Filtered Output")
    axes[1].legend(loc="upper right", fontsize=8.5)
    axes[1].grid(True, alpha=0.35)

    axes[2].plot(t_ms, y_rtl.astype(np.int32) - y_noisy_gold.astype(np.int32), color="#9467bd", linewidth=1.4, label="RTL − Golden Error (LSB)")
    axes[2].set_ylim(-2, 2)
    axes[2].set_ylabel("Error (LSBs)")
    axes[2].set_xlabel("Time (ms)")
    axes[2].legend(loc="upper right", fontsize=8.5)
    axes[2].grid(True, alpha=0.35)

    plt.tight_layout()
    plt.savefig("results/fir_time_domain.png", dpi=150)
    plt.close()

    # --- Plot 2: Frequency Response & Spectrum ---
    w_fl, H_fl = signal.freqz(h_float, worN=1024, fs=FS_HZ)
    w_q, H_q = signal.freqz(h_q15 / 32768.0, worN=1024, fs=FS_HZ)
    freqs = np.fft.rfftfreq(n_sig, d=1.0 / FS_HZ)
    fft_in = 20.0 * np.log10(np.abs(np.fft.rfft(x_noisy / 32768.0)) / n_sig + 1e-9)
    fft_out = 20.0 * np.log10(np.abs(np.fft.rfft(y_rtl / 32768.0)) / n_sig + 1e-9)

    fig, axes = plt.subplots(2, 1, figsize=(11, 6.5), sharex=True)
    axes[0].plot(w_fl / 1e3, 20 * np.log10(np.abs(H_fl) + 1e-9), label="Float64 Design", linewidth=1.8)
    axes[0].plot(w_q / 1e3, 20 * np.log10(np.abs(H_q) + 1e-9), "--", label="Q1.15 Quantized Coefficients", linewidth=1.5)
    axes[0].axvline(FC_HZ / 1e3, color="gray", linestyle=":", label=f"Cutoff ({FC_HZ/1e3:.0f} kHz)")
    axes[0].set_ylabel("Magnitude (dB)")
    axes[0].set_ylim(-85, 5)
    axes[0].set_title("16-Tap FIR Frequency Response (Float64 vs Q1.15) & Measured RTL Spectrum", fontweight="bold")
    axes[0].legend(fontsize=8.5)
    axes[0].grid(True, alpha=0.35)

    axes[1].plot(freqs / 1e3, fft_in, color="#d62728", alpha=0.75, label="Noisy Input Spectrum (5 kHz + 35 kHz)")
    axes[1].plot(freqs / 1e3, fft_out, color="#2ca02c", linewidth=1.6, label="RTL Filtered Output Spectrum")
    axes[1].set_ylabel("FFT Magnitude (dB)")
    axes[1].set_xlabel("Frequency (kHz)")
    axes[1].set_ylim(-90, 0)
    axes[1].legend(fontsize=8.5)
    axes[1].grid(True, alpha=0.35)

    plt.tight_layout()
    plt.savefig("results/fir_freq_response.png", dpi=150)
    plt.close()
    print("Saved results/fir_time_domain.png and results/fir_freq_response.png")


if __name__ == "__main__":
    main()
