# Usage (batch Tcl): run.tcl empty_directory model mtu
set root [file normalize [file join [file dirname [info script]] ..]]
proc simulate {work model mtu} {
    global root
    puts "VD_STAGE preflight BEGIN"
    if {[version -short] ne "2025.2" || $model ni {0 1 2} || $mtu ni {1500 9000} || ($model!=2 && $mtu!=1500)} {error "Expected Vivado 2025.2 and MODEL 0/1 with 1500 or MODEL 2 with 1500/9000"}
    puts "VD_STAGE preflight COMPLETE"
    puts "VD_STAGE project BEGIN"
    create_project wire $work -part xcku5p-ffvb676-2-i
    set_property XPM_LIBRARIES {XPM_CDC XPM_MEMORY} [current_project]
    set_property target_language Verilog [current_project]
    set fd [open [file join $root rtl.f] r]
    foreach path [split [string trim [read $fd]] "\n"] {add_files -norecurse [file join $root $path]}
    close $fd
    add_files -norecurse [lsort [glob [file join $root examples *.sv]]]
    set_property top xtcp [get_filesets sources_1]
    add_files -fileset sim_1 -norecurse [file join $root sim tb_xtcp.sv]
    set_property top tb_xtcp [get_filesets sim_1]
    set_property generic [list TEST_ID=[expr {$mtu==9000 ? 3 : $model}]] [get_filesets sim_1]
    set_property xsim.elaborate.debug_level off [get_filesets sim_1]
    set_property xsim.simulate.runtime all [get_filesets sim_1]
    update_compile_order -fileset sim_1
    launch_simulation
    set f [open [file join $work wire.sim sim_1 behav xsim simulate.log] r]
    set transcript [read $f]
    close $f
    if {![string match "*XTCP_WIRE_PASS model=$model mtu=$mtu *" $transcript] || [regexp {Fatal:} $transcript]} {error "Ethernet/TCP wire regression failed"}
    close_sim
    close_project
    puts "VD_STAGE project COMPLETE"
}
if {[catch {simulate [file normalize [lindex $argv 0]] [lindex $argv 1] [lindex $argv 2]} failure opts]} {puts stderr [dict get $opts -errorinfo];exit 1}
exit 0
