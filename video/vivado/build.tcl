# builds one design for the PYNQ-Z1 from scratch, in batch mode
#   vivado -mode batch -source build.tcl -tclargs <design> [jobs] [impl|synth]
# <design> picks bd_<design>.tcl (block design) from this folder.
# output: video/build/<design>/out/<design>.bit + .hwh (same base name, what pynq.Overlay wants)
#         + timing / utilization reports

set design [lindex $argv 0]
set jobs   [expr {[llength $argv] > 1 ? [lindex $argv 1] : 4}]
set step   [expr {[llength $argv] > 2 ? [lindex $argv 2] : "impl"}]
set here   [file normalize [file dirname [info script]]]
set root   [file normalize $here/..]
set proj   $root/build/$design
# a synth-only run gets its own project, so it never deletes the last full build's bitstream
if {$step eq "synth"} { set proj $root/build/${design}_synth }
set out    $proj/out

if {$design eq "" || ![file exists $here/bd_$design.tcl]} {
    puts "ERROR: no block design script $here/bd_$design.tcl"
    exit 1
}

# latest version of an ip in this vivado, so the scripts don't pin version numbers
proc ip_vlnv {name} {
    set defs [lsort -dictionary [get_ipdefs -all "xilinx.com:ip:$name:*"]]
    if {[llength $defs] == 0} { error "ip $name not found" }
    return [lindex $defs end]
}

file delete -force $proj
create_project $design $proj -part xc7z020clg400-1
set_property board_part www.digilentinc.com:pynq-z1:part0:1.0 [current_project]
set_property target_language Verilog [current_project]

if {[file exists $here/xdc_$design.xdc]} {
    add_files -fileset constrs_1 -norecurse [list $here/xdc_$design.xdc]
}

create_bd_design $design
source $here/bd_$design.tcl
validate_bd_design
save_bd_design

set wrapper [make_wrapper -files [get_files $design.bd] -top]
add_files -norecurse $wrapper
set_property top ${design}_wrapper [current_fileset]
update_compile_order -fileset sources_1

# synth only: post-synthesis utilization and estimated timing, no place/route/bitstream
if {$step eq "synth"} {
    launch_runs synth_1 -jobs $jobs
    wait_on_run synth_1
    if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {
        puts "ERROR: synthesis failed, see $proj/$design.runs/synth_1/runme.log"
        exit 1
    }
    file mkdir $out
    open_run synth_1
    report_timing_summary -file $out/timing_synth.rpt
    report_utilization    -file $out/utilization_synth.rpt
    set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
    puts "SYNTH OK: $out/utilization_synth.rpt  estimated WNS=$wns ns (before placement)"
    exit 0
}

launch_runs impl_1 -to_step write_bitstream -jobs $jobs
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {
    puts "ERROR: implementation failed, see $proj/$design.runs/impl_1/runme.log"
    exit 1
}

file mkdir $out
open_run impl_1
report_timing_summary -file $out/timing.rpt
report_utilization    -file $out/utilization.rpt
report_power          -file $out/power.rpt
file copy -force $proj/$design.runs/impl_1/${design}_wrapper.bit $out/$design.bit
file copy -force [lindex [glob $proj/$design.gen/sources_1/bd/$design/hw_handoff/$design.hwh] 0] $out/$design.hwh

set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
if {$wns < 0 || $whs < 0} {
    puts "ERROR: TIMING FAILED WNS=$wns ns WHS=$whs ns (bitstream kept in $out for inspection only)"
    exit 1
}
puts "BUILD OK: $out/$design.bit  WNS=$wns ns  WHS=$whs ns"
