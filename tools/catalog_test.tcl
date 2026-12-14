# Vivado 2025.2. Set, save and read back every public parameter on three IPs and three BDs.
source [file join [file dirname [info script]] xtcp_bd.tcl]
set root [file normalize [file join [file dirname [info script]] ..]]
proc configure {m} {
    set mac [format A2C5000300%02X [expr {0x51+$m}]]
    set ip [format C0A80A%02X [expr {0x31+$m}]]
    return [list CONFIG.MODEL $m CONFIG.LOCAL_MAC 0x$mac CONFIG.LOCAL_IP 0x$ip CONFIG.TCP_PORT [format 0x%04X [expr {23010+$m}]] CONFIG.RBCP_PORT [format 0x%04X [expr {4610+$m}]]]
}
proc check_identity {obj m} {
    foreach {key expected} [configure $m] {
        set val [get_property $key $obj]
        if {$val eq "" || $val != $expected} {error "$obj $key is $val expected $expected"}
    }
}
proc check_design {cell m} {
    check_identity $cell $m
    set addr [lindex {18 17 19} $m]
    set b [expr {$m==2 ? 16 : 8}]
    foreach {name expect} [list USER_TX_D [expr {8*$b}] USER_TX_B [expr {$m==2 ? 5 : 4}] USER_RX_SIZE $addr USER_RX_RADR $addr USER_RX_WADR $addr USER_RX_WENB $b USER_RX_WDAT [expr {8*$b}] XGMII_TXD 64 XGMII_RXD 64 XGMII_RXC 8 XGMII_TXC 8] {
        foreach p [list [get_bd_pins endpoint/$name] [get_bd_ports $name]] {
            if {[get_property RIGHT $p]!=0 || [get_property LEFT $p]+1!=$expect} {error "Bad $name width on $p"}
        }
    }
    foreach {name freq} [list APP_CLK [expr {$m==2 ? 195312500 : 156250000}] LINE_CLK [expr {$m==2 ? 390625000 : 156250000}]] {
        if {[get_property CONFIG.FREQ_HZ [get_bd_ports $name]] != $freq} {error "$m $name clock"}
    }
}
proc main {work} {
    global root
    puts "VD_STAGE preflight BEGIN"
    if {[version -short] ne "2025.2"} {error "Use Vivado 2025.2"}
    puts "VD_STAGE preflight COMPLETE"
    puts "VD_STAGE project BEGIN"
    create_project catalog $work -part xcku5p-ffvb676-2-i
    set_property ip_repo_paths [file join $root ip_repo] [current_project]
    update_ip_catalog
    set id xtcp:network:xtcp:2.0
    if {[llength [get_ipdefs -all $id]]!=1} {error "Expected one XTCP 2.0"}
    foreach m {2 0 1} {
        create_ip -vlnv $id -module_name endp_$m
        set ip [get_ips endp_$m]
        set_property -dict [configure $m] $ip
        check_identity $ip $m
        generate_target {instantiation_template simulation} $ip
        create_bd_design design_$m
        set cell [create_bd_cell -type ip -vlnv $id endpoint]
        set_property -dict [configure $m] $cell
        xtcp_external_ports $cell $m
        validate_bd_design
        check_design $cell $m
        save_bd_design
        close_bd_design [current_bd_design]
    }
    # Reopen all saved block designs from disk within this fresh project.
    set fd [open [file join $work catalog_results.tsv] w]
    puts $fd "model\tmac\tip\ttcp\trbcp\trx_bits\tdata_bits\tapp_hz\tline_hz"
    foreach m {2 0 1} {
        check_identity [get_ips endp_$m] $m
        open_bd_design [get_files */design_$m.bd]
        validate_bd_design
        set cell [get_bd_cells endpoint]
        check_design $cell $m
        set cols [list $m]
        foreach k {LOCAL_MAC LOCAL_IP TCP_PORT RBCP_PORT} {lappend cols [get_property CONFIG.$k $cell]}
        foreach n {USER_RX_RADR USER_TX_D} {lappend cols [expr {[get_property LEFT [get_bd_pins endpoint/$n]]+1}]}
        foreach n {APP_CLK LINE_CLK} {lappend cols [get_property CONFIG.FREQ_HZ [get_bd_ports $n]]}
        puts $fd [join $cols "\t"]
        puts "XTCP_REOPEN $cols"
        close_bd_design [current_bd_design]
    }
    close $fd
    close_project
    puts "VD_STAGE project COMPLETE"
}
if {[catch {main [file normalize [lindex $argv 0]]} msg opts]} {puts stderr [dict get $opts -errorinfo];exit 1}
exit 0
