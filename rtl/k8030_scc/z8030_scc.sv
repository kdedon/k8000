// z8030_scc -- Zilog Z8030 Z-SCC (Z-Bus serial communications controller),
// top level. Index [0] = Channel A, [1] = Channel B.
//
// tb/k8030_scc/tb_scc.cpp replays vectors/k8030_scc/*.vec (one T record ==
// one posedge of `clk`) through these ports and compares every pin -- see
// docs/K8030_SCC_TESTS.md for exactly what is compared when.
//
// Spec notes:
//   * /AS sets the IP bits: each condition passes two /AS stages and the
//     third /AS rise sets its IP bit (TM p.3-1; DS System Timing rows
//     4, 8-10, 2-3 /AS). /INT is clocked by the same rise
//     (int_latch <= int_pending & iei), except in an acknowledge cycle;
//     the acknowledge's ds_fall releases it. /INT needs IEI High (UM 2.4.5.1).
//   * The AD/CS0/INTACK latch is transparent while /AS is Low and freezes
//     at as_rise ("latched by the rising edge of AS"); decode at as_rise.
//   * IEO uses the /AS-latched INTACK (ack_cyc) and the IP bits, not the
//     raw intack_n pin.
//   * Hardware reset values are the UM reset table (see the channel
//     reset block); WR9 D5:D2 clear, D1:D0 (NV, VIS) and WR2 unaffected.
//   * The /AS+/DS reset is qualified by WIDTH, not by level (p.648: row 39
//     TwRES >= 250 ns "Coincident Low for Reset", rows 37/38 name 15-30 ns
//     approaches as "Delay for No Reset"). A level detector wipes a
//     configured chip on a legal bus turnaround. Counting the coincidence
//     in master clocks against 250 ns (12 at 48 MHz) would separate
//     the bands; at 6 MHz PCLK a 250 ns window straddles 1 or 2 rises and a
//     30 ns window 0 or 1. This port counts 2 PCLK rises, as the vectors
//     do. Bench check: tb_scc_timing [5] and [6].
//   * A /DS fall is a data strobe ONLY after an intervening /AS rise.
//     Cycle ownership latches at as_rise and is never cleared at
//     end-of-cycle, so an unpaired ds_fall would otherwise replay a write
//     to whatever register the LAST access decoded, with whatever is on AD.
//     Gate the ds_fall capture on as_n being High.
//
// Clocking (documented in docs/K8030_SCC_TESTS.md):
//   * `clk` is the board master clock: one or more posedges per record.
//   * `pclk_rise` is the PCLK rising edge as a one-master-clock pulse from
//     the board divider -- never a derived clock. Pulses may fire on
//     consecutive master clocks.
//   * /RTxC and /TRxC use both edges and the level: `rxc_rise/rxc_fall` and
//     `trxc_rise/trxc_fall` ([1:0] per channel) are pulse pairs. Each channel
//     rebuilds the pin level (set by _rise, cleared by _fall; a pulse on
//     the current clock counts at once). The level is sampled only at PCLK
//     rises and compared with the level at the previous PCLK rise, so an
//     edge between PCLK rises is seen at the next one.
//   * /AS //DS //INTACK are oversampled by `clk`: <x>_fall = <x>_q & ~<x>_n
//     is combinational against the registered previous level, so a strobe
//     transition seen in the SAME record as a PCLK rise is serviced in that
//     record, before the PCLK work. Pending flags carry transitions across
//     records to the next PCLK rise.
//   * Hardware reset = /AS and /DS both Low across two PCLK rises (no
//     reset pin); see the width note above. The board applies it at
//     power-up through the same pins.
//   * Asynchronous inputs are not synchronised here, so lockstep with the
//     vectors holds: /DCD, /CTS and /SYNC take one PCLK sample, RxD is used
//     as it stands at the PCLK rise, and /RTxC and /TRxC compare the last
//     PCLK's level with the present one. The system top must put 2-flop
//     synchronisers on RxD, /RTxC, /TRxC, /SYNC, /DCD, /CTS and the bus
//     strobes.
//   * AD is an in/out/oe triplet (ad_in / ad_out / ad_drive); ad_drive
//     drops combinationally when ds_n is High and is never asserted
//     during INTACK when WR9 NV=1.
//
// Blocks:
//   1. strobe capture + AS-latched AD/RW/CS/INTACK, DS-latched AD/IEI
//   2. address decode: AD4:1 = register, A//B on AD5 (Shift Left) or AD0
//   3. register read mux (RR0/1/2/3/8/10/12/13/15 and their images) +
//      write core; WR2 and WR9 are the chip's; WR9 D7:6 reset commands
//   4. INTACK: vector at DS(fall) if IEI, IUS latch, RR2 modification
//   5. IP stages; INT_n = ~int_latch (IEI in the latch); IEO = ~DLC & iei & (ius == 0) & ~(ack_cyc & MIE & IP)
//   6. two channel instances (rtl/k8030_scc/z8030_scc_channel.sv)
//
// Harness contract (tb/k8030_scc/scc_access.h peeks/pokes these by hierarchical
// name; keep the names or update that one file in the same change):
//   int_vector int_pending int_latch shift_right ius  u_cha.* u_chb.*

`default_nettype none

module z8030_scc (
  input  logic        clk,          // board master clock

  // Inputs
  input  logic [7:0]  ad_in,        // AD7:0 (the chip's only bus pins)
  input  logic        as_n,         // address strobe; AD/CS0/INTACK latched at its RISE (transparent while Low)
  input  logic        ds_n,         // data strobe
  input  logic        r_w,          // 1 = read
  input  logic        cs0_n,        // /CS0 (active Low) ...
  input  logic        cs1,          // ... AND CS1 (active High), sampled while /AS Low
  input  logic        intack_n,
  input  logic        iei,
  input  logic        pclk_rise,    // PCLK rising edge: one-master-clock pulse
  input  logic        pclk_fall,    // PCLK falling edge: one-master-clock pulse
  input  logic [1:0]  rxd,          // [0]=A [1]=B, idle High
  input  logic [1:0]  cts_n,
  input  logic [1:0]  dcd_n,
  input  logic [1:0]  trxc_rise,    // /TRxC rising edge pulse, [0]=A [1]=B
  input  logic [1:0]  trxc_fall,    // /TRxC falling edge pulse
  input  logic [1:0]  rxc_rise,     // /RTxC rising edge pulse
  input  logic [1:0]  rxc_fall,     // /RTxC falling edge pulse
  input  logic [1:0]  sync_in,

  // Outputs
  output logic [7:0]  ad_out,
  output logic        ad_drive,     // 1 while the SCC sources AD
  output logic        int_n,        // open-drain, 0 = asserted
  output logic        ieo,
  output logic [1:0]  txd,
  output logic [1:0]  rts_n,        // open-drain, follow WR5 D1
  output logic [1:0]  dtr_n,        // open-drain, follow WR5 D7
  output logic [1:0]  trxc_out,
  output logic [1:0]  trxc_drive,   // WR11 D2
  output logic [1:0]  sync_out,
  output logic [1:0]  sync_drive,
  output logic [1:0]  wreq_out,     // /W//REQ A and B
  output logic [1:0]  wreq_drive    // Request: always; Wait: open drain, only while Low
);

  // ---- chip-level registers
  logic [7:0] int_vector;
  logic       int_pending;          // PCLK-side request condition (from the IP bits)
  logic       int_latch;            // /AS-clocked /INT pin latch
  logic       shift_right;          // 0 = Shift Left (A//B on AD5)
  logic [5:0] wr9;                  // WR9 D5:D0; D7:D6 are commands
  logic [5:0] ius;                  // IUS by priority level, 5 = A Rx .. 0 = B Ext

  // ---- pin-side state
  logic       as_q, ds_q, intack_q;
  logic       pend_as_fall, pend_as_rise, pend_ds_fall, pend_ds_rise, pend_intack_rise;
  logic [7:0] as_ad;                // AD sampled while /AS Low, frozen at the rise (channel + register)
  logic       as_cs_n, as_intack_n;  // /CS0 and /INTACK at the /AS rise
  logic [7:0] ds_ad;                // AD at /DS fall (write data)
  logic       ds_iei, ds_rw, ds_cs1; // IEI, R/W and CS1 at /DS fall
  logic       bus_active, bus_ch;
  logic [3:0] bus_reg;
  logic [7:0] ad_out_q;
  logic       ad_drive_q;

  // ---- edge detects against the registered previous level
  logic as_fall, as_rise, ds_fall, ds_rise, intack_rise, hw_reset;
  assign as_fall     = as_q & ~as_n;
  assign as_rise     = ~as_q & as_n;
  assign ds_fall     = ds_q & ~ds_n;
  assign ds_rise     = ~ds_q & ds_n;
  assign intack_rise = ~intack_q & intack_n;
  assign hw_reset    = ~as_n & ~ds_n;

  // /AS and /DS Low together resets the chip once held across two PCLK rises.
  // Once they rise the reset holds through four more PCLK rises, the
  // fifth after the rise being the first out of it.
  logic [1:0] res_cnt;
  logic [2:0] res_hold;
  logic       pin_reset, pin_rst_lo, pin_rst_q;
  assign pin_rst_lo = hw_reset & (res_cnt[1] | (res_cnt[0] & pclk_rise));
  assign pin_reset  = pin_rst_lo | pin_rst_q | (res_hold != 3'd0);

  // The address latch is transparent while /AS is Low; the PCLK-side
  // service sees this record's value, as does IEO.
  logic as_intack_now, ds_iei_now;
  assign as_intack_now = as_n ? as_intack_n : intack_n;
  // A /DS fall is a data strobe only after /AS has risen, and only the
  // first one: the select is spent at that /DS rise until the next /AS.
  logic ds_spent;
  logic ds_strobe;
  assign ds_strobe = ds_fall & as_n & ~ds_spent;
  assign ds_iei_now = ds_strobe ? iei : ds_iei;
  logic [7:0] ad_wr;
  assign ad_wr = ds_strobe ? ad_in : ds_ad;
  // R/W and CS1 are timed to /DS, not latched by /AS.
  logic ds_rw_now, ds_cs1_now;
  assign ds_rw_now  = ds_strobe ? r_w : ds_rw;
  assign ds_cs1_now = ds_strobe ? cs1 : ds_cs1;

  // Strobe edges wait here until the next PCLK rise.
  logic as_fall_p, as_rise_p, ds_fall_p, ds_rise_p, intack_rise_p;
  assign as_fall_p     = pend_as_fall     | as_fall;
  assign as_rise_p     = pend_as_rise     | as_rise;
  assign ds_fall_p     = pend_ds_fall     | ds_strobe;
  assign ds_rise_p     = pend_ds_rise     | ds_rise;
  assign intack_rise_p = pend_intack_rise | intack_rise;

  // ---- address decode (at the /AS rise service) ----------------------------
  // AD4:AD1 = register; A//B (1 = A) on AD5 in Shift Left, AD0 in Shift Right.
  logic [7:0] as_ad_now;
  logic       as_cs_n_now, shift_right_now;
  assign as_ad_now       = as_n ? as_ad   : ad_in;
  assign as_cs_n_now     = as_n ? as_cs_n : cs0_n;
  assign shift_right_now = shift_right & ~pin_reset;

  logic       bus_active_n, bus_ch_n;
  logic [3:0] bus_reg_n;
  always_comb begin
    bus_active_n = bus_active & ~pin_reset;
    bus_ch_n     = bus_ch;
    bus_reg_n    = bus_reg;
    if (pclk_rise && as_rise_p) begin
      bus_active_n = ~as_cs_n_now & as_intack_now;
      if (bus_active_n) begin
        bus_ch_n  = ~(shift_right_now ? as_ad_now[0] : as_ad_now[5]);   // 0 = A
        bus_reg_n = as_ad_now[4:1];
      end
    end
  end

  // A register access is serviced at the PCLK rise that sees the /DS fall;
  // a write held by Wait at the first rise that sees its buffer ready, a
  // read held by Wait at the PCLK fall after the receive load.
  logic       bus_cycle, bus_rd, bus_wr, wait_wr_q, wait_rd_q, rst_busy;
  logic [1:0] rx_fall_svc;
  assign bus_cycle = pclk_rise & ds_fall_p & as_intack_now & bus_active_n & ds_cs1_now & ~rst_busy;
  assign bus_rd    = bus_cycle &  ds_rw_now & ~wait_rd_q | (|rx_fall_svc);
  assign bus_wr    = bus_cycle & ~ds_rw_now & ~wait_wr_q;

  // WR2 and WR9 are the chip's, written from either channel.
  logic [1:0] ch_wr, ch_rd;
  assign ch_wr = {bus_wr & bus_ch_n, bus_wr & ~bus_ch_n};
  assign ch_rd = {bus_rd & bus_ch_n, bus_rd & ~bus_ch_n};

  // Partial read decode: 4-7 read RR0-RR3, 9 RR13, 11 RR15, 14 RR10.
  logic [3:0] rd_reg;
  always_comb begin
    case (bus_reg_n)
      4'd4, 4'd5, 4'd6, 4'd7: rd_reg = {2'b00, bus_reg_n[1:0]};
      4'd9:    rd_reg = 4'd13;
      4'd11:   rd_reg = 4'd15;
      4'd14:   rd_reg = 4'd10;
      default: rd_reg = bus_reg_n;
    endcase
  end

  // Writes take effect where they land in either channel's queue; WR2,
  // WR9 and WR0's chip-level commands act here. If both land at one rise
  // channel B's is taken last.
  logic [1:0] ch_land;
  logic [3:0] ch_land_reg [2];
  logic [7:0] ch_land_dat [2];
  logic       wr2_land, wr9_land, ius_rst_land, shift_land;
  logic [7:0] wr2_dat, wr9_dat;
  logic       shift_dat;
  always_comb begin
    wr2_land = 1'b0; wr9_land = 1'b0; ius_rst_land = 1'b0; shift_land = 1'b0;
    wr2_dat = 8'h00; wr9_dat = 8'h00; shift_dat = 1'b0;
    for (int c = 0; c < 2; c++)
      if (ch_land[c]) begin
        if (ch_land_reg[c] == 4'd2) begin wr2_land = 1'b1; wr2_dat = ch_land_dat[c]; end
        if (ch_land_reg[c] == 4'd9) begin wr9_land = 1'b1; wr9_dat = ch_land_dat[c]; end
        if (ch_land_reg[c] == 4'd0 && ch_land_dat[c][5:3] == 3'd7) ius_rst_land = 1'b1;
        if (ch_land_reg[c] == 4'd0 && c == 1 && ch_land_dat[c][1]) begin
          shift_land = 1'b1; shift_dat = ch_land_dat[c][0];
        end
      end
  end

  // WR9 D7:D6: 01 resets B, 10 resets A, 11 is a hardware reset. The
  // reset holds through four more PCLK rises after the landing. While a
  // reset is held no register access is taken.
  logic       wr9_hw;
  logic [1:0] ch_reset, rst_cmd, rst_hw_hold, rst_hw_q;
  logic [2:0] rst_hold [2];
  assign wr9_hw   = wr9_land && wr9_dat[7:6] == 2'b11;
  assign rst_cmd  = {wr9_land && wr9_dat[7:6] != 2'b00 && wr9_dat[7:6] != 2'b10,
                     wr9_land && wr9_dat[7:6] != 2'b00 && wr9_dat[7:6] != 2'b01};
  assign rst_busy = pin_reset | (|rst_cmd) | (rst_hold[0] != 3'd0) | (rst_hold[1] != 3'd0);
  always_comb
    for (int c = 0; c < 2; c++) begin
      ch_reset[c]    = pin_reset | rst_cmd[c] | (rst_hold[c] != 3'd0);
      rst_hw_hold[c] = rst_hold[c] != 3'd0 && rst_hw_q[c];
    end
  always_ff @(posedge clk)
    for (int c = 0; c < 2; c++)
      if (pin_reset) begin
        rst_hold[c] <= 3'd0; rst_hw_q[c] <= 1'b0;
      end else if (rst_cmd[c]) begin
        rst_hold[c] <= 3'd4; rst_hw_q[c] <= wr9_hw;
      end else if (pclk_rise && rst_hold[c] != 3'd0)
        rst_hold[c] <= rst_hold[c] - 3'd1;

  always_ff @(posedge clk) begin
    as_q     <= as_n;
    ds_q     <= ds_n;
    intack_q <= intack_n;

    if (!as_n) begin
      as_ad       <= ad_in;
      as_cs_n     <= cs0_n;
      as_intack_n <= intack_n;
    end
    ds_spent <= as_n & (ds_spent | ds_rise);
    if (ds_strobe) begin
      ds_ad  <= ad_in;
      ds_iei <= iei;
      ds_rw  <= r_w;
      ds_cs1 <= cs1;
    end

    // /INT is clocked by /AS, selected or not, outside an acknowledge
    // cycle; a Low IEI blocks it.
    if (as_rise && as_intack_n) int_latch <= int_pending & iei;

    res_cnt <= !hw_reset ? 2'd0 : (pclk_rise && !res_cnt[1]) ? res_cnt + 2'd1 : res_cnt;
    pin_rst_q <= pin_rst_lo;
    if (pin_rst_lo)                       res_hold <= 3'd0;
    else if (pin_rst_q)                   res_hold <= 3'd4;
    else if (pclk_rise && res_hold != 3'd0) res_hold <= res_hold - 3'd1;
    bus_active <= bus_active_n;
    bus_ch     <= bus_ch_n;
    bus_reg    <= bus_reg_n;

    if (pclk_rise) begin
      {pend_as_fall, pend_as_rise, pend_ds_rise, pend_intack_rise} <= '0;
      pend_ds_fall <= ds_fall_p & ds_cs1_now & (ds_rw_now ? wait_rd_q : wait_wr_q);
      if (as_fall_p) ad_drive_q <= 1'b0;
      // The drivers are on while CS1 is High and /DS Low, also through a
      // read held by Wait; the data follows at its service.
      if (bus_cycle && ds_rw_now) ad_drive_q <= 1'b1;
      if (bus_rd) begin
        ad_out_q   <= rd_mux;
        ad_drive_q <= 1'b1;
      end
      if (ack) begin
        ius <= ius | (6'h01 << lvl);
        if (!wr9[1]) begin
          ad_out_q   <= wr9[0] ? mod_vec : int_vector;
          ad_drive_q <= 1'b1;
        end
      end
      if (wr2_land)     int_vector  <= wr2_dat;
      if (ius_rst_land) ius         <= ius & ~ius_top;
      if (shift_land)   shift_right <= shift_dat;
      // The acknowledged request releases /INT.
      if (ack) int_latch <= 1'b0;
      if (ds_rise_p || intack_rise_p) ad_drive_q <= 1'b0;
    end else begin
      if (as_fall)     pend_as_fall     <= 1'b1;
      if (as_rise)     pend_as_rise     <= 1'b1;
      if (ds_strobe)   pend_ds_fall     <= 1'b1;
      if (ds_rise)     pend_ds_rise     <= 1'b1;
      if (intack_rise) pend_intack_rise <= 1'b1;
      if (|rx_fall_svc) begin
        ad_out_q     <= rd_mux;
        pend_ds_fall <= 1'b0;
      end
    end
    // A held access abandoned at /DS rise is dropped.
    if (ds_rise && (ds_rw_now ? wait_rd_q : wait_wr_q)) pend_ds_fall <= 1'b0;

    if (pin_reset || wr9_hw || |rst_hw_hold) begin
      ius         <= 6'h00;
      int_latch   <= 1'b0;
    end
    // WR9 Force Hardware Reset keeps the Shift Right/Shift Left bit.
    if (pin_reset) shift_right <= 1'b0;
    // A hardware reset keeps NV and VIS; bits written with the command
    // take.
    if (pin_reset || wr9_hw) wr9 <= wr9 & 6'h03;
    if (wr9_land) wr9 <= wr9_dat[5:0];
  end

  // ---- channels ------------------------------------------------------------
  logic [1:0] ch_txd, ch_trxc_lvl, ch_sync_drive, ch_sync_low;
  logic [2:0] ch_wreq_mode [2];
  logic [1:0] ch_req_tx, ch_req_rx, ch_tbe, ch_rx_any;
  logic [7:0] ch_rd_data [2];
  logic [1:0] ch_rts_n, ch_dtr_n, ch_trxc_drive;
  logic [2:0] ch_ip_cond [2];
  logic [1:0] ch_rx_spec;
  // PCLK level: High from its rise to its fall.
  logic       pclk_hi, pclk_high;
  always_ff @(posedge clk)
    if (pclk_rise)      pclk_hi <= 1'b1;
    else if (pclk_fall) pclk_hi <= 1'b0;
  assign pclk_high = pclk_rise | pclk_hi & ~pclk_fall;
  z8030_scc_channel u_cha (
    .clk(clk), .pclk_rise(pclk_rise), .ds_rise(ds_rise), .ds_up(ds_spent), .ds_fall(ds_strobe),
    .rxd(rxd[0]), .cts_n(cts_n[0]), .dcd_n(dcd_n[0]), .trxc_rise(trxc_rise[0]), .trxc_fall(trxc_fall[0]), .rxc_rise(rxc_rise[0]), .rxc_fall(rxc_fall[0]),
    .txd(ch_txd[0]), .trxc_out_level(ch_trxc_lvl[0]),
    .wr_en(ch_wr[0]), .rd_en(ch_rd[0]), .wr_reg(bus_reg_n), .rd_reg(rd_reg), .wr_data(ad_wr),
    .reset_ch(ch_reset[0]), .reset_hw(pin_reset | wr9_hw | rst_hw_hold[0]),
    .rd_data(ch_rd_data[0]), .ip_cond(ch_ip_cond[0]), .rx_spec(ch_rx_spec[0]), .rts_n(ch_rts_n[0]), .dtr_n(ch_dtr_n[0]), .trxc_drive(ch_trxc_drive[0]),
    .sync_in(sync_in[0]),
    .sync_drive_o(ch_sync_drive[0]), .sync_low_o(ch_sync_low[0]),
    .wreq_mode(ch_wreq_mode[0]), .req_tx(ch_req_tx[0]), .req_rx(ch_req_rx[0]), .tbe(ch_tbe[0]), .rx_any(ch_rx_any[0]),
    .land_en(ch_land[0]), .land_reg(ch_land_reg[0]), .land_dat(ch_land_dat[0])
  );
  z8030_scc_channel u_chb (
    .clk(clk), .pclk_rise(pclk_rise), .ds_rise(ds_rise), .ds_up(ds_spent), .ds_fall(ds_strobe),
    .rxd(rxd[1]), .cts_n(cts_n[1]), .dcd_n(dcd_n[1]), .trxc_rise(trxc_rise[1]), .trxc_fall(trxc_fall[1]), .rxc_rise(rxc_rise[1]), .rxc_fall(rxc_fall[1]),
    .txd(ch_txd[1]), .trxc_out_level(ch_trxc_lvl[1]),
    .wr_en(ch_wr[1]), .rd_en(ch_rd[1]), .wr_reg(bus_reg_n), .rd_reg(rd_reg), .wr_data(ad_wr),
    .reset_ch(ch_reset[1]), .reset_hw(pin_reset | wr9_hw | rst_hw_hold[1]),
    .rd_data(ch_rd_data[1]), .ip_cond(ch_ip_cond[1]), .rx_spec(ch_rx_spec[1]), .rts_n(ch_rts_n[1]), .dtr_n(ch_dtr_n[1]), .trxc_drive(ch_trxc_drive[1]),
    .sync_in(sync_in[1]),
    .sync_drive_o(ch_sync_drive[1]), .sync_low_o(ch_sync_low[1]),
    .wreq_mode(ch_wreq_mode[1]), .req_tx(ch_req_tx[1]), .req_rx(ch_req_rx[1]), .tbe(ch_tbe[1]), .rx_any(ch_rx_any[1]),
    .land_en(ch_land[1]), .land_reg(ch_land_reg[1]), .land_dat(ch_land_dat[1])
  );

  // ---- /W//REQ -----------------------------------------------------------------
  // WR1 D7 enables, D6 picks Request (1) or Wait (0), D5 receive (1) or
  // transmit (0). The access is decoded from the /AS latch with R/W and
  // CS1 as taken at /DS.
  // Wait: a WR8 write with the buffer full, or an RR8 read with it empty,
  // pulls the pin Low at the /DS fall and is held off; the first PCLK rise
  // that sees the buffer ready services it and the pin floats at the next
  // PCLK fall. A /DS rise drops it.
  // On receive the load's PCLK rise counts as ready: the Wait release and
  // the held RR8 read's service come at the next PCLK fall.
  // Request: the buffer state after a PCLK rise reaches the pin at the
  // next PCLK fall, not while /DS is Low. The WR8 write or RR8 read
  // releases it at /DS; a WR8 write holds it released until a fall sees
  // the buffer full. After an RR8 read, Request on Receive asserts again
  // no sooner than the fall after the fifth PCLK rise counted from the /DS
  // rise's PCLK cycle.
  logic       acc_8, acc_a, sel;
  logic [1:0] acc_ch, wait_wr_c, wait_rd_c, wait_wr_cq, wait_rd_cq;
  logic [1:0] wait_q, wait_svc, tx_ds_hold, req_q;
  assign acc_8 = ~as_cs_n & as_intack_n & (as_ad[4:1] == 4'd8);
  assign acc_a = shift_right ? as_ad[0] : as_ad[5];
  assign sel   = ~ds_q & ~as_cs_n & as_intack_n;
  always_comb begin
    for (int c = 0; c < 2; c++) begin
      acc_ch[c]    = acc_8 & (acc_a == (c == 0)) & ds_cs1_now & (ds_rw_now == ch_wreq_mode[c][0]);
      wait_wr_c[c] = acc_8 & (acc_a == (c == 0)) & (ch_wreq_mode[c] == 3'b100) & ~ch_tbe[c];
      wait_rd_c[c] = acc_8 & (acc_a == (c == 0)) & (ch_wreq_mode[c] == 3'b101) & ~ch_rx_any[c];
    end
  end
  // The matching WR8 write or RR8 read being serviced.
  logic [1:0] svc;
  always_comb
    for (int c = 0; c < 2; c++)
      svc[c] = (ch_wreq_mode[c][0] ? bus_rd : bus_wr) & (bus_reg_n == 4'd8) & (bus_ch_n == (c == 1));
  assign wait_wr_q = |wait_wr_cq;
  assign wait_rd_q = |wait_rd_cq;
  always_comb
    for (int c = 0; c < 2; c++)
      rx_fall_svc[c] = pclk_fall & wait_q[c] & (ch_wreq_mode[c] == 3'b101) & ch_rx_any[c];

  // Justification: the Wait decision, registered off the bus service path.
  always_ff @(posedge clk) begin
    wait_wr_cq <= wait_wr_c;
    wait_rd_cq <= wait_rd_c;
  end

  always_ff @(posedge clk) begin
    for (int c = 0; c < 2; c++) begin
      if (ch_reset[c] || ds_rise)
        wait_q[c] <= 1'b0;
      else if (ds_strobe && ds_cs1_now && (ds_rw_now ? wait_rd_cq[c] & ~ch_rx_any[c] : wait_wr_cq[c]))
        wait_q[c] <= 1'b1;
      else if (pclk_fall && (ch_wreq_mode[c][2:1] != 2'b10 || wait_svc[c] ||
                             ch_wreq_mode[c][0] & ch_rx_any[c]))
        wait_q[c] <= 1'b0;
      // A held access serviced at a rise releases the pin at the next fall
      // whatever the buffer state by then.
      wait_svc[c] <= wait_q[c] & (wait_svc[c] | svc[c]) & ~ds_rise;
    end
  end

  always_ff @(posedge clk) begin
    for (int c = 0; c < 2; c++) begin
      if (ch_reset[c])
        tx_ds_hold[c] <= 1'b0;
      else if (ds_strobe && acc_ch[c])
        tx_ds_hold[c] <= 1'b1;
      else if (pclk_fall && (~ch_tbe[c] || ch_wreq_mode[c][0]))
        tx_ds_hold[c] <= 1'b0;
    end
  end

  // PCLK rises from the PCLK cycle (fall to fall) holding the RR8 read's
  // /DS rise, that cycle's rise first; 7 while the read's /DS is Low.
  logic [2:0] rd8_rises [2];
  always_ff @(posedge clk) begin
    for (int c = 0; c < 2; c++) begin
      if (ch_reset[c])
        rd8_rises[c] <= 3'd5;
      else if (ds_strobe && acc_ch[c] && ch_wreq_mode[c][0])
        rd8_rises[c] <= 3'd7;
      else if (ds_rise && rd8_rises[c] == 3'd7)
        rd8_rises[c] <= {2'b00, pclk_high};
      else if (pclk_rise && rd8_rises[c] < 3'd5)
        rd8_rises[c] <= rd8_rises[c] + 3'd1;
    end
  end

  // The pin takes a landed WR1 D7 at the next PCLK fall.
  logic [1:0] pin_en;
  always_ff @(posedge clk)
    for (int c = 0; c < 2; c++)
      if (ch_reset[c])    pin_en[c] <= 1'b0;
      else if (pclk_fall) pin_en[c] <= ch_wreq_mode[c][2];

  always_ff @(posedge clk) begin
    for (int c = 0; c < 2; c++) begin
      if (ch_reset[c] || (ds_strobe && acc_ch[c]))
        req_q[c] <= 1'b0;
      else if (pclk_fall && !sel)
        req_q[c] <= (ch_wreq_mode[c][2:1] == 2'b11) &
                    (ch_wreq_mode[c][0] ? ch_req_rx[c] & rd8_rises[c] == 3'd5 : ch_req_tx[c] & ~tx_ds_hold[c]);
    end
  end

  // ---- interrupt pending bits -------------------------------------------------
  // One IP bit per source, by level: A Rx, A Tx, A Ext, B Rx, B Tx, B Ext.
  // IP bits change only at an /AS rise. A condition passes two /AS-clocked
  // stages and the third rise sets its IP bit; the first rise after the
  // condition clears, even briefly, clears the bit and restarts the stages.
  logic [5:0] ip_cond, ip_st0, ip_st1, ip_arm, ip_arm_now, ip_clr, ip_held, ip;
  assign ip_cond    = {ch_ip_cond[0], ch_ip_cond[1]};
  assign ip_held    = ip_cond & ~ip_clr;
  assign ip_arm_now = as_rise ? (ip_arm | ip_st1) & ip_held : ip_arm;
  assign ip         = ip_arm_now;
  always_ff @(posedge clk) begin
    if (as_rise) begin
      ip_st0 <= ip_cond;
      ip_st1 <= ip_st0 & ip_held;
      ip_arm <= ip_arm_now;
    end
    // A clear seen since the last /AS rise.
    ip_clr <= as_rise ? 6'h00 : ip_clr | ~ip_cond;
    for (int c = 0; c < 2; c++)
      if (ch_reset[c]) begin
        ip_st0[5 - 3 * c -: 3] <= 3'b000;
        ip_st1[5 - 3 * c -: 3] <= 3'b000;
        ip_arm[5 - 3 * c -: 3] <= 3'b000;
      end
  end

  // An IUS bit blocks its level and those below.
  logic [5:0] lvl_req;
  assign lvl_req = ip;

  // The highest request's level, and the IUS bit above all others.
  logic [2:0] lvl;
  logic [5:0] ius_top;
  always_comb begin
    lvl     = 3'd0;
    ius_top = 6'h00;
    for (int i = 0; i < 6; i++) begin
      if (lvl_req[i]) lvl = 3'(i);
      if (ius[i])     ius_top = 6'h01 << i;
    end
  end

  // Vector status: A Rx 11x, A Tx 100, A Ext 101, B Rx 01x, B Tx 000,
  // B Ext 001; x = special condition.
  logic [2:0] src;
  always_comb begin
    case (lvl)
      3'd5:    src = {2'b11, ch_rx_spec[0]};
      3'd4:    src = 3'b100;
      3'd3:    src = 3'b101;
      3'd2:    src = {2'b01, ch_rx_spec[1]};
      3'd1:    src = 3'b000;
      default: src = 3'b001;
    endcase
  end

  logic [7:0] mod_vec;
  logic       mie, ack, ack_cyc, ack_cyc_now;
  assign mie         = wr9[3];
  assign int_pending = mie & |lvl_req & ~|(ius >> lvl);
  // An /AS rise with INTACK Low starts an acknowledge cycle, which lasts
  // to the next /AS rise.
  assign ack_cyc_now = as_rise ? ~as_intack_n : ack_cyc;
  always_ff @(posedge clk) ack_cyc <= ack_cyc_now & ~pin_reset & ~wr9_hw & ~|rst_hw_hold;
  // An acknowledge needs IEI High at the /DS fall; it takes the highest
  // IP bit with no IUS at or above it.
  assign ack       = pclk_rise & ds_fall_p & ~as_intack_now & ds_iei_now & int_pending;
  // Status High puts the code bit-reversed in V6:V4, Status Low in V3:V1.
  assign mod_vec   = wr9[4] ? {int_vector[7], src[0], src[1], src[2], int_vector[3:0]}
                            : {int_vector[7:4], src, int_vector[0]};

  // RR2 is the stored vector; channel B reads it modified by the highest
  // IP, whatever MIE and the IUS bits, with status 011 when none. RR3
  // exists in channel A only.
  logic [2:0] rr2_src;
  logic [7:0] rr2_vec, rd_mux;
  assign rr2_src = |lvl_req ? src : 3'b011;
  assign rr2_vec = wr9[4] ? {int_vector[7], rr2_src[0], rr2_src[1], rr2_src[2], int_vector[3:0]}
                          : {int_vector[7:4], rr2_src, int_vector[0]};
  always_comb begin
    case (rd_reg)
      4'd2:    rd_mux = bus_ch_n ? rr2_vec : int_vector;
      4'd3:    rd_mux = bus_ch_n ? 8'h00 : {2'b00, lvl_req};
      default: rd_mux = ch_rd_data[bus_ch_n];
    endcase
  end

  // ---- outputs ---------------------------------------------------------------
  always_comb begin
    ad_out     = ad_out_q;
    ad_drive   = ad_drive_q & ~ds_n;   // release on /DS High is combinational
    int_n      = ~int_latch;
    // An SCC with an IP bit set holds IEO Low through an acknowledge
    // cycle; DLC forces it Low.
    ieo        = ~wr9[2] & iei & (ius == 6'h00) & ~(ack_cyc_now & mie & |lvl_req);
    txd        = ch_txd;
    rts_n      = ch_rts_n;
    dtr_n      = ch_dtr_n;
    trxc_out   = ch_trxc_lvl;
    trxc_drive = ch_trxc_drive;
    sync_out   = ch_sync_drive & ~ch_sync_low;
    sync_drive = ch_sync_drive;
    for (int c = 0; c < 2; c++) begin
      wreq_drive[c] = ch_wreq_mode[c][1] | (pin_en[c] & wait_q[c]);
      wreq_out[c]   = ch_wreq_mode[c][1] & ~(pin_en[c] & req_q[c]);
    end
  end

  // ---- lint waivers: AD7:6 are not decoded; WR9 D5 (software INTACK) is CMOS only ----
  // verilator lint_off UNUSEDSIGNAL
  logic unused_ok;
  assign unused_ok = ^{as_ad_now[7:6], wr9[5]};
  // verilator lint_on UNUSEDSIGNAL

endmodule

`default_nettype wire
