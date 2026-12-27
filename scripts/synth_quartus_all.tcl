# Quartus Prime Lite 18.1 Synthesis & STA — Sequential vs Pipelined Parallel FIR
package require ::quartus::project
package require ::quartus::flow

file mkdir reports
set orig_dir [pwd]

foreach {top tag src} {fir_seq_axis seq ../rtl/fir_seq_axis.sv fir_pipe_axis pipe ../rtl/fir_pipe_axis.sv} {
    set proj "fir_${tag}"
    set bdir "build_quartus_${tag}"
    cd $orig_dir
    file mkdir $bdir
    cd $bdir

    if {[project_exists $proj]} {
        project_open -revision $proj $proj
    } else {
        project_new -revision $proj $proj
    }

    set_global_assignment -name FAMILY "Cyclone IV E"
    set_global_assignment -name DEVICE EP4CE115F29C7
    set_global_assignment -name TOP_LEVEL_ENTITY $top
    set_global_assignment -name SYSTEMVERILOG_FILE $src
    set_global_assignment -name SDC_FILE ../constraints/cyclone4e.sdc
    set_global_assignment -name NUM_PARALLEL_PROCESSORS ALL
    set_parameter -name N_TAPS 16

    execute_module -tool map
    execute_module -tool fit
    execute_module -tool sta

    foreach ext [list "map.summary" "fit.summary" "sta.summary" "sta.rpt"] {
        if {[file exists "${proj}.${ext}"]} {
            file copy -force "${proj}.${ext}" "../reports/${proj}.${ext}"
        }
    }
    project_close
    puts "=== COMPLETED QUARTUS FIR $tag ==="
}
cd $orig_dir
