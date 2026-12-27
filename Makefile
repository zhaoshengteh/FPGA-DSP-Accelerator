PYTHON    ?= python3
VERILATOR ?= verilator
YOSYS     ?= yosys

.PHONY: all sim lint yosys clean

all: lint sim

sim:
	$(PYTHON) models/fir_golden.py

lint:
	$(VERILATOR) --lint-only -Wall --top-module fir_seq_axis rtl/fir_seq_axis.sv
	$(VERILATOR) --lint-only -Wall --top-module fir_pipe_axis rtl/fir_pipe_axis.sv

yosys:
	mkdir -p reports
	$(YOSYS) -p "read_verilog -sv rtl/fir_seq_axis.sv; synth -top fir_seq_axis; stat" | tee reports/yosys_seq.rpt
	$(YOSYS) -p "read_verilog -sv rtl/fir_pipe_axis.sv; synth -top fir_pipe_axis; stat" | tee reports/yosys_pipe.rpt

clean:
	rm -rf results/*.vvp results/vec_*.txt results/coeffs_*.txt results/rtl_noisy.txt build_quartus_*
