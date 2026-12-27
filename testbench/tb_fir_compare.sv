// =============================================================================
// Testbench: tb_fir_compare
// Description: Self-checking testbench exercising BOTH fir_seq_axis (Sequential
//              Single-MAC) and fir_pipe_axis (Pipelined Transposed Parallel) on
//              Python-generated Q1.15 test vectors (impulse, step, sine, noisy
//              sine, random, saturation overflow) with randomized AXI4-Stream
//              backpressure, verifying 0-LSB bit-exactness and measuring exact
//              cycle throughput & latency for both architectures.
// =============================================================================
`timescale 1ns / 1ps

module tb_fir_compare;
    localparam int N_TAPS = 16;

    logic aclk = 1'b0;
    logic aresetn;
    always #5 aclk = ~aclk; // 100 MHz sim clock

    // Shared coefficient programming
    logic                       cfg_wr_en;
    logic [$clog2(N_TAPS)-1:0]  cfg_addr;
    logic signed [15:0]         cfg_wdata;

    // Sequential FIR signals
    logic               seq_s_valid, seq_s_ready, seq_s_last;
    logic signed [15:0] seq_s_data;
    logic               seq_m_valid, seq_m_ready, seq_m_last, seq_sat;
    logic signed [15:0] seq_m_data;

    // Pipelined Parallel FIR signals
    logic               pipe_s_valid, pipe_s_ready, pipe_s_last;
    logic signed [15:0] pipe_s_data;
    logic               pipe_m_valid, pipe_m_ready, pipe_m_last, pipe_sat;
    logic signed [15:0] pipe_m_data;

    fir_seq_axis #(.N_TAPS(N_TAPS)) u_seq (
        .aclk(aclk), .aresetn(aresetn),
        .cfg_wr_en(cfg_wr_en), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
        .s_axis_tvalid(seq_s_valid), .s_axis_tready(seq_s_ready),
        .s_axis_tdata(seq_s_data), .s_axis_tlast(seq_s_last),
        .m_axis_tvalid(seq_m_valid), .m_axis_tready(seq_m_ready),
        .m_axis_tdata(seq_m_data), .m_axis_tlast(seq_m_last),
        .sat_flag(seq_sat)
    );

    fir_pipe_axis #(.N_TAPS(N_TAPS)) u_pipe (
        .aclk(aclk), .aresetn(aresetn),
        .cfg_wr_en(cfg_wr_en), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata),
        .s_axis_tvalid(pipe_s_valid), .s_axis_tready(pipe_s_ready),
        .s_axis_tdata(pipe_s_data), .s_axis_tlast(pipe_s_last),
        .m_axis_tvalid(pipe_m_valid), .m_axis_tready(pipe_m_ready),
        .m_axis_tdata(pipe_m_data), .m_axis_tlast(pipe_m_last),
        .sat_flag(pipe_sat)
    );

    int pass_cnt = 0;
    int fail_cnt = 0;

    task automatic load_coeffs_from_file(input string cfile);
        int fd, rc, cval;
        begin
            fd = $fopen(cfile, "r");
            if (fd == 0) $fatal(1, "Cannot open coeff file %s", cfile);
            for (int i = 0; i < N_TAPS; i++) begin
                rc = $fscanf(fd, "%d", cval);
                @(posedge aclk);
                cfg_wr_en <= 1'b1;
                cfg_addr  <= i[$clog2(N_TAPS)-1:0];
                cfg_wdata <= cval[15:0];
            end
            @(posedge aclk);
            cfg_wr_en <= 1'b0;
            $fclose(fd);
        end
    endtask

    task automatic run_stream_test(
        input string vec_file,
        input string out_dump_file,
        input string label,
        input bit    backpressure,
        input bit    expect_sat,
        output int   seq_cycles,
        output int   pipe_cycles
    );
        int fd, fd_out, rc, n_samp, x_v, y_v;
        logic signed [15:0] x_arr [0:511];
        logic signed [15:0] y_exp [0:511];
        logic signed [15:0] y_rtl [0:511];
        int sent, rcvd, cyc;
        begin
            fd = $fopen(vec_file, "r");
            if (fd == 0) $fatal(1, "Cannot open %s", vec_file);
            rc = $fscanf(fd, "%d\n", n_samp);
            for (int i = 0; i < n_samp; i++) begin
                rc = $fscanf(fd, "%d %d\n", x_v, y_v);
                x_arr[i] = x_v[15:0];
                y_exp[i] = y_v[15:0];
            end
            $fclose(fd);

            // Reset delay lines & sat_flag cleanly before each test, then reload coeffs
            aresetn = 1'b0;
            seq_s_valid = 1'b0; seq_m_ready = 1'b0;
            pipe_s_valid = 1'b0; pipe_m_ready = 1'b0;
            repeat (3) @(posedge aclk);
            aresetn = 1'b1;
            repeat (2) @(posedge aclk);
            load_coeffs_from_file(expect_sat ? "results/coeffs_sat.txt" : "results/coeffs_lpf.txt");
            repeat (2) @(posedge aclk);

            // --- Run Sequential FIR ---
            sent = 0; rcvd = 0; cyc = 0;
            while (rcvd < n_samp) begin
                seq_s_valid <= (sent < n_samp);
                seq_s_data  <= (sent < n_samp) ? x_arr[sent] : 16'sd0;
                seq_s_last  <= (sent == n_samp - 1);
                seq_m_ready <= backpressure ? ($urandom_range(0, 1) == 1) : 1'b1;
                @(posedge aclk);
                cyc++;
                if (seq_s_valid && seq_s_ready) sent++;
                if (seq_m_valid && seq_m_ready) begin
                    if (seq_m_data !== y_exp[rcvd]) begin
                        $display("FAIL [SEQ %s idx=%0d]: got=%0d exp=%0d", label, rcvd, seq_m_data, y_exp[rcvd]);
                        fail_cnt++;
                    end else pass_cnt++;
                    rcvd++;
                end
            end
            seq_s_valid <= 1'b0; seq_m_ready <= 1'b0;
            seq_cycles = cyc;

            // --- Run Pipelined Parallel FIR ---
            sent = 0; rcvd = 0; cyc = 0;
            while (rcvd < n_samp) begin
                pipe_s_valid <= (sent < n_samp);
                pipe_s_data  <= (sent < n_samp) ? x_arr[sent] : 16'sd0;
                pipe_s_last  <= (sent == n_samp - 1);
                pipe_m_ready <= backpressure ? ($urandom_range(0, 1) == 1) : 1'b1;
                @(posedge aclk);
                cyc++;
                if (pipe_s_valid && pipe_s_ready) sent++;
                if (pipe_m_valid && pipe_m_ready) begin
                    y_rtl[rcvd] = pipe_m_data;
                    if (pipe_m_data !== y_exp[rcvd]) begin
                        $display("FAIL [PIPE %s idx=%0d]: got=%0d exp=%0d", label, rcvd, pipe_m_data, y_exp[rcvd]);
                        fail_cnt++;
                    end else pass_cnt++;
                    rcvd++;
                end
            end
            pipe_s_valid <= 1'b0; pipe_m_ready <= 1'b0;
            pipe_cycles = cyc;

            // Check saturation flag expectation
            if (expect_sat) begin
                if (seq_sat && pipe_sat) pass_cnt++;
                else begin $display("FAIL [%s sat_flag]: seq=%b pipe=%b", label, seq_sat, pipe_sat); fail_cnt++; end
            end

            if (out_dump_file != "") begin
                fd_out = $fopen(out_dump_file, "w");
                for (int i = 0; i < n_samp; i++) $fwrite(fd_out, "%0d\n", y_rtl[i]);
                $fclose(fd_out);
            end

            $display("  [FIR %s] N=%0d bp=%0b | SEQ=%0d cyc (%.2f cyc/samp) | PIPE=%0d cyc (%.2f cyc/samp) | Speedup=%.2fx",
                     label, n_samp, backpressure,
                     seq_cycles, real'(seq_cycles)/real'(n_samp),
                     pipe_cycles, real'(pipe_cycles)/real'(n_samp),
                     real'(seq_cycles)/real'(pipe_cycles));
        end
    endtask

    initial begin
        int sc, pc, sc_noisy, pc_noisy;
        aresetn = 1'b0;
        cfg_wr_en = 1'b0; cfg_addr = '0; cfg_wdata = 16'sd0;
        seq_s_valid = 1'b0; seq_s_data = 16'sd0; seq_s_last = 1'b0; seq_m_ready = 1'b0;
        pipe_s_valid = 1'b0; pipe_s_data = 16'sd0; pipe_s_last = 1'b0; pipe_m_ready = 1'b0;

        run_stream_test("results/vec_impulse.txt", "",                    "IMPULSE",    1'b0, 1'b0, sc, pc);
        run_stream_test("results/vec_step.txt",    "",                    "STEP",       1'b0, 1'b0, sc, pc);
        run_stream_test("results/vec_sine.txt",    "",                    "CLEAN_SINE", 1'b0, 1'b0, sc, pc);
        run_stream_test("results/vec_noisy.txt",   "results/rtl_noisy.txt","NOISY_SINE",1'b0, 1'b0, sc_noisy, pc_noisy);
        run_stream_test("results/vec_random.txt",  "",                    "RANDOM_BP",  1'b1, 1'b0, sc, pc);
        run_stream_test("results/vec_sat.txt",     "",                    "SAT_OVF",    1'b0, 1'b1, sc, pc);

        $display("FIR_SUMMARY_CSV,%0d,%0d,%0d,%0d", sc_noisy, pc_noisy, pass_cnt, fail_cnt);
        if (fail_cnt != 0) $fatal(1, "TB_FIR_COMPARE FAILED");
        $finish;
    end
endmodule
