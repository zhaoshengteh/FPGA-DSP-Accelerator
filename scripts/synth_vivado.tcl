# AMD Vivado Synthesis & Timing Script (Artix-7 Arty A7-35T)
set part "xc7a35ticsg324-1L"
file mkdir reports/vivado

foreach {top tag src} {fir_seq_axis seq rtl/fir_seq_axis.sv fir_pipe_axis pipe rtl/fir_pipe_axis.sv} {
    read_verilog -sv $src
    read_xdc constraints/arty_a7.xdc
    synth_design -top $top -part $part -generic N_TAPS=16
    report_utilization -file "reports/vivado/util_${tag}.rpt"
    report_timing_summary -file "reports/vivado/timing_${tag}.rpt"
    close_design
}
