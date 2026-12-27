// =============================================================================
// Module: fir_seq_axis
// Description: Sequential (Time-Multiplexed) Single-MAC Parameterized FIR
//              Filter with AXI4-Stream input/output, Q1.15 fixed-point datapath,
//              40-bit guard-bit accumulator, round-half-up + symmetric
//              saturation, and runtime-configurable tap coefficients.
// =============================================================================
`timescale 1ns / 1ps

module fir_seq_axis #(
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
    localparam int TAP_W = $clog2(N_TAPS);

    logic signed [15:0] coeffs [0:N_TAPS-1];
    logic signed [15:0] delay  [0:N_TAPS-1];

    typedef enum logic [1:0] {
        ST_IDLE   = 2'd0,
        ST_MAC    = 2'd1,
        ST_OUTPUT = 2'd2
    } state_t;

    state_t             state;
    logic [TAP_W:0]     tap_idx;
    logic signed [39:0] acc;
    logic               lat_tlast;

    // Single shared multiplier (maps to 1 DSP block)
    wire signed [31:0] prod = delay[tap_idx[TAP_W-1:0]] * coeffs[tap_idx[TAP_W-1:0]];
    wire signed [39:0] acc_next = acc + {{8{prod[31]}}, prod};

    // Round-half-up (add 0.5 LSB = 2^14) and arithmetic right shift by 15
    /* verilator lint_off UNUSEDSIGNAL */
    wire signed [39:0] acc_rnd  = acc + 40'sd16384;
    /* verilator lint_on UNUSEDSIGNAL */
    wire signed [24:0] acc_shf  = acc_rnd[39:15];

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

    assign s_axis_tready = (state == ST_IDLE);

    always_ff @(posedge aclk or negedge aresetn) begin
        if (!aresetn) begin
            state         <= ST_IDLE;
            tap_idx       <= '0;
            acc           <= 40'sd0;
            lat_tlast     <= 1'b0;
            m_axis_tvalid <= 1'b0;
            m_axis_tdata  <= 16'sd0;
            m_axis_tlast  <= 1'b0;
            sat_flag      <= 1'b0;
            for (int i = 0; i < N_TAPS; i++) begin
                delay[i]  <= 16'sd0;
                coeffs[i] <= (i == 0) ? 16'sh7FFF : 16'sd0; // Default unity impulse
            end
        end else begin
            if (cfg_wr_en) begin
                coeffs[cfg_addr] <= cfg_wdata;
            end

            // Deassert m_axis_tvalid in ANY state as soon as downstream accepts the beat
            if (m_axis_tvalid && m_axis_tready) begin
                m_axis_tvalid <= 1'b0;
            end

            case (state)
                ST_IDLE: begin
                    if (s_axis_tvalid && s_axis_tready) begin
                        // Shift delay line and latch new sample
                        delay[0] <= s_axis_tdata;
                        for (int i = 1; i < N_TAPS; i++) begin
                            delay[i] <= delay[i-1];
                        end
                        lat_tlast <= s_axis_tlast;
                        tap_idx   <= '0;
                        acc       <= 40'sd0;
                        state     <= ST_MAC;
                    end
                end

                ST_MAC: begin
                    acc <= acc_next;
                    if (tap_idx == N_TAPS[TAP_W:0] - 1) begin
                        state <= ST_OUTPUT;
                    end else begin
                        tap_idx <= tap_idx + 1'b1;
                    end
                end

                ST_OUTPUT: begin
                    if (!m_axis_tvalid || m_axis_tready) begin
                        m_axis_tvalid <= 1'b1;
                        m_axis_tdata  <= out_clamped;
                        m_axis_tlast  <= lat_tlast;
                        if (out_sat) sat_flag <= 1'b1;
                        state <= ST_IDLE;
                    end
                end

                default: state <= ST_IDLE;
            endcase
        end
    end

endmodule
