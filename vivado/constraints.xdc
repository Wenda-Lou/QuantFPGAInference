# Out-of-Context (OOC) timing constraints for Artix-7 quant_ml_top IP
# Default clock period: 8.000 ns (125 MHz); override via TCL if desired.
create_clock -name clk -period 8.000 [get_ports clk]
