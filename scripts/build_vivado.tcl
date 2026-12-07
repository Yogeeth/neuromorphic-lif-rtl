# Non-project Vivado 2025.2 Synthesis, Place & Route, Timing, Utilization, and Power Script
# Usage: vivado -mode batch -source scripts/build_vivado.tcl -tclargs <repo_root> <build_dir> <reports_dir>

set repo_root   [lindex $argv 0]
set build_dir   [lindex $argv 1]
set reports_dir [lindex $argv 2]

file mkdir $build_dir
file mkdir $reports_dir

proc run_impl_target {design_name top_module part_name sv_files mem_files clk_port clk_period generics saif_file saif_inst reports_dir {ooc_mode 0}} {
    puts "====================================================================="
    puts " Building $design_name ($top_module on $part_name @ ${clk_period}ns ooc=$ooc_mode)"
    puts "====================================================================="

    close_project -quiet
    create_project -in_memory -part $part_name

    foreach f $sv_files {
        read_verilog -sv $f
    }
    foreach m $mem_files {
        add_files -norecurse $m
    }

    set synth_cmd [list synth_design -top $top_module -part $part_name]
    if {$ooc_mode} {
        lappend synth_cmd -mode out_of_context
    }
    foreach g $generics {
        lappend synth_cmd -generic $g
    }
    eval $synth_cmd

    create_clock -name sys_clk -period $clk_period [get_ports $clk_port]

    opt_design
    place_design
    route_design

    report_utilization    -file [file join $reports_dir "${design_name}_util.rpt"]
    report_timing_summary -file [file join $reports_dir "${design_name}_timing.rpt"]

    if {$saif_file ne "" && [file exists $saif_file]} {
        puts "Reading SAIF switching activity: $saif_file (strip_path $saif_inst)"
        if {[catch {read_saif -strip_path $saif_inst $saif_file} err]} {
            puts "WARNING: read_saif note: $err"
        }
    }
    report_power -file [file join $reports_dir "${design_name}_power.rpt"]
}

# 1. PYNQ-Z2: AXI-Stream Broadcast Layer (784 inputs, 10 neurons)
set pynq_sv [list \
    [file join $repo_root rtl-on-pynq-z2 001accumulator.sv] \
    [file join $repo_root rtl-on-pynq-z2 002lif.sv] \
    [file join $repo_root rtl-on-pynq-z2 000Layer.sv] \
]
set pynq_mem [glob -nocomplain [file join $repo_root rtl-on-pynq-z2 "weight_*.mem"]]
set layer_saif [file join $build_dir "layer_activity.saif"]

run_impl_target \
    "pynq_layer_xc7z020" "layer" "xc7z020clg400-1" \
    $pynq_sv $pynq_mem "aclk" 10.000 \
    [list "MAX_TIMESTAMPS=8" "THRESHOLD=128" "NUM_PIXELS=784"] \
    $layer_saif "tb_layer/dut" $reports_dir 0

# 2. PYNQ-Z2: 1D Systolic Pipeline (784 inputs, 10 neurons - MNIST parity comparison, OOC IP mode)
set syst_sv [list \
    [file join $repo_root rtl-systollic-array design xor_shift_rng.sv] \
    [file join $repo_root rtl-systollic-array design synaptic_ram.sv] \
    [file join $repo_root rtl-systollic-array design lif_neuron.sv] \
    [file join $repo_root rtl-systollic-array design snn_core.sv] \
    [file join $repo_root rtl-systollic-array design network_top.sv] \
]
set syst_saif     [file join $build_dir "systolic_activity.saif"]
set syst_256_saif [file join $build_dir "systolic_256_activity.saif"]

run_impl_target \
    "systolic_mnist_xc7z020" "network" "xc7z020clg400-1" \
    $syst_sv [list] "clk" 10.000 \
    [list "NUM_INPUTS=784" "NUM_NEURONS=10" "THRESHOLD=128"] \
    $syst_saif "tb_network_saif/u_tb/dut" $reports_dir 1

# 3. Compact 7-Series Target: 1D Systolic Pipeline (default 256 inputs, 10 neurons, OOC IP mode)
#    Uses Basys 3 (xc7a35tcpg236-1) if Artix-7 device files are installed, otherwise xc7z010clg400-1.
if {[llength [get_parts -quiet "xc7a35tcpg236-1"]] > 0} {
    set part_256   "xc7a35tcpg236-1"
    set name_256   "systolic_256_xc7a35t"
} else {
    set part_256   "xc7z010clg400-1"
    set name_256   "systolic_256_xc7z010"
}
run_impl_target \
    $name_256 "network" $part_256 \
    $syst_sv [list] "clk" 10.000 \
    [list "NUM_INPUTS=256" "NUM_NEURONS=10" "THRESHOLD=128"] \
    $syst_256_saif "tb_network_256_saif/u_tb/dut" $reports_dir 1

close_project -quiet

puts "====================================================================="
puts " All Vivado post-implementation reports written to: $reports_dir"
puts "====================================================================="
