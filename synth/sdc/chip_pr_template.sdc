# =============================================================================
# AI-Huma Tapeout-Oriented P&R Signoff SDC Template (chip_top, L3_ASYNC_EN=1)
# Target Technology: SMIC 12nm SFe 9T (ssg_v0p72_-40c_ccs, real VMC 1RW SRAMs)
# Physical Partition (true two-tier hierarchy):
#   - CoreTile  (clk_core)  : u_core_tile (u_core + u_route + u_ptw + u_dcache + u_periph_wrap + u_l2_subsys) + u_xbar
#   - L3Subsys  (clk_uncore): u_l3_subsys (16 MiB 4-slice 1RW L3 + local u_l3_rst_sweep)
#   - CDC Cut               : u_l2_l3_cdc and u_l3_xbar_cdc 5-ch Gray-code AXI4 bridges
#
# Recommended First-Pass P&R Frequency Tiers (SMIC 12nm 9T, ssg_v0p72_-40c_ccs):
#   1) Baseline RVT+LVT (SMIC12_ULVT=0, recommended first tapeout pass):
#        clk_core   = 1.25 - 1.35 ns  (740 - 800 MHz)
#        clk_uncore = 1.50 - 1.67 ns  (600 - 667 MHz)
#   2) High-Speed RVT+LVT+ULVT (SMIC12_ULVT=1, selective critical-path ULVT):
#        clk_core   = 1.00 ns         (1.00 GHz)
#        clk_uncore = 1.25 ns         (800 MHz)
#   3) Aggressive / Standalone Bridge Signoff Target:
#        clk_core   = 0.667 ns        (1.50 GHz)
#        clk_uncore = 1.000 ns        (1.00 GHz)
# =============================================================================

set sdc_version 2.1

# Configurable period defaults (override before sourcing for ULVT / aggressive bins)
if {![info exists CLK_CORE_NS]}   { set CLK_CORE_NS   1.250 }
if {![info exists CLK_UNCORE_NS]} { set CLK_UNCORE_NS 1.500 }
if {![info exists CLK_RTC_NS]}    { set CLK_RTC_NS    100.0 }
if {![info exists SETUP_UNC_NS]}  { set SETUP_UNC_NS  0.045 }
if {![info exists HOLD_UNC_NS]}   { set HOLD_UNC_NS   0.025 }

set MIN_CLK_NS [expr {($CLK_CORE_NS < $CLK_UNCORE_NS) ? $CLK_CORE_NS : $CLK_UNCORE_NS}]
set CDC_GRAY_MAX_NS [expr {0.80 * $MIN_CLK_NS}]

# =============================================================================
# 1. Clock Definitions
# =============================================================================
create_clock -name clk_core   -period $CLK_CORE_NS   [get_ports clk_core]
create_clock -name clk_uncore -period $CLK_UNCORE_NS [get_ports clk_uncore]
create_clock -name clk_rtc    -period $CLK_RTC_NS    [get_ports clk_rtc]

set_clock_uncertainty -setup $SETUP_UNC_NS [get_clocks {clk_core clk_uncore}]
set_clock_uncertainty -hold  $HOLD_UNC_NS  [get_clocks {clk_core clk_uncore}]
set_clock_uncertainty -setup 0.100         [get_clocks clk_rtc]
set_clock_uncertainty -hold  0.050         [get_clocks clk_rtc]

set_clock_transition 0.040 [get_clocks {clk_core clk_uncore}]
set_clock_transition 0.100 [get_clocks clk_rtc]

# =============================================================================
# 2. Asynchronous Clock Groups & Gray-Code CDC Skew Bounding
# =============================================================================
# Core, Uncore (L3), and RTC clocks are fully asynchronous.
set_clock_groups -asynchronous -name cg_core_uncore_rtc \
  -group [get_clocks clk_core] \
  -group [get_clocks clk_uncore] \
  -group [get_clocks clk_rtc]

# Gray-code pointer and peer-active CDC skew bounding (<= 0.8 * min(T_core, T_uncore)):
# Ensures multi-bit Gray pointer routing skew never exceeds 1 source clock period across the
# CoreTile <-> L3Subsys floorplan gap.
# Note: In Synopsys PT/DC, set_clock_groups -asynchronous has higher precedence than
# set_max_delay in a single scenario; for signoff CDC routing-skew verification, run a
# companion CDC-skew STA pass with set_clock_groups omitted so these datapath_only bounds
# are actively checked, and keep them loaded during ICC2/Innovus P&R for route-length control.
set cdc_wptr_launch  [get_pins -quiet -hier -filter "full_name =~ *u_l2_l3_cdc*wptr_gray_q_reg*/CK || full_name =~ *u_l3_xbar_cdc*wptr_gray_q_reg*/CK"]
set cdc_wptr_cap     [get_pins -quiet -hier -filter "full_name =~ *u_l2_l3_cdc*rq_wptr_sync_q_reg*0*/D || full_name =~ *u_l3_xbar_cdc*rq_wptr_sync_q_reg*0*/D"]
if {[sizeof_collection $cdc_wptr_launch] > 0 && [sizeof_collection $cdc_wptr_cap] > 0} {
  set_max_delay $CDC_GRAY_MAX_NS -datapath_only -from $cdc_wptr_launch -to $cdc_wptr_cap
}

set cdc_rptr_launch  [get_pins -quiet -hier -filter "full_name =~ *u_l2_l3_cdc*rptr_gray_q_reg*/CK || full_name =~ *u_l3_xbar_cdc*rptr_gray_q_reg*/CK"]
set cdc_rptr_cap     [get_pins -quiet -hier -filter "full_name =~ *u_l2_l3_cdc*wq_rptr_sync_q_reg*0*/D || full_name =~ *u_l3_xbar_cdc*wq_rptr_sync_q_reg*0*/D"]
if {[sizeof_collection $cdc_rptr_launch] > 0 && [sizeof_collection $cdc_rptr_cap] > 0} {
  set_max_delay $CDC_GRAY_MAX_NS -datapath_only -from $cdc_rptr_launch -to $cdc_rptr_cap
}

set cdc_rd_act_launch [get_pins -quiet -hier -filter "full_name =~ *u_l2_l3_cdc*rd_active_q_reg*/CK || full_name =~ *u_l3_xbar_cdc*rd_active_q_reg*/CK"]
set cdc_rd_act_cap    [get_pins -quiet -hier -filter "full_name =~ *u_l2_l3_cdc*wq_rd_active_sync_q_reg*0*/D || full_name =~ *u_l3_xbar_cdc*wq_rd_active_sync_q_reg*0*/D"]
if {[sizeof_collection $cdc_rd_act_launch] > 0 && [sizeof_collection $cdc_rd_act_cap] > 0} {
  set_max_delay $CDC_GRAY_MAX_NS -datapath_only -from $cdc_rd_act_launch -to $cdc_rd_act_cap
}

set cdc_wr_act_launch [get_pins -quiet -hier -filter "full_name =~ *u_l2_l3_cdc*wr_active_q_reg*/CK || full_name =~ *u_l3_xbar_cdc*wr_active_q_reg*/CK"]
set cdc_wr_act_cap    [get_pins -quiet -hier -filter "full_name =~ *u_l2_l3_cdc*rq_wr_active_sync_q_reg*0*/D || full_name =~ *u_l3_xbar_cdc*rq_wr_active_sync_q_reg*0*/D"]
if {[sizeof_collection $cdc_wr_act_launch] > 0 && [sizeof_collection $cdc_wr_act_cap] > 0} {
  set_max_delay $CDC_GRAY_MAX_NS -datapath_only -from $cdc_wr_act_launch -to $cdc_wr_act_cap
}

# FIFO payload array (mem_q) -> read-domain capture is quasi-static by Gray pointer protocol;
# bound datapath delay to 1.5x min period so read muxes stay local to the CDC cut.
set cdc_mem_launch   [get_pins -quiet -hier -filter "full_name =~ *u_l2_l3_cdc*mem_q_reg*/CK || full_name =~ *u_l3_xbar_cdc*mem_q_reg*/CK"]
if {[sizeof_collection $cdc_mem_launch] > 0} {
  set_max_delay [expr {1.50 * $MIN_CLK_NS}] -datapath_only -from $cdc_mem_launch
}

# =============================================================================
# 3. 2-Cycle Multi-Cycle SRAM Read Paths (All 196 L2 Data + L3 Tag/Data Macros)
# =============================================================================
# Hardware invariant (verified by SVA prev_re_q/prev_tag_re_q in l2_bank.sv & l3_slice.sv):
#   - Input pins (ADR/ME/WE/D/WEM) remain STRICTLY 1-cycle setup!
#   - Read output path (CLK -> Q -> downstream capture FF) is 2-cycle setup / 1-cycle hold.
#   - Pairing -setup 2 with -hold 1 shifts the hold check back to edge 0 (standard same-edge hold).
#
# Macro inventory (196 total):
#   1) L2 Data     : u_core_tile/u_l2_subsys/u_l2 — 4 banks x 8 ways x 2 tiles (sm12_hssram_512x256) = 64 macros (clk_core)
#   2) L3 Tag+Meta : u_l3_subsys/u_l3             — 4 slices x 1 tile (sm12_hdsram_4096x272)          =  4 macros (clk_uncore)
#   3) L3 Data     : u_l3_subsys/u_l3             — 4 slices x 16 ways x 2 tiles (sm12_ehdsram_4096x256_wm) = 128 macros (clk_uncore)
# Excluded intentionally (1-cycle HS RF / SRAM):
#   - L2 Tag+Meta  : 4 banks x 1 (sm12_hsrf_512x168)
#   - All L1I, L1D, BPU, Bingo PHT, and on-chip SoC SRAM macros.

set l2_data_clk_pins [get_pins -quiet -hier -filter "full_name =~ *u_l2*g_bank*u_bank*g_dway*u_data_sram*u_macro/CLK"]
if {[sizeof_collection $l2_data_clk_pins] > 0} {
  set_multicycle_path 2 -setup -from $l2_data_clk_pins
  set_multicycle_path 1 -hold  -from $l2_data_clk_pins
}

set l3_tag_clk_pins  [get_pins -quiet -hier -filter "full_name =~ *u_l3*g_slice*u_slice*u_tag_ram*u_macro/CLK"]
if {[sizeof_collection $l3_tag_clk_pins] > 0} {
  set_multicycle_path 2 -setup -from $l3_tag_clk_pins
  set_multicycle_path 1 -hold  -from $l3_tag_clk_pins
}

set l3_data_clk_pins [get_pins -quiet -hier -filter "full_name =~ *u_l3*g_slice*u_slice*g_data_way*u_data_ram*u_macro/CLK"]
if {[sizeof_collection $l3_data_clk_pins] > 0} {
  set_multicycle_path 2 -setup -from $l3_data_clk_pins
  set_multicycle_path 1 -hold  -from $l3_data_clk_pins
}

# =============================================================================
# 4. Reset Sweep Address (rst_sw_addr) Low-Priority / Multi-Cycle Constraints
# =============================================================================
# Core-domain u_crg/u_rst_sweep/cnt_q and L3-domain u_l3_subsys/.../u_l3_rst_sweep/cnt_q
# only drive SRAM sweep muxes while !rst_n (before mission mode). Relax to 2-cycle setup /
# 1-cycle hold so P&R avoids over-buffering global sweep fanout while keeping bounded skew.
set sweep_launch_pins [get_pins -quiet -hier -filter "full_name =~ *u_rst_sweep/cnt_q_reg*/CK || full_name =~ *u_l3_rst_sweep/cnt_q_reg*/CK"]
if {[sizeof_collection $sweep_launch_pins] > 0} {
  set_multicycle_path 2 -setup -from $sweep_launch_pins
  set_multicycle_path 1 -hold  -from $sweep_launch_pins
}

# =============================================================================
# 5. Asynchronous Reset, DFT, Strap, and Chip-Level I/O Constraints
# =============================================================================
set_false_path -from [get_ports {por_rst_n rst_uncore_n dft_test_mode dft_scan_en boot_mode[*]}]

# Mission-mode static case analysis: disable DFT scan/test & SMIC 12nm SRAM TEST1/RME test arcs
set _ca0_ports [get_ports -quiet {dft_test_mode dft_scan_en sram_cfg[test1] sram_cfg[rme] sram_cfg[0] sram_cfg[1]}]
if {[sizeof_collection $_ca0_ports] > 0} {
  set_case_analysis 0 $_ca0_ports
}
set _sram_rm_ports [get_ports -quiet {sram_cfg[rm][*] sram_cfg[5] sram_cfg[4] sram_cfg[3] sram_cfg[2]}]
if {[sizeof_collection $_sram_rm_ports] > 0} {
  set_false_path -from $_sram_rm_ports
}

# External DDR AXI4 interface (timing-isolated by soc_axi_reg_slice inside soc_xbar; clk_core domain)
set IO_IN_NS  [expr {0.30 * $CLK_CORE_NS}]
set IO_OUT_NS [expr {0.30 * $CLK_CORE_NS}]

set ddr_in_ports  [get_ports -quiet {ddr_arready ddr_rvalid ddr_rid[*] ddr_rdata[*] ddr_rresp[*] ddr_rlast ddr_awready ddr_wready ddr_bvalid ddr_bid[*] ddr_bresp[*]}]
set ddr_out_ports [get_ports -quiet {ddr_arvalid ddr_arid[*] ddr_araddr[*] ddr_arlen[*] ddr_arsize[*] ddr_arburst[*] ddr_arlock ddr_arcache[*] ddr_arprot[*] ddr_arqos[*] ddr_arregion[*] ddr_rready ddr_awvalid ddr_awid[*] ddr_awaddr[*] ddr_awlen[*] ddr_awsize[*] ddr_awburst[*] ddr_awlock ddr_awcache[*] ddr_awprot[*] ddr_awqos[*] ddr_awregion[*] ddr_wvalid ddr_wdata[*] ddr_wstrb[*] ddr_wlast ddr_bready}]

if {[sizeof_collection $ddr_in_ports] > 0} {
  set_input_delay  $IO_IN_NS  -clock clk_core $ddr_in_ports
}
if {[sizeof_collection $ddr_out_ports] > 0} {
  set_output_delay $IO_OUT_NS -clock clk_core $ddr_out_ports
}

# Asynchronous low-speed pins (UART serial + external PLIC IRQs)
set async_io_in  [get_ports -quiet {uart_rxd ext_irq[*]}]
set async_io_out [get_ports -quiet {uart_txd}]
if {[sizeof_collection $async_io_in] > 0} {
  set_input_delay  $IO_IN_NS  -clock clk_core $async_io_in
  set_false_path -from $async_io_in
}
if {[sizeof_collection $async_io_out] > 0} {
  set_output_delay $IO_OUT_NS -clock clk_core $async_io_out
  set_false_path -to $async_io_out
}

# Physical design margins (placeholder cell/load values; replace with package/IO pad model at P&R)
set_max_transition 0.150 [current_design]
set_max_fanout     32    [current_design]
