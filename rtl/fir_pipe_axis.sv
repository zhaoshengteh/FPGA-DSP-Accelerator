// =============================================================================
// Module: fir_pipe_axis
// Description: Pipelined Transposed-Form Parallel FIR Filter with AXI4-Stream
//              input/output, 1 sample/cycle peak throughput, Q1.15 fixed-point
//              datapath, 40-bit registered accumulate stages, round-half-up +
//              symmetric saturation, and full downstream backpressure support.
//
// Transposed FIR recurrence (single multiplier + adder per clock period):
//   Stage k (for k = N_TAPS-1 down to 1):
//     acc[k] <= (k == N_TAPS-1) ? (x_in * h[N_TAPS-1]) : (acc[k+1] + x_in * h[k])
//   Output Stage 0:
//     acc[0] <= acc[1] + x_in * h[0]
//   Result y[n] = round_sat(acc[0]) matches direct-form sum_{k=0}^{N-1} h[k]*x[n-k]
//   bit-for-bit with constant critical path independent of N_TAPS!
// =============================================================================
`timescale 1ns / 1ps

module fir_pipe_axis #(
    parameter int N_TAPS = 16
) (
    input  logic        aclk,
    input  logic        aresetn,

    // Runtime coefficient write interface (Q1.15 signed)
    input  logic                       cfg_wr_en,
    input  logic [$clog2(N_TAPS)-1:0]  cfg_addr,
    input  logic signed [15:0]         cfg_wdata,

    // AXI4-Stream Slave Input (Q1.15 signed sample)
    input  logic                       s_axis_tvalid,
    output logic                       s_axis_tready,
    input  logic signed [15:0]         s_axis_tdata,
    input  logic                       s_axis_tlast,

    // AXI4-Stream Master Output (Q1.15 signed filtered sample)
    output logic                       m_axis_tvalid,
    input  logic                       m_axis_tready,
    output logic signed [15:0]         m_axis_tdata,
    output logic                       m_axis_tlast,

    // Status
    output logic                       sat_flag
);
    logic signed [15:0] coeffs [0:N_TAPS-1];
    logic signed [39:0] stage_acc [0:N_TAPS-1];

    // Output register stage for clean AXI-Stream backpressure & timing
    logic               pipe_vld_s1;
    logic               pipe_last_s1;

    wire out_stall    = m_axis_tvalid && !m_axis_tready;
    assign s_axis_tready = !out_stall;
    wire fire_in      = s_axis_tvalid && s_axis_tready;

    // Parallel products (maps to N_TAPS DSP multipliers)
    logic signed [31:0] prods [0:N_TAPS-1];
    always_comb begin
        for (int k = 0; k < N_TAPS; k++) begin
            prods[k] = s_axis_tdata * coeffs[k];
        end
    end

    // Rounding + saturation on stage_acc[0]
    /* verilator lint_off UNUSEDSIGNAL */
    wire signed [39:0] acc_rnd = stage_acc[0] + 40'sd16384;
    /* verilator lint_on UNUSEDSIGNAL */
    wire signed [24:0] acc_shf = acc_rnd[39:15];

    logic signed [15:0] out_clamped;
    logic               out_sat;
    always_comb begin
        if (acc_shf > 25'sd32767) begin
            out_clamped = 16'sh7FFF;
            out_sat     = 1'b1;
        end else if (acc_shf < -25'sd32768) begin
            out_clamped = -16'sd32768;
            out_sat     = 1'b1;
        end else begin
            out_clamped = acc_shf[15:0];
            out_sat     = 1'b0;
        end
    end

    always_ff @(posedge aclk or negedge aresetn) begin
        if (!aresetn) begin
            pipe_vld_s1   <= 1'b0;
            pipe_last_s1  <= 1'b0;
            m_axis_tvalid <= 1'b0;
            m_axis_tdata  <= 16'sd0;
            m_axis_tlast  <= 1'b0;
            sat_flag      <= 1'b0;
            for (int k = 0; k < N_TAPS; k++) begin
                stage_acc[k] <= 40'sd0;
                coeffs[k]    <= (k == 0) ? 16'sh7FFF : 16'sd0;
            end
        end else begin
            if (cfg_wr_en) begin
                coeffs[cfg_addr] <= cfg_wdata;
            end

            if (!out_stall) begin
                // Stage 1: Transposed systolic MAC update on each accepted input sample
                if (fire_in) begin
                    stage_acc[N_TAPS-1] <= {{8{prods[N_TAPS-1][31]}}, prods[N_TAPS-1]};
                    for (int k = 0; k < N_TAPS - 1; k++) begin
                        stage_acc[k] <= stage_acc[k+1] + {{8{prods[k][31]}}, prods[k]};
                    end
                end
                pipe_vld_s1  <= fire_in;
                pipe_last_s1 <= fire_in ? s_axis_tlast : 1'b0;

                // Stage 2: Round, saturate, and register AXI4-Stream output
                m_axis_tvalid <= pipe_vld_s1;
                if (pipe_vld_s1) begin
                    m_axis_tdata <= out_clamped;
                    m_axis_tlast <= pipe_last_s1;
                    if (out_sat) sat_flag <= 1'b1;
                end
            end
        end
    end

endmodule
