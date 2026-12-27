create_clock -name aclk -period 10.000 [get_ports {aclk}]
derive_clock_uncertainty
set_false_path -from [get_ports {aresetn}]
