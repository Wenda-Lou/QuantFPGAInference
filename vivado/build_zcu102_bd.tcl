# One-Click ZCU102 Full PS+PL Block Design, Bitstream (.bit), .hwh, and .xsa Generator
# Connects: Zynq UltraScale+ MPSoC (PS) <-> AXI DMA (64b MM2S/S2MM) <-> quant_ml_zcu102_bd_wrap (PL)
# Usage: vivado -mode batch -source vivado/build_zcu102_bd.tcl -tclargs [pl_clk_mhz]

set pl_clk_mhz 250
if { $argc >= 1 } { set pl_clk_mhz [lindex $argv 0] }

set repo_root  [file normalize [file join [file dirname [info script]] ".."]]
set rtl_dir    [file join $repo_root "rtl"]
set proj_dir   [file join $repo_root "vivado" "build" "zcu102_bd_proj"]
set deploy_dir [file join $repo_root "zcu102_deploy"]
set rpt_dir    [file join $repo_root "vivado" "reports" "zcu102_full_bd"]

file mkdir $deploy_dir
file mkdir $rpt_dir

puts "=== Building ZCU102 Full PS+PL Bitstream @ ${pl_clk_mhz} MHz ==="

create_project -force quant_ml_zcu102 $proj_dir -part xczu9eg-ffvb1156-2-e

set zcu_boards [get_board_parts -quiet *zcu102*]
if { [llength $zcu_boards] > 0 } {
    set bp [lindex $zcu_boards end]
    puts "Applying board part: $bp"
    set_property board_part $bp [current_project]
}

# Add RTL sources (SV core + Verilog-2001 BD module-reference wrapper)
add_files -norecurse [list \
    [file join $rtl_dir "quant_pkg.sv"] \
    [file join $rtl_dir "ridge_params.svh"] \
    [file join $rtl_dir "axi_lite_regs.sv"] \
    [file join $rtl_dir "ridge_scorer.sv"] \
    [file join $rtl_dir "xgb_forest.sv"] \
    [file join $rtl_dir "ema_smoother.sv"] \
    [file join $rtl_dir "quant_ml_top.sv"] \
    [file join $rtl_dir "quant_ml_zcu102_axis64.sv"] \
    [file join $rtl_dir "quant_ml_zcu102_bd_wrap.v"] \
]
set_property include_dirs [list $rtl_dir] [current_fileset]
update_compile_order -fileset sources_1

# Create Block Design
create_bd_design "zcu102_quant_ml"

# 1. Zynq UltraScale+ MPSoC PS
create_bd_cell -type ip -vlnv xilinx.com:ip:zynq_ultra_ps_e:* zynq_ps
if { [llength $zcu_boards] > 0 } {
    apply_bd_automation -rule xilinx.com:bd_rule:zynq_ultra_ps_e -config {apply_board_preset "1"} [get_bd_cells zynq_ps]
}
set_property -dict [list \
    CONFIG.PSU__USE__M_AXI_GP0 {1} \
    CONFIG.PSU__USE__M_AXI_GP1 {0} \
    CONFIG.PSU__USE__M_AXI_GP2 {0} \
    CONFIG.PSU__USE__S_AXI_GP2 {1} \
    CONFIG.PSU__SAXIGP2__DATA_WIDTH {64} \
    CONFIG.PSU__FPGA_PL0_ENABLE {1} \
    CONFIG.PSU__CRL_APB__PL0_REF_CTRL__FREQMHZ $pl_clk_mhz \
] [get_bd_cells zynq_ps]

# 2. AXI DMA (Simple Direct Register Mode, 64-bit MM2S + 64-bit S2MM)
create_bd_cell -type ip -vlnv xilinx.com:ip:axi_dma:* axi_dma_0
set_property -dict [list \
    CONFIG.c_include_sg {0} \
    CONFIG.c_sg_length_width {23} \
    CONFIG.c_m_axi_mm2s_data_width {64} \
    CONFIG.c_m_axis_mm2s_tdata_width {64} \
    CONFIG.c_m_axi_s2mm_data_width {64} \
    CONFIG.c_s_axis_s2mm_tdata_width {64} \
    CONFIG.c_mm2s_burst_size {64} \
    CONFIG.c_s2mm_burst_size {64} \
] [get_bd_cells axi_dma_0]

# 3. QuantFPGAInference Accelerator (Verilog-2001 Module Reference)
create_bd_cell -type module -reference quant_ml_zcu102_bd_wrap quant_ml_0

# 4. Connect AXI4-Stream data loop: DMA MM2S -> quant_ml_0 -> DMA S2MM
connect_bd_intf_net [get_bd_intf_pins axi_dma_0/M_AXIS_MM2S] [get_bd_intf_pins quant_ml_0/s_axis]
connect_bd_intf_net [get_bd_intf_pins quant_ml_0/m_axis] [get_bd_intf_pins axi_dma_0/S_AXIS_S2MM]

# 5. Automate AXI-Lite control (PS M_AXI_HPM0_FPD -> DMA + quant_ml_0) & HP0 data (DMA -> PS S_AXI_HP0_FPD)
apply_bd_automation -rule xilinx.com:bd_rule:axi4 -config { \
    Clk_master {/zynq_ps/pl_clk0} \
    Clk_slave {/zynq_ps/pl_clk0} \
    Clk_xbar {/zynq_ps/pl_clk0} \
    Master {/zynq_ps/M_AXI_HPM0_FPD} \
    Slave {/axi_dma_0/S_AXI_LITE} \
    ddr_seg {Auto} \
    intc_ip {New AXI SmartConnect} \
    master_apm {0} \
} [get_bd_intf_pins axi_dma_0/S_AXI_LITE]

apply_bd_automation -rule xilinx.com:bd_rule:axi4 -config { \
    Clk_master {/zynq_ps/pl_clk0} \
    Clk_slave {/zynq_ps/pl_clk0} \
    Clk_xbar {/zynq_ps/pl_clk0} \
    Master {/zynq_ps/M_AXI_HPM0_FPD} \
    Slave {/quant_ml_0/s_axil} \
    ddr_seg {Auto} \
    intc_ip {Auto} \
    master_apm {0} \
} [get_bd_intf_pins quant_ml_0/s_axil]

apply_bd_automation -rule xilinx.com:bd_rule:axi4 -config { \
    Clk_master {/zynq_ps/pl_clk0} \
    Clk_slave {/zynq_ps/pl_clk0} \
    Clk_xbar {/zynq_ps/pl_clk0} \
    Master {/axi_dma_0/M_AXI_MM2S} \
    Slave {/zynq_ps/S_AXI_HP0_FPD} \
    ddr_seg {Auto} \
    intc_ip {New AXI SmartConnect} \
    master_apm {0} \
} [get_bd_intf_pins zynq_ps/S_AXI_HP0_FPD]

apply_bd_automation -rule xilinx.com:bd_rule:axi4 -config { \
    Clk_master {/zynq_ps/pl_clk0} \
    Clk_slave {/zynq_ps/pl_clk0} \
    Clk_xbar {/zynq_ps/pl_clk0} \
    Master {/axi_dma_0/M_AXI_S2MM} \
    Slave {/zynq_ps/S_AXI_HP0_FPD} \
    ddr_seg {Auto} \
    intc_ip {Auto} \
    master_apm {0} \
} [get_bd_intf_pins axi_dma_0/M_AXI_S2MM]

validate_bd_design
save_bd_design

# Generate HDL Wrapper
make_wrapper -files [get_files zcu102_quant_ml.bd] -top
add_files -norecurse [file join $proj_dir "quant_ml_zcu102.gen" "sources_1" "bd" "zcu102_quant_ml" "hdl" "zcu102_quant_ml_wrapper.v"]
set_property top zcu102_quant_ml_wrapper [current_fileset]
update_compile_order -fileset sources_1

# Run Synthesis, Implementation, and Bitstream Generation
launch_runs synth_1 -jobs 8
wait_on_run synth_1
if { [get_property PROGRESS [get_runs synth_1]] != "100%" } {
    error "ZCU102 synth_1 failed!"
}

launch_runs impl_1 -to_step write_bitstream -jobs 8
wait_on_run impl_1
if { [get_property PROGRESS [get_runs impl_1]] != "100%" } {
    error "ZCU102 impl_1 / write_bitstream failed!"
}

open_run impl_1
report_utilization -file [file join $rpt_dir "utilization.rpt"]
report_timing_summary -delay_type max -max_paths 10 -file [file join $rpt_dir "timing_summary.rpt"]
report_power -file [file join $rpt_dir "power.rpt"]

set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
puts "========================================================"
puts [format "  ZCU102 FULL BITSTREAM WNS = %.3f ns @ %d MHz" $wns $pl_clk_mhz]
puts "========================================================"

# Export deployment artifacts (.bit, .hwh, .xsa)
set bit_src [file join $proj_dir "quant_ml_zcu102.runs" "impl_1" "zcu102_quant_ml_wrapper.bit"]
set hwh_src [file join $proj_dir "quant_ml_zcu102.gen" "sources_1" "bd" "zcu102_quant_ml" "hw_handoff" "zcu102_quant_ml.hwh"]
file copy -force $bit_src [file join $deploy_dir "quant_ml_zcu102.bit"]
if { [file exists $hwh_src] } {
    file copy -force $hwh_src [file join $deploy_dir "quant_ml_zcu102.hwh"]
}
write_hw_platform -fixed -include_bit -force -file [file join $deploy_dir "quant_ml_zcu102.xsa"]

puts "Deployment artifacts written to: $deploy_dir"
