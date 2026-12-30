# Non-project Out-of-Context (OOC) Synthesis & Implementation for ZCU102 (Zynq UltraScale+ MPSoC)
# Usage: vivado -mode batch -source vivado/build_zcu102_ooc.tcl -tclargs [clk_period_ns] [tag]

set part       "xczu9eg-ffvb1156-2-e"
set clk_period "3.333"
set tag        "zcu102_32t"

if { $argc >= 1 } { set clk_period [lindex $argv 0] }
if { $argc >= 2 } { set tag        [lindex $argv 1] }

set repo_root [file normalize [file join [file dirname [info script]] ".."]]
set rtl_dir   [file join $repo_root "rtl"]
set rpt_dir   [file join $repo_root "vivado" "reports" $tag]
set bld_dir   [file join $repo_root "vivado" "build" $tag]

file mkdir $rpt_dir
file mkdir $bld_dir

puts "=== QuantFPGAInference ZCU102 UltraScale+ OOC Build ==="
puts "Part: $part | Target Clock Period: ${clk_period} ns | Tag: $tag"
puts "Available ZCU102 board parts: [get_board_parts *zcu102*]"

read_verilog -sv [list \
    [file join $rtl_dir "quant_pkg.sv"] \
    [file join $rtl_dir "axi_lite_regs.sv"] \
    [file join $rtl_dir "ridge_scorer.sv"] \
    [file join $rtl_dir "xgb_forest.sv"] \
    [file join $rtl_dir "ema_smoother.sv"] \
    [file join $rtl_dir "quant_ml_top.sv"] \
]

synth_design -top quant_ml_top -part $part -mode out_of_context -include_dirs $rtl_dir

create_clock -name clk -period $clk_period [get_ports clk]

opt_design
place_design
phys_opt_design
route_design

report_utilization -file [file join $rpt_dir "utilization.rpt"]
report_utilization -hierarchical -file [file join $rpt_dir "utilization_hier.rpt"]
report_timing_summary -delay_type max -report_unconstrained -check_timing_verbose -max_paths 10 -input_pins -file [file join $rpt_dir "timing_summary.rpt"]
report_power -file [file join $rpt_dir "power.rpt"]

write_checkpoint -force [file join $bld_dir "quant_ml_top_routed.dcp"]

set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set fmax [expr {1000.0 / ($clk_period - $wns)}]
puts "========================================================"
puts [format "  ZCU102 (%s) POST-ROUTE WNS = %.3f ns | Est. Fmax = %.2f MHz" $tag $wns $fmax]
puts "========================================================"
