// z8030_scc_channel -- one Z8030 SCC serial channel (A or B).
//
// The vector bench pokes and peeks these by hierarchical name
// (z8030_scc.u_cha.<name> / u_chb.<name>); keep the names or update its
// field table in the same change.
//
// Clocking: single fabric clock `clk`; `pclk_rise`
// is a one-master-clock edge pulse from the board divider -- never a clock.
// /RTxC and /TRxC arrive as rise/fall pulse pairs; the pin level is rebuilt
// here and sampled at PCLK rises (prev_* update only under pclk_rise). Everything in
// this module commits on posedge clk when pclk_rise is high.
//
// Blocks:
//   1. WR write / RR read mux (via top)
//   2. WR0 command
//   3. DCD/CTS/SYNC transitions + ext/status latch
//   4. BRG down counter + WR11 mux
//   5. TX FSM, the write delay to the transmitter and the buffer status delay
//   6. RX FSM + 3-deep FIFO + latches

`default_nettype none

module z8030_scc_channel (
  input  logic        clk,
  input  logic        pclk_rise,     // PCLK rises on this master clock (one-clock pulse)
  input  logic        ds_rise,       // /DS rises on this master clock
  input  logic        ds_up,         // /DS has risen since the access's /DS fall
  input  logic        ds_fall,       // the access's /DS fall is on this master clock

  // serial / modem pins
  input  logic        rxd,
  input  logic        cts_n,
  input  logic        dcd_n,
  input  logic        trxc_rise,     // /TRxC rises on this master clock (one-clock pulse)
  input  logic        trxc_fall,     // /TRxC falls on this master clock (one-clock pulse)
  input  logic        rxc_rise,      // /RTxC rises on this master clock (one-clock pulse)
  input  logic        rxc_fall,      // /RTxC falls on this master clock (one-clock pulse)
  input  logic        sync_in,       // /SYNC pin level
  output logic        txd,
  output logic        trxc_out_level, // /TRxC output level

  // register port (from the top's bus decode)
  input  logic        wr_en,         // write this channel's register wr_reg
  input  logic        rd_en,         // read strobe for rd_reg (RR8 pops the FIFO)
  input  logic [3:0]  wr_reg,
  input  logic [3:0]  rd_reg,
  input  logic [7:0]  wr_data,
  input  logic        reset_ch,      // channel reset (WR9 command or hardware)
  input  logic        reset_hw,      // ... the hardware flavour
  output logic [7:0]  rd_data,       // RR0/1/8/10/12/13/15; others read 0
  output logic [2:0]  ip_cond,       // {Rx, Tx, Ext/Status} interrupt conditions
  output logic        rx_spec,       // the Rx condition is a special one
  output logic        rts_n,         // WR5 D1, held Low under Auto Enables until sent
  output logic        dtr_n,         // WR5 D7, or the transmit request (WR14 D2)
  output logic        trxc_drive,    // WR11 D2, unless /TRxC is a clock source
  output logic        sync_drive_o,  // /SYNC is an output (monosync, bisync, SDLC)
  output logic        sync_low_o,    // ... and is Low: a sync match or flag
  output logic [2:0]  wreq_mode,     // WR1 D7:D5, the /W//REQ function
  output logic        req_tx,        // transmit request: buffer empty as /W//REQ sees it, not ending a CRC
  output logic        req_rx,        // receive request: a character at the exit, not locked
  output logic        tbe,           // the transmit buffer is empty as /W//REQ sees it
  output logic        rx_any,        // RR0 D0
  // the queued write landing at this PCLK rise, for WR2, WR9 and WR0's
  // chip-level commands
  output logic        land_en,
  output logic [3:0]  land_reg,
  output logic [7:0]  land_dat
);
  /*verilator inline_module*/

  localparam logic [15:0] WR_HELD = 16'b1111_1100_1111_1010;
  // Write queue depth: with one service per PCLK rise and each write
  // landing by the fifth rise after its /DS edge, no more than five are
  // on their way; within the recovery time only one.
  localparam int WQ = 5;

  typedef enum logic [2:0] {TX_IDLE, TX_START, TX_DATA, TX_PARITY, TX_STOP} tx_state_e;
  typedef enum logic [2:0] {RX_IDLE, RX_START, RX_DATA, RX_PARITY, RX_STOP} rx_state_e;
  // SDLC Loop: who drives TxD.
  typedef enum logic [1:0] {LP_TX, LP_GATES, LP_DLY} lp_own_e;

  // ---- register inventory -------------------------------------------------
  logic [7:0]  wr [16];              // WR1, WR3-WR7, WR10-WR15; WR0 is commands, WR2 and WR9 are the chip's, WR8 is tx_buf
  logic [7:0]  tx_buf;               // TBR
  logic        tx_buf_v;             // TBR holds a character
  logic        tx_buf_empty;         // RR0 D2: the buffer state as the status shows it
  logic        tx_all_sent;          // RR1 D0
  logic [7:0]  rx_fifo_data [3];
  logic [3:0]  rx_fifo_err  [3];     // RR1 D7:D4: end of frame, CRC/framing, overrun, parity
  logic [1:0]  rx_fifo_len;          // 0..3
  logic [1:0]  rx_err_sticky;        // overrun, parity
  logic [1:0]  rx_held;              // End of Frame, CRC error of the last character read
  // Receive stage ahead of the FIFO, entry 0 oldest: data, RR1 D7:D4,
  // residue, PCLK rises left.
  logic        rs_v    [2];
  logic [7:0]  rs_data [2];
  logic [3:0]  rs_err  [2];
  logic [3:1]  rs_res  [2];
  logic [3:0]  rs_cnt  [2];
  logic [3:1]  rx_res_vis;           // RR1 D3:D1, from the last character loaded
  logic [2:0]  rx_shift_err;         // framing, -, parity
  logic        tx_underrun_eom;      // RR0 D6
  logic [15:0] baud_counter;         // BRG down counter
  logic        brg_out;              // BRG output flip-flop
  logic        brg_reload;           // zero count reached: the next BRG clock loads the counter
  logic        brg_zc;               // Zero Count: from the count reaching 0 to the reload
  logic        brg_sync;             // the enable has been taken by a BRG clock: later clocks count
  rx_state_e   rx_state;
  logic [7:0]  rx_shift;
  logic [3:0]  rx_bit_count;
  logic [6:0]  rx_sub_count;         // 1..64
  logic        rx_break;             // RR0 D7 live
  logic        txd_q;
  logic        tx_break;             // Send Break as taken at a bit cell
  tx_state_e   tx_state;
  logic [7:0]  tx_shift;             // TSR
  logic [3:0]  tx_bit_count;
  logic [6:0]  tx_sub_count;
  logic [1:0]  tx_stop_bit;
  logic        tx_ip;
  logic        crc_end;              // the flag or sync after a CRC loaded this PCLK
  logic [1:0]  tbe_hold;             // loads left of a CRC (1) or abort and flag (2)
  logic        tbe_vis;              // RR0 D2 held 0 from the CRC or abort to the flag after it
  logic        pin_full;             // the buffer as /W//REQ sees it
  logic        pin_crc;              // /W//REQ Request pulse after a CRC
  logic        dtr_full;             // the buffer as /DTR//REQ sees it
  // PCLK rises until a status change shows (0 none): the buffer empty, the
  // CRC hold, its end; the /W//REQ empty state, its CRC pulse.
  logic [2:0]  ev_emp, ev_hold, ev_ipc, ev_pin, ev_pcrc;
  logic [2:0]  ev_eom;               // PCLK rises to Tx Underrun/EOM set by a CRC, abort or no-CRC load
  // Writes on their way to the registers, oldest in entry 0: armed at
  // the /DS rise, then PCLK rises to go.
  logic        wq_v [WQ], wq_arm [WQ];
  logic [2:0]  wq_cnt [WQ];
  logic [3:0]  wq_reg [WQ];
  logic [7:0]  wq_dat [WQ];
  logic        rx_int_next_char;
  logic        rx_int_forced;
  logic        rx_lock;              // a special character read holds the FIFO exit
  logic        ext_ip;
  logic        dcd_latch;
  logic        cts_latch;
  logic        dcd_sync1;            // DCD sync stage
  logic        cts_sync1;            // CTS sync stage
  logic        ext_latch_closed;
  logic        break_latch;
  logic        underrun_latch;
  logic        brk_seen;             // a Break/Abort edge while the latch was closed
  logic        prev_rtxc;
  logic        prev_trxc;
  logic        trxc_out_lvl;
  logic        rts_hold;             // Auto Enables /RTS hold
  // SDLC framing
  logic [15:0] sd_tx_sr;             // bits still to send, LSB first
  logic [4:0]  sd_tx_n;
  logic [1:0]  sd_tx_kind;           // 0 flag/mark/abort, 1 data, 2 CRC
  logic [2:0]  sd_tx_ones;
  logic [15:0] sd_tx_crc;
  logic [7:0]  sd_tx_pipe;           // zero inserter delay; TxD is D5
  logic        sd_hunt, sd_in_frame, sd_rx_chars, hunt_latch;
  logic [7:0]  sd_rx_raw;            // last 8 line bits, newest in D7
  logic [3:0]  sd_rx_ones, sd_rx_nb, sd_rx_cnt;
  logic [31:14] sd_rx_hist;          // received bits, newest in D31
  logic        sd_rx_h13;            // ... and the bit below D14
  logic [15:0] sd_rx_crc;
  logic [3:1]  sd_residue;           // RR1 D3:D1
  // Byte sync
  logic        sd_tx_crc_on;         // WR5 D0 taken with the character
  logic [1:0]  sd_rx_pend;           // bits until the assembled character loads
  logic        sd_crc_on, sd_strip_prev, sd_sync_out, sync_pin;
  // SDLC Loop
  logic        lp_on, lp_send, lp_poll, lp_bit, lp_eop, lp_h, lp_b;
  lp_own_e     lp_own;
  logic [2:0]  lp_drain;
  // DPLL and line coding
  logic        dp_on, dp_search, dp_brg, dp_fm, dp_seen, dp_miss1, dp_miss2;
  logic [4:0]  dp_cnt;
  logic [1:0]  dp_adj, dp_next, dp_miss_n; // corrections: 1 add, 2 drop a count
  logic        dp_clk, dp_rx_in, dp_rxo, dp_txo, tx_line, tx_raw, rx_prev;
  // live modem levels (pin sampled at PCLK rise, active-high)
  logic        dcd_live;
  logic        cts_live;

  // No power-up values: every flop starts at 0 until the /AS+/DS hardware
  // reset sets the reset state.

  // ---- status and read mux ------------------------------------------------
  // Modes from WR4: SDLC, byte sync (mono, bi, external) and external sync.
  function automatic logic is_sdlc(input logic [5:2] m);
    is_sdlc = m == 4'b1000;
  endfunction
  function automatic logic is_bsync(input logic [5:2] m);
    is_bsync = m[3:2] == 2'b00 && m[5:4] != 2'b10;
  endfunction
  function automatic logic is_ext_sync(input logic [5:2] m);
    is_ext_sync = m == 4'b1100;
  endfunction
  logic sdlc, ext_sync;
  assign sdlc     = is_sdlc(wr[4][5:2]);
  assign ext_sync = is_ext_sync(wr[4][5:2]);
  logic       rx_avail, sync_mode;
  logic [3:0] rx_vis_err;
  assign rx_avail   = rx_fifo_len != 2'd0;
  assign sync_mode  = wr[4][3:2] == 2'b00;
  // End of Frame reads 0 outside SDLC. In sync and SDLC it and CRC error
  // keep the last character's status with the FIFO empty.
  assign rx_vis_err = (rx_avail ? (rx_fifo_err[0] & {sdlc, 3'b100})
                                : {rx_held[1] & sdlc, rx_held[0] & sync_mode, 2'b00})
                     | {2'b00, rx_err_sticky};
  // An output in every sync mode but External Sync; the crystal option
  // takes the pin.
  assign sync_drive_o = sync_mode && !ext_sync && !wr[11][7];

  logic dcd_rr0, cts_rr0, brk_rr0, unr_rr0;
  // A closed latch holds only the bits whose WR15 enable is set.
  assign dcd_rr0 = ext_latch_closed & wr[15][3] ? dcd_latch      : dcd_sync1;
  assign cts_rr0 = ext_latch_closed & wr[15][5] ? cts_latch      : cts_sync1;
  assign brk_rr0 = ext_latch_closed & wr[15][7] ? break_latch    : rx_break;
  assign unr_rr0 = ext_latch_closed & wr[15][6] ? underrun_latch : tx_underrun_eom;
  logic hunt_rr0, zc_rr0, hunt_live, ext_diff;
  // Zero Count is never latched, and 0 with WR15 D1 clear.
  assign zc_rr0 = brg_zc & wr[15][1];
  assign hunt_live = (sync_mode && !ext_sync) ? sd_hunt : ~sync_pin & ~wr[11][7];
  assign hunt_rr0 = ext_latch_closed & wr[15][4] ? hunt_latch : hunt_live;
  // A latched source that moved an odd number of times, a Break/Abort
  // edge, a Zero Count still set or Tx Underrun/EOM set since: Reset
  // Ext/Status closes the latch again.
  assign ext_diff = (wr[15][3] & (dcd_latch != dcd_sync1)) | (wr[15][5] & (cts_latch != cts_sync1)) |
                    (wr[15][4] & (hunt_latch != hunt_live)) | brk_seen | zc_rr0 |
                    (wr[15][6] & tx_underrun_eom & ~underrun_latch);

  always_comb begin
    case (rd_reg)
      4'd0:    rd_data = {brk_rr0, unr_rr0, cts_rr0, hunt_rr0, dcd_rr0, tx_buf_empty & ~tbe_vis,
                          zc_rr0, rx_avail};
      4'd1:    rd_data = {rx_vis_err, sdlc ? rx_res_vis : 3'b011, tx_all_sent | sync_mode};
      4'd8:    rd_data = rx_avail ? rx_fifo_data[0] : 8'h00;
      // The missing-clock bits read 0 in NRZI.
      4'd10:   rd_data = {dp_miss1 & dp_fm, dp_miss2 & dp_fm, 1'b0, lp_send, 2'd0, lp_on & ~wr[4][4], 1'b0};
      4'd12:   rd_data = wr[12];
      4'd13:   rd_data = wr[13];
      4'd15:   rd_data = wr[15] & 8'hFA;
      default: rd_data = 8'h00;
    endcase
  end


  // Overrun and End of Frame are special, framing only async, parity
  // only with WR1 D2. The CRC error rides every sync character.
  logic rx_special, rx_fire;
  assign rx_special = rx_vis_err[1] | rx_vis_err[3] | (rx_vis_err[2] & ~sync_mode) |
                      (rx_vis_err[0] & wr[1][2]);
  always_comb begin
    case (wr[1][4:3])
      2'b01:   rx_fire = rx_special | rx_int_forced;
      2'b10:   rx_fire = 1'b1;
      2'b11:   rx_fire = rx_special;
      default: rx_fire = 1'b0;
    endcase
  end

  // ---- next state ----------------------------------------------------------
  // Bus side first (reset, register write, WR0 command), then -- on a PCLK
  // rise -- one step of the ext/status sampler, BRG, clock mux and
  // transmitter, all seeing what the bus just did.
  logic [7:0]  n_wr [16];
  logic [7:0]  n_tx_buf, n_tx_shift, tx_ld;
  logic        n_tx_buf_v, n_tbe_vis, n_pin_full, n_pin_crc, n_dtr_full;
  logic [2:0]  n_ev_emp, n_ev_hold, n_ev_ipc, n_ev_pin, n_ev_pcrc, n_ev_eom, tdly;
  logic        n_wq_v [WQ], n_wq_arm [WQ];
  logic [2:0]  n_wq_cnt [WQ];
  logic [3:0]  n_wq_reg [WQ];
  logic [7:0]  n_wq_dat [WQ];
  logic        wq_put, wq8, land8, tx_ready, tx_take, tx_hold_go, tx_ipc_go, tx_eom_go;
  logic        tsync;
  logic [6:0]  cm_half;
  logic        n_tx_buf_empty, n_tx_all_sent, n_tx_underrun_eom, n_tx_ip, n_txd, n_crc_end;
  logic [1:0]  n_tbe_hold;
  tx_state_e   n_tx_state;
  logic [3:0]  n_tx_bit_count;
  logic [6:0]  n_tx_sub_count;
  logic [1:0]  n_tx_stop_bit;
  logic [15:0] n_baud_counter;
  logic        n_brg_out, n_brg_reload, n_brg_sync, n_tx_break, n_brg_zc;
  logic        n_ext_ip, n_ext_latch_closed;
  logic        n_dcd_latch, n_cts_latch, n_break_latch, n_underrun_latch, n_brk_seen;
  logic        n_dcd_sync, n_cts_sync, n_trxc_out_lvl, n_rts_hold;
  logic [7:0]  n_rx_fifo_data [3];
  logic [3:0]  n_rx_fifo_err  [3];
  logic [1:0]  n_rx_fifo_len;
  logic [1:0]  n_rx_err_sticky, n_rx_held;
  logic        n_rs_v    [2];
  logic [7:0]  n_rs_data [2];
  logic [3:0]  n_rs_err  [2];
  logic [3:1]  n_rs_res  [2];
  logic [3:0]  n_rs_cnt  [2];
  logic [3:1]  n_rx_res_vis;
  logic        rs_ld;
  logic [3:0]  rs_n;
  logic        rx_err_rst;
  logic [2:0]  n_rx_shift_err;
  logic [7:0]  n_rx_shift;
  rx_state_e   n_rx_state;
  logic [3:0]  n_rx_bit_count;
  logic [6:0]  n_rx_sub_count;
  logic        n_rx_break, n_rx_int_next_char, n_rx_int_forced, n_rx_lock, rx_pop;

  // /RTxC and /TRxC levels rebuilt from the edge pulses; the wire is the
  // pin level on this master clock (a pulse on this clock already counts).
  logic        rxc_lvl_q, trxc_lvl_q, rxc_in, trxc_in;
  assign rxc_in  = rxc_rise  | (rxc_lvl_q  & ~rxc_fall);
  assign trxc_in = trxc_rise | (trxc_lvl_q & ~trxc_fall);
  always_ff @(posedge clk) begin
    rxc_lvl_q  <= rxc_in;
    trxc_lvl_q <= trxc_in;
  end

  logic        dcd_now, cts_now, rtxc_up, trxc_up, brk_now;
  assign dcd_now   = ~dcd_n;
  assign cts_now   = ~cts_n;
  assign rtxc_up   = ~prev_rtxc & rxc_in;
  assign trxc_up   = ~prev_trxc & trxc_in;
  assign brk_now   = reset_ch ? 1'b0 : rx_break;

  // The conditions behind the IP bits, which the /AS stages set. A pin
  // transition counts in the master clock it happens.
  logic ext_pin_edge;
  assign ext_pin_edge = ((is_ext_sync(wr[4][5:2]) || !sync_mode) && !wr[11][7] &&
                         sync_pin != sync_in && wr[15][4]) ||
                        ((dcd_now != dcd_sync1) && wr[15][3]) || ((cts_now != cts_sync1) && wr[15][5]);
  assign ip_cond = {rx_avail & rx_fire, tx_ip & wr[1][1], (ext_ip | ext_pin_edge) & wr[1][0]};
  assign rx_spec = rx_special;

  // The transmitter's line: NRZI and FM drive the coded line in any x1
  // mode; Send Break holds it Low; Loop Mode off loop passes RxD through.
  logic        tx_out, rx_in;
  assign tx_out = ((sdlc && lp_own == LP_GATES) ? rxd :
                   (wr[10][6:5] != 2'd0 && (wr[4][3:2] == 2'b00 || wr[4][7:6] == 2'b00)) ? tx_line : txd_q)
                  & ~tx_break;

  // The oldest queued write lands at this PCLK rise.
  logic       w_en;
  logic [3:0] w_reg;
  logic [7:0] w_dat;
  assign land_en  = pclk_rise && wq_v[0] && wq_arm[0] && wq_cnt[0] == 3'd1;
  assign land_reg = wq_reg[0];
  assign land_dat = wq_dat[0];
  assign w_en  = land_en && !reset_ch;
  assign w_reg = wq_reg[0];
  assign w_dat = wq_dat[0];
  // WR14 D4 Local Loopback feeds that line to the receiver, TxD still
  // carrying it. D3 Auto Echo drives TxD from RxD and wins when both are
  // set. The DPLL always listens to the RxD pin.
  assign rx_in  = (wr[14][4] && !wr[14][3]) ? tx_out : rxd;

  logic        brg_edge, brg_lvl, tx_edge, tx_en, tx_par, tx_two_stop, tx_half_stop;
  logic        x1;
  logic [6:0]  cm_end;               // sub count bits that mark a full bit
  logic [3:0]  tx_bits, tx_sh_bits;  // bits of the TBR's and of the TSR's character
  logic [7:0]  tx_mask, tx_sh_mask;
  logic        tx_pbit;              // parity of the buffered character (sync modes)
  logic [2:0]  cmd;
  logic        auto_en, dcd_off;
  logic        rx_edge, rx_par;
  logic [3:0]  rx_bits;
  logic [6:0]  rx_mid;
  logic [3:0]  rx_err;
  logic [7:0]  rx_fill, rx_data;
  logic        rx_push;
  logic [15:0] n_sd_tx_sr, n_sd_tx_crc, n_sd_rx_crc;
  logic [4:0]  n_sd_tx_n;
  logic [1:0]  n_sd_tx_kind;
  logic [2:0]  n_sd_tx_ones;
  logic [7:0]  n_sd_tx_pipe, n_sd_rx_raw, sd_char;
  logic [3:1]  n_sd_residue;
  logic        tx_crc_go, rx_crc_go, rx_crc_b, rx_crc_pre, rx_crc_post, rx_crc_chk;
  logic        n_sd_hunt, n_sd_in_frame, n_sd_rx_chars, n_hunt_latch;
  logic [3:0]  n_sd_rx_ones, n_sd_rx_nb, n_sd_rx_cnt;
  logic [31:14] n_sd_rx_hist;
  logic        n_sd_rx_h13, sd_par_err;
  logic [3:0]  sd_n;
  logic        sd_out, sd_b, sd_del, sd_done;
  logic        sd_mode, bs_mode, bs_ext, bs_load, n_sd_tx_crc_on, n_sd_crc_on;
  logic        n_sd_strip_prev, n_sd_sync_out, n_sync_pin, sync_hit;
  logic [1:0]  n_sd_rx_pend;
  logic        n_lp_on, n_lp_send, n_lp_poll, n_lp_bit, n_lp_eop, n_lp_h, n_lp_b, lp_loop, lp_rep, sd_cut, bs_hold;
  logic [2:0]  n_lp_drain;
  lp_own_e     n_lp_own;
  logic [15:0] sd_fill;
  logic        crc_mid;              // data written during CRC byte 1 loads over byte 2
  logic [3:0]  sd_slot;
  logic [3:0]  bs_n, bs_w;
  logic [8:0]  bs_win;
  logic        bs_par_err;
  logic        n_dp_on, n_dp_search, n_dp_brg, n_dp_fm, n_dp_seen, n_dp_miss1, n_dp_miss2;
  logic [4:0]  n_dp_cnt;
  logic [1:0]  n_dp_adj, n_dp_next, n_dp_miss_n, enc;
  logic        n_dp_clk, n_dp_rx_in, n_dp_rxo, n_dp_txo, n_tx_line, n_tx_raw, n_rx_prev;
  logic        dclk, d_rx, d_tx, drr, drf, dtr, dtf, brg_fall, tx_mid, rx_half, rxa;
  logic [5:0]  d_h;
  logic [1:0]  dp_srx, dp_stx;        // outputs after the next count: NRZI in D0, FM in D1
  logic [4:0]  s_cnt;
  logic        s_adj;
  logic        d_step, ext_mid, dcd_mid, cts_mid, sync_edge, dc_edge;
  logic        rx_dec;

  // Five or less (TM Table 7-3): 1111000D sends one bit, 111000DD two,
  // 11000DDD three, 1000DDDD four, 000DDDDD five; five less the leading
  // 1s of D7:D4.
  function automatic logic [2:0] five_len(input logic [7:4] d);
    casez (d)
      4'b1111: five_len = 3'd1;
      4'b1110: five_len = 3'd2;
      4'b110?: five_len = 3'd3;
      4'b10??: five_len = 3'd4;
      default: five_len = 3'd5;
    endcase
  endfunction

  // One bit into a bit-reversed CRC register: CRC-CCITT, or CRC-16 with WR5 D2.
  function automatic logic [15:0] crc_step(input logic [15:0] c, input logic b, input logic crc16);
    crc_step = {1'b0, c[15:1]} ^ ((c[0] ^ b) ? (crc16 ? 16'hA001 : 16'h8408) : 16'h0000);
  endfunction

  // A character snapshot: the newest assembled bit lands in D(n-1),
  // later line bits above it. Nine bits (8 and parity) keep the first 8.
  function automatic logic [7:0] sd_snap(input logic [24:13] h, input logic [3:0] n);
    case (n)
      4'd5:    sd_snap = h[24:17];
      4'd6:    sd_snap = h[23:16];
      4'd7:    sd_snap = h[22:15];
      4'd9:    sd_snap = h[20:13];
      default: sd_snap = h[21:14];
    endcase
  endfunction

  // RR0 D4: Hunt in monosync, bisync and SDLC; else 1 while /SYNC is Low,
  // 0 with the crystal oscillator.
`define SCC_HUNT ((n_wr[4][3:2] == 2'b00 && !is_ext_sync(n_wr[4][5:2])) ? n_sd_hunt : \
                  ~n_sync_pin & ~n_wr[11][7])

  // The newest line bits against the receive sync, left-justified in WR7:WR6.
  function automatic logic sync_match(input logic [15:0] h, input logic [7:0] w7, input logic [7:0] w6,
                                      input logic bi, input logic six);
    if (bi && six)  sync_match = h[15:4] == {w7, w6[7:4]};
    else if (bi)    sync_match = h == {w7, w6};
    else if (six)   sync_match = h[15:10] == w7[7:2];
    else            sync_match = h[15:8] == w7;
  endfunction

  // Break/Abort closes the latch even while it is closed.
`define SCC_BRK_RAISE begin \
    n_brk_seen = n_brk_seen | n_ext_latch_closed; \
    `SCC_EXT_RAISE \
  end

  // A character boundary ends one step of the TBE hold; the last step,
  // the end of the 16 bits, ends the hold and sets Tx IP, the transmitter
  // enabled or not.
`define SCC_TBE_STEP begin \
    if (n_tbe_hold != 2'd0) begin \
      tx_ipc_go = tx_ipc_go | (n_tbe_hold == 2'd1); \
      n_tbe_hold = n_tbe_hold - 2'd1; \
    end \
  end

  // Close the ext/status latch over the values of this moment.
`define SCC_EXT_RAISE begin \
    n_ext_ip = 1'b1; \
    if (!n_ext_latch_closed) begin \
      n_ext_latch_closed = 1'b1; \
      n_dcd_latch = n_dcd_sync; n_cts_latch = n_cts_sync; n_break_latch = n_rx_break; \
      n_underrun_latch = n_tx_underrun_eom; n_hunt_latch = `SCC_HUNT; \
    end \
  end

  always_comb begin
    n_sd_tx_sr = sd_tx_sr; n_sd_tx_n = sd_tx_n; n_sd_tx_kind = sd_tx_kind;
    n_sd_tx_ones = sd_tx_ones; n_sd_tx_crc = sd_tx_crc; n_sd_tx_pipe = sd_tx_pipe;
    n_sd_hunt = sd_hunt; n_sd_in_frame = sd_in_frame; n_sd_rx_chars = sd_rx_chars;
    n_hunt_latch = hunt_latch; n_sd_rx_raw = sd_rx_raw; n_sd_rx_ones = sd_rx_ones;
    n_sd_rx_nb = sd_rx_nb; n_sd_rx_cnt = sd_rx_cnt; n_sd_rx_hist = sd_rx_hist;
    n_sd_rx_crc = sd_rx_crc; n_sd_residue = sd_residue; n_sd_rx_h13 = sd_rx_h13;
    sd_par_err = 1'b0; sd_n = 4'd8; tx_pbit = 1'b0;
    n_sd_tx_crc_on = sd_tx_crc_on; n_sd_rx_pend = sd_rx_pend; n_sd_crc_on = sd_crc_on;
    n_sd_strip_prev = sd_strip_prev; n_sd_sync_out = sd_sync_out; n_sync_pin = sync_pin;
    sync_hit = 1'b0;
    n_lp_on = lp_on; n_lp_send = lp_send; n_lp_poll = lp_poll; n_lp_bit = lp_bit;
    n_lp_eop = lp_eop; n_lp_h = lp_h; n_lp_b = lp_b; n_lp_own = lp_own; n_lp_drain = lp_drain; lp_loop = 1'b0; lp_rep = 1'b0;
    sd_cut = 1'b0; sd_fill = 16'h0000; crc_mid = 1'b0; sd_slot = 4'd0; bs_hold = 1'b0;
    bs_mode = 1'b0; bs_ext = 1'b0; bs_load = 1'b0; bs_n = 4'd8; bs_w = 4'd8;
    bs_win = 9'h000; bs_par_err = 1'b0;
    sd_out = 1'b1; sd_b = 1'b1; sd_del = 1'b0; sd_done = 1'b0; sd_char = 8'h00;
    tx_crc_go = 1'b0; rx_crc_go = 1'b0; rx_crc_b = 1'b0; rx_crc_pre = 1'b0; rx_crc_post = 1'b0;
    rx_crc_chk = 1'b0;
    sd_mode = 1'b0;
    for (int i = 0; i < 16; i++) n_wr[i] = wr[i];
    n_tx_buf = tx_buf; n_tx_shift = tx_shift;
    n_tx_buf_v = tx_buf_v; n_tbe_vis = tbe_vis;
    n_pin_full = pin_full; n_pin_crc = pin_crc; n_dtr_full = dtr_full;
    n_ev_emp = ev_emp; n_ev_hold = ev_hold; n_ev_ipc = ev_ipc; n_ev_pin = ev_pin; n_ev_pcrc = ev_pcrc;
    n_ev_eom = ev_eom;
    tx_ld = 8'h00; tdly = 3'd4;
    wq_put = 1'b0; wq8 = 1'b0; land8 = 1'b0; tx_ready = 1'b0;
    tx_take = 1'b0; tx_hold_go = 1'b0; tx_ipc_go = 1'b0; tx_eom_go = 1'b0;
    tsync = 1'b0; cm_half = 7'h7F;

    // A WR8 write lands at the fifth PCLK rise after its /DS rise, any
    // other at the fourth after its /DS fall; oldest first, a later one
    // due sooner waiting for it. The queue moves up as the oldest lands.
    // A serviced write joins at the end: WR8 armed at its /DS rise, or
    // counted from it if the rise came before the service; any other
    // counted from its /DS fall, whose PCLK rise is the service.
    for (int i = 0; i < WQ; i++) begin
      n_wq_v[i] = wq_v[i]; n_wq_arm[i] = wq_arm[i];
      n_wq_cnt[i] = wq_cnt[i]; n_wq_reg[i] = wq_reg[i]; n_wq_dat[i] = wq_dat[i];
      if (pclk_rise && wq_arm[i] && wq_cnt[i] != 3'd1) n_wq_cnt[i] = wq_cnt[i] - 3'd1;
      if (wq_v[i] && wq_reg[i] == 4'd8) wq8 = 1'b1;
    end
    if (w_en) begin
      for (int i = 0; i < WQ - 1; i++) begin
        n_wq_v[i] = n_wq_v[i + 1]; n_wq_arm[i] = n_wq_arm[i + 1];
        n_wq_cnt[i] = n_wq_cnt[i + 1]; n_wq_reg[i] = n_wq_reg[i + 1]; n_wq_dat[i] = n_wq_dat[i + 1];
      end
      n_wq_v[WQ - 1] = 1'b0; n_wq_arm[WQ - 1] = 1'b0;
    end
    if (wr_en)
      for (int i = 0; i < WQ; i++)
        if (!wq_put && !n_wq_v[i]) begin
          wq_put = 1'b1;
          n_wq_v[i] = 1'b1; n_wq_reg[i] = wr_reg; n_wq_dat[i] = wr_data;
          if (wr_reg == 4'd8) begin n_wq_arm[i] = ds_up;  n_wq_cnt[i] = 3'd4; end
          else                begin n_wq_arm[i] = 1'b1;   n_wq_cnt[i] = ds_fall ? 3'd4 : 3'd3; end
        end
    for (int i = 0; i < WQ; i++)
      if (ds_rise && n_wq_v[i] && !n_wq_arm[i]) begin n_wq_arm[i] = 1'b1; n_wq_cnt[i] = 3'd5; end
    // The WR8 write's access shows /W//REQ the buffer full.
    if (wr_en && wr_reg == 4'd8) begin n_pin_full = 1'b1; n_ev_pin = 3'd0; end
    n_tx_buf_empty = tx_buf_empty; n_tx_all_sent = tx_all_sent;
    n_tx_underrun_eom = tx_underrun_eom; n_tx_ip = tx_ip; n_txd = txd_q; n_crc_end = crc_end;
    n_tbe_hold = tbe_hold;
    n_tx_state = tx_state; n_tx_bit_count = tx_bit_count;
    n_tx_sub_count = tx_sub_count; n_tx_stop_bit = tx_stop_bit;
    n_baud_counter = baud_counter; n_brg_out = brg_out; n_brg_reload = brg_reload; n_brg_zc = brg_zc;
    n_brg_sync = brg_sync; n_tx_break = tx_break;
    n_ext_ip = ext_ip; n_ext_latch_closed = ext_latch_closed;
    n_dcd_latch = dcd_latch; n_cts_latch = cts_latch;
    n_break_latch = break_latch; n_underrun_latch = underrun_latch; n_brk_seen = brk_seen;
    n_dcd_sync = dcd_sync1; n_cts_sync = cts_sync1;
    n_trxc_out_lvl = trxc_out_lvl; n_rts_hold = rts_hold;
    n_dp_on = dp_on; n_dp_search = dp_search; n_dp_brg = dp_brg; n_dp_fm = dp_fm;
    n_dp_seen = dp_seen; n_dp_miss1 = dp_miss1; n_dp_miss2 = dp_miss2; n_dp_cnt = dp_cnt;
    n_dp_adj = dp_adj; n_dp_next = dp_next; n_dp_miss_n = dp_miss_n; n_dp_clk = dp_clk;
    n_dp_rx_in = dp_rx_in; n_dp_rxo = dp_rxo; n_dp_txo = dp_txo; n_tx_line = tx_line;
    n_tx_raw = tx_raw; n_rx_prev = rx_prev;
    dclk = 1'b0; d_rx = 1'b0; d_tx = 1'b0; drr = 1'b0; drf = 1'b0; dtr = 1'b0; dtf = 1'b0;
    brg_fall = 1'b0; tx_mid = 1'b0; rx_half = 1'b0; rxa = 1'b1; d_h = 6'd0; enc = 2'd0; rx_dec = 1'b1; d_step = 1'b0; ext_mid = 1'b1; dcd_mid = 1'b1; cts_mid = 1'b1; sync_edge = 1'b0; dc_edge = 1'b0;
    for (int i = 0; i < 3; i++) begin
      n_rx_fifo_data[i] = rx_fifo_data[i]; n_rx_fifo_err[i] = rx_fifo_err[i];
    end
    n_rx_fifo_len = rx_fifo_len; n_rx_err_sticky = rx_err_sticky; n_rx_held = rx_held; rx_err_rst = 1'b0;
    for (int i = 0; i < 2; i++) begin
      n_rs_v[i] = rs_v[i]; n_rs_data[i] = rs_data[i]; n_rs_err[i] = rs_err[i];
      n_rs_res[i] = rs_res[i]; n_rs_cnt[i] = rs_cnt[i];
    end
    n_rx_res_vis = rx_res_vis; rs_ld = 1'b0; rs_n = 4'd8;
    n_rx_shift_err = rx_shift_err; n_rx_shift = rx_shift; n_rx_state = rx_state;
    n_rx_bit_count = rx_bit_count; n_rx_sub_count = rx_sub_count;
    n_rx_break = brk_now;
    n_rx_int_next_char = rx_int_next_char; n_rx_int_forced = rx_int_forced;
    n_rx_lock = rx_lock; rx_pop = 1'b0;
    rx_edge = 1'b0; rx_par = 1'b0; rx_bits = 4'd8; rx_mid = 7'd1; rx_err = 4'h0;
    rx_fill = 8'h00; rx_data = 8'h00; rx_push = 1'b0;
    tx_two_stop = 1'b0; tx_half_stop = 1'b0;
    brg_edge = 1'b0; brg_lvl = 1'b0; tx_edge = 1'b0; tx_en = 1'b0; tx_par = 1'b0;
    x1 = 1'b1; cm_end = 7'h7F;
    tx_bits = 4'd8; tx_mask = 8'hFF; tx_sh_bits = 4'd8; tx_sh_mask = 8'hFF; auto_en = 1'b0; dcd_off = 1'b0;
    cmd = w_dat[5:3];

    if (reset_ch) begin
      n_wr[1]  = wr[1] & 8'h24;
      n_wr[3]  = wr[3] & 8'hFE;
      n_wr[4]  = wr[4] | 8'h04;
      n_wr[5]  = wr[5] & 8'h61;
      n_wr[15] = 8'hF8;
      if (reset_hw) begin
        n_wr[10] = 8'h00;
        n_wr[11] = 8'h08;
        n_wr[14] = (wr[14] & 8'hC0) | 8'h20;
      end else begin
        n_wr[10] = wr[10] & 8'h60;
        n_wr[14] = (wr[14] & 8'hC3) | 8'h20;
      end
      n_rts_hold = 1'b0;
      n_tx_buf = 8'h00; n_tx_buf_empty = 1'b1; n_tx_all_sent = 1'b1; n_tx_ip = 1'b0; n_crc_end = 1'b0;
      n_tbe_hold = 2'd0;
      n_tx_buf_v = 1'b0; n_tbe_vis = 1'b0;
      n_pin_full = 1'b0; n_pin_crc = 1'b0; n_dtr_full = 1'b0;
      n_ev_emp = 3'd0; n_ev_hold = 3'd0; n_ev_ipc = 3'd0; n_ev_pin = 3'd0; n_ev_pcrc = 3'd0;
      n_ev_eom = 3'd0;
      for (int i = 0; i < WQ; i++) begin n_wq_v[i] = 1'b0; n_wq_arm[i] = 1'b0; end
      n_tx_underrun_eom = 1'b1;
      n_ext_ip = 1'b0; n_ext_latch_closed = 1'b0;
      // A channel reset leaves the BRG running, and WR11 with it the
      // /TRxC output; a hardware reset stops the BRG and leaves the time
      // constant to load on its first count.
      if (reset_hw) begin
        n_baud_counter = '0; n_brg_out = 1'b1; n_brg_reload = 1'b1; n_brg_sync = 1'b0; n_brg_zc = 1'b1;
        n_trxc_out_lvl = 1'b0;
      end
      n_tx_break = 1'b0;
      n_txd = 1'b1; n_tx_state = TX_IDLE; n_tx_shift = 8'h00; n_tx_bit_count = 4'd0;
      n_tx_sub_count = 7'd0; n_tx_stop_bit = 2'd0;
      // The modem latches and synchronisers restart at the live pin level.
      n_dcd_latch = dcd_live; n_cts_latch = cts_live;
      n_break_latch = 1'b0; n_underrun_latch = 1'b1; n_hunt_latch = 1'b1; n_brk_seen = 1'b0;
      n_dcd_sync = dcd_live; n_cts_sync = cts_live;
      for (int i = 0; i < 3; i++) begin n_rx_fifo_data[i] = 8'h00; n_rx_fifo_err[i] = 4'h0; end
      n_rx_fifo_len = 2'd0; n_rx_err_sticky = 2'b00; n_rx_held = 2'b00; n_rx_shift_err = 3'b000;
      for (int i = 0; i < 2; i++) begin
        n_rs_v[i] = 1'b0; n_rs_data[i] = 8'h00; n_rs_err[i] = 4'h0; n_rs_res[i] = 3'b011; n_rs_cnt[i] = 4'd0;
      end
      n_rx_res_vis = 3'b011;
      n_rx_int_next_char = 1'b1; n_rx_int_forced = 1'b0; n_rx_lock = 1'b0;
      n_rx_state = RX_IDLE; n_rx_shift = 8'h00; n_rx_bit_count = 4'd0;
      n_rx_sub_count = 7'd0;
      n_sd_tx_sr = '0; n_sd_tx_n = '0; n_sd_tx_kind = '0; n_sd_tx_ones = '0;
      n_sd_tx_crc = '0; n_sd_tx_pipe = 8'h3F; n_sd_hunt = 1'b1; n_sd_in_frame = 1'b0;
      n_sd_rx_chars = 1'b0; n_sd_rx_raw = '0; n_sd_rx_ones = '0; n_sd_rx_nb = '0;
      n_sd_rx_cnt = '0; n_sd_rx_hist = '0; n_sd_rx_h13 = 1'b0; n_sd_rx_crc = '0; n_sd_residue = 3'b011;
      n_sd_tx_crc_on = 1'b0; n_sd_rx_pend = '0; n_sd_crc_on = 1'b0;
      n_sd_strip_prev = 1'b0; n_sd_sync_out = 1'b0;
      n_lp_on = 1'b0; n_lp_send = 1'b0; n_lp_poll = 1'b0; n_lp_bit = 1'b1;
      n_lp_eop = 1'b0; n_lp_h = 1'b1; n_lp_b = 1'b1; n_lp_own = LP_TX; n_lp_drain = 3'd0;
      n_dp_on = 1'b0; n_dp_search = 1'b1; n_dp_brg = 1'b0; n_dp_fm = 1'b0; n_dp_seen = 1'b0;
      n_dp_miss1 = 1'b0; n_dp_miss2 = 1'b0; n_dp_cnt = 5'd16; n_dp_adj = 2'd0; n_dp_next = 2'd0;
      n_dp_miss_n = 2'd0; n_dp_clk = 1'b0; n_dp_rx_in = 1'b1; n_dp_rxo = 1'b1; n_dp_txo = 1'b1;
      n_tx_line = 1'b1; n_tx_raw = 1'b1; n_rx_prev = 1'b1;
      n_sync_pin = sync_in;
    end

    if (w_en) begin
      if (WR_HELD[w_reg]) n_wr[w_reg] = w_dat;
      // DPLL commands. Reset Missing Clock disables it as Disable does.
      if (w_reg == 4'd14) begin
        case (w_dat[7:5])
          3'd1, 3'd2, 3'd3: begin
            n_dp_on = w_dat[7:5] == 3'd1; n_dp_search = 1'b1; n_dp_cnt = 5'd16;
            n_dp_adj = 2'd0; n_dp_seen = 1'b0; n_dp_next = 2'd0;
            n_dp_miss_n = 2'd0; n_dp_miss1 = 1'b0; n_dp_miss2 = 1'b0;
          end
          3'd4, 3'd5: n_dp_brg = !w_dat[5];
          3'd6, 3'd7: n_dp_fm  = !w_dat[5];
          default: ;
        endcase
      end
      case (w_reg)
        4'd0: begin
          // A disabled transmitter keeps the latch set. The latched copy
          // clears too: this edge raises no interrupt.
          if (w_dat[7:6] == 2'b11 && n_wr[5][3]) begin
            n_tx_underrun_eom = 1'b0; n_underrun_latch = 1'b0;
          end
          if (w_dat[7:6] == 2'b01) n_sd_rx_crc = {16{n_wr[10][7]}};
          if (w_dat[7:6] == 2'b10) n_sd_tx_crc = {16{n_wr[10][7]}};
          case (cmd)
            // Reset Ext/Status: the latch takes the live levels and opens,
            // or stays closed over them if a source moved meanwhile.
            3'd2: begin
              n_ext_latch_closed = ext_latch_closed & ext_diff; n_ext_ip = n_ext_latch_closed;
              n_dcd_latch = n_dcd_sync; n_cts_latch = n_cts_sync; n_brk_seen = 1'b0;
              n_break_latch = brk_now; n_underrun_latch = n_tx_underrun_eom; n_hunt_latch = `SCC_HUNT;
            end
            // Send Abort: the buffer cleared, EOM set in any mode; in SDLC
            // eight 1s at once.
            3'd3: begin
              if (sdlc) begin
                n_sd_tx_sr = 16'h00FF; n_sd_tx_n = 5'd8; n_sd_tx_kind = 2'd0; n_sd_tx_ones = 3'd0;
              end
              // The buffer empties at once.
              n_tx_buf_empty = 1'b1; n_tbe_hold = 2'd0; n_tbe_vis = 1'b0;
              n_tx_buf_v = 1'b0; n_pin_full = 1'b0; n_dtr_full = 1'b0;
              n_ev_emp = 3'd0; n_ev_hold = 3'd0; n_ev_pin = 3'd0; n_ev_eom = 3'd0;
              if (!n_tx_underrun_eom) begin
                n_tx_underrun_eom = 1'b1;
                if (n_wr[15][6]) `SCC_EXT_RAISE
              end
            end
            3'd4: n_rx_int_next_char = 1'b1;
            3'd5: n_tx_ip = 1'b0;
            3'd6: begin
              n_rx_err_sticky = 2'b00; n_rx_held = 2'b00; rx_err_rst = 1'b1;
              n_rx_lock       = 1'b0;
              // In First Char or Special and Special Only an unread special
              // character is lost too; any other exit character loses its
              // error bits.
              rx_pop          = rx_lock | (rx_avail && wr[1][3] && rx_special);
              if (rx_avail && !rx_pop) n_rx_fifo_err[0] = 4'h0;
            end
            default: ;
          endcase
        end
        4'd3: if (w_dat[4] && sync_mode) begin   // Enter Hunt
          if (!n_sd_hunt) begin
            n_sd_hunt = 1'b1;
            if (n_wr[15][4] && !ext_sync) `SCC_EXT_RAISE
          end
          n_sd_in_frame = 1'b0;
        end
        // First Char or Special mode re-arms the one-shot.
        4'd1: if (w_dat[4:3] == 2'b01) begin
          n_rx_int_next_char = 1'b1;
          n_rx_int_forced    = 1'b0;
        end
        // Dropping RTS under Auto Enables holds the pin until the
        // transmitter has drained.
        4'd5: begin
          if (wr[5][1] && !w_dat[1] && wr[3][5] && !sync_mode &&
              !(tx_all_sent && !tx_buf_v))
            n_rts_hold = 1'b1;
          if (w_dat[1]) n_rts_hold = 1'b0;
          // Disabling the transmitter sets Tx Underrun/EOM.
          if (!w_dat[3] && !n_tx_underrun_eom) begin
            n_tx_underrun_eom = 1'b1;
            if (n_wr[15][6]) `SCC_EXT_RAISE
          end
        end
        // The character reaches the buffer: RR0 D2, the Tx IP and
        // /DTR//REQ follow at this rise.
        4'd8: begin
          n_tx_buf = w_dat; n_tx_buf_v = 1'b1; land8 = 1'b1;
        end
        default: ;
      endcase
    end

    // RR8 pops the FIFO head; the next character's parity/overrun latch.
    // In First Char or Special and Special Only modes a special
    // character stays at the exit until Error Reset, which pops it.
    if (rd_en && rd_reg == 4'd8) begin
      n_rx_int_forced = 1'b0;
      if (rx_avail && !rx_lock) begin
        if (wr[1][3] && rx_special) n_rx_lock = 1'b1;
        else                        rx_pop    = 1'b1;
      end
    end
    if (rx_pop) begin
      n_rx_fifo_data[0] = rx_fifo_data[1]; n_rx_fifo_data[1] = rx_fifo_data[2];
      n_rx_fifo_err[0]  = rx_fifo_err[1];  n_rx_fifo_err[1]  = rx_fifo_err[2];
      n_rx_fifo_len     = rx_fifo_len - 2'd1;
      if (n_rx_fifo_len != 2'd0) n_rx_err_sticky = n_rx_err_sticky | n_rx_fifo_err[0][1:0];
      if (!rx_err_rst) n_rx_held = rx_fifo_err[0][3:2];
    end

    // /SYNC: in External Sync and async both edges are ext/status
    // transitions, none with the crystal oscillator. /DCD, /CTS and /SYNC
    // transitions close the latch as they happen, on any master clock.
    sync_edge = (is_ext_sync(n_wr[4][5:2]) || n_wr[4][3:2] != 2'b00) && !n_wr[11][7] &&
                n_sync_pin != sync_in && n_wr[15][4];
    dc_edge   = ((dcd_now != n_dcd_sync) && n_wr[15][3]) ||
                ((cts_now != n_cts_sync) && n_wr[15][5]);
    n_sync_pin = sync_in;
    n_dcd_sync = dcd_now; n_cts_sync = cts_now;
    if (sync_edge || dc_edge) `SCC_EXT_RAISE

    if (pclk_rise) begin
      n_crc_end = 1'b0; n_pin_crc = 1'b0;
      // Buffer status changes due at this rise; a WR8 write landing fills
      // the buffer over an empty state still on its way.
      if (n_ev_emp == 3'd1) begin
        n_tx_buf_empty = 1'b1; n_tbe_vis = 1'b0; n_dtr_full = 1'b0;
        if (n_wr[1][1]) n_tx_ip = 1'b1;
      end
      if (n_ev_hold == 3'd1) begin n_tbe_vis = 1'b1; n_tx_ip = 1'b0; end
      // Tx Underrun/EOM from a CRC, abort or no-CRC load, after the
      // buffer-state delay.
      if (n_ev_eom == 3'd1 && !n_tx_underrun_eom) begin
        n_tx_underrun_eom = 1'b1;
        if (n_wr[15][6]) `SCC_EXT_RAISE
      end
      if (n_ev_ipc == 3'd1) begin
        n_tbe_vis = 1'b0; n_crc_end = 1'b1;
        if (n_wr[1][1]) n_tx_ip = 1'b1;
      end
      // A WR8 write on its way keeps /W//REQ seeing the buffer full.
      if (n_ev_pin == 3'd1 && !wq8) n_pin_full = 1'b0;
      if (n_ev_pcrc == 3'd1) n_pin_crc = 1'b1;
      if (n_ev_emp != 3'd0)  n_ev_emp = n_ev_emp - 3'd1;
      if (n_ev_hold != 3'd0) n_ev_hold = n_ev_hold - 3'd1;
      if (n_ev_eom != 3'd0)  n_ev_eom = n_ev_eom - 3'd1;
      if (n_ev_ipc != 3'd0)  n_ev_ipc = n_ev_ipc - 3'd1;
      if (n_ev_pin != 3'd0)  n_ev_pin = n_ev_pin - 3'd1;
      if (n_ev_pcrc != 3'd0) n_ev_pcrc = n_ev_pcrc - 3'd1;
      if (land8) begin
        n_tx_buf_empty = 1'b0; n_tx_ip = 1'b0; n_dtr_full = 1'b1; n_ev_emp = 3'd0;
        if (n_wr[4][3:2] != 2'b00) n_tx_all_sent = 1'b0;
      end
      tx_ready = n_tx_buf_v;
      tx_ld    = n_tx_buf;
      ext_mid = n_ext_latch_closed; dcd_mid = n_dcd_latch; cts_mid = n_cts_latch;

      // BRG: a down counter; at zero the output toggles and the next
      // clock loads the time constant, so each half is TC+2 clocks.
      // Re-enabling resumes the held count. The enable is synchronised
      // to the BRG clock: the first clock after it does not count.
      if (!n_wr[14][0]) begin
        n_brg_sync = 1'b0;
      end else if (n_wr[14][1] || rtxc_up) begin
        n_brg_sync = 1'b1;
        if (brg_sync) begin
          if (brg_reload) begin
            n_baud_counter = {n_wr[13], n_wr[12]}; n_brg_reload = 1'b0; n_brg_zc = 1'b0;
          end else if (baud_counter == 16'd0) begin
            n_brg_out = ~brg_out; n_brg_reload = 1'b1;
            brg_edge = ~brg_out; brg_fall = brg_out;
            // After a load of 0, Zero Count sets here.
            if (!brg_zc) begin
              n_brg_zc = 1'b1;
              if (n_wr[15][1]) `SCC_EXT_RAISE
            end
          end else begin
            n_baud_counter = baud_counter - 16'd1;
            // Zero Count sets as the count reaches 0.
            if (baud_counter == 16'd1) begin
              n_brg_zc = 1'b1;
              if (n_wr[15][1]) `SCC_EXT_RAISE
            end
          end
        end
      end
      brg_lvl = n_brg_out;

      // DPLL: a 5-bit counter on its source clock's rises (the BRG's falls,
      // through an inverter). An RxD edge is
      // placed by half counts (the clock is High in a count's first half)
      // against the count before this PCLK's rise.
      dclk = n_dp_brg ? ~brg_lvl : rxc_in;
      d_h  = {n_dp_cnt, ~dclk};
      if (n_dp_on && rxd != n_dp_rx_in) begin
        if (n_dp_search) begin
          n_dp_search = 1'b0; n_dp_cnt = 5'd16; n_dp_seen = 1'b1; n_dp_next = 2'd0; n_dp_clk = dclk;
        end else if (!n_dp_seen && (!n_dp_fm || (d_h >= 6'd25 && d_h <= 6'd38))) begin
          n_dp_seen = 1'b1;
          n_dp_next = (d_h == 6'd31 || d_h == 6'd32) ? 2'd0 : d_h > 6'd32 ? 2'd1 : 2'd2;
        end
      end
      n_dp_rx_in = rxd;
      // Outputs if the count does not move this PCLK.
      d_rx = n_dp_fm ? (n_dp_cnt[3:0] >= 4'd4 && n_dp_cnt[3:0] < 4'd12) : n_dp_cnt[4];
      d_tx = n_dp_fm ? n_dp_cnt[3] : n_dp_cnt[4];
      d_step = n_dp_on && !n_dp_search && dclk && !n_dp_clk;
      if (d_step) begin
        n_dp_cnt = s_cnt;
        if (s_adj) n_dp_adj = 2'd0;
        if (n_dp_fm && n_dp_cnt == 5'd20) begin
          // End of the FM window, mid 12 to mid 19.
          if (n_dp_seen) n_dp_miss_n = 2'd0;
          else begin n_dp_miss_n = n_dp_miss_n + 2'd1; n_dp_miss1 = 1'b1; end
          n_dp_adj = n_dp_next; n_dp_seen = 1'b0; n_dp_next = 2'd0;
        end else if (n_dp_fm && n_dp_cnt == 5'd2 && n_dp_miss_n == 2'd2) begin
          n_dp_miss2 = 1'b1; n_dp_search = 1'b1; n_dp_cnt = 5'd16; n_dp_miss_n = 2'd0;
        end else if (!n_dp_fm && n_dp_cnt == 5'd0) begin
          n_dp_adj = n_dp_next; n_dp_seen = 1'b0; n_dp_next = 2'd0;
        end
      end
      n_dp_clk = dclk;
      // A moving count takes the outputs worked out from the registers.
      if (d_step) begin d_rx = dp_srx[n_dp_fm]; d_tx = dp_stx[n_dp_fm]; end
      drr = d_rx & ~dp_rxo; drf = ~d_rx & dp_rxo; dtr = d_tx & ~dp_txo; dtf = ~d_tx & dp_txo;
      n_dp_rxo = d_rx; n_dp_txo = d_tx;

      // Transmit clock: a cell starts on tx_edge; tx_mid times the FM
      // centre. A clock pin's fall starts the cell, its rise is the FM
      // centre. From the DPLL a cell starts at count 16 (and 0 in FM).
      case (n_wr[11][4:3])
        2'd0:    begin tx_edge = prev_rtxc & ~rxc_in;  tx_mid = rtxc_up; end
        2'd1:    begin tx_edge = prev_trxc & ~trxc_in; tx_mid = trxc_up; end
        2'd2:    begin tx_edge = brg_edge;  tx_mid = brg_fall;             end
        default: begin tx_edge = n_dp_fm ? dtf : dtr; tx_mid = n_dp_fm ? dtr : dtf; end
      endcase

      // TRxC as an output echoes, through an inverting buffer, the BRG
      // square wave (Low for the first TC+2 counts) and the DPLL's outputs;
      // also a pin transmit clock or the crystal oscillator (/RTxC), High
      // with the oscillator off.
      if (n_wr[11][2]) begin
        case (n_wr[11][1:0])
          2'd3: n_trxc_out_lvl = ~n_dp_rxo;
          2'd2: n_trxc_out_lvl = ~n_brg_out;
          2'd1: case (n_wr[11][4:3])
                  2'd0:    n_trxc_out_lvl = rxc_in;
                  2'd1:    ;
                  2'd2:    n_trxc_out_lvl = ~n_brg_out;
                  default: n_trxc_out_lvl = ~n_dp_txo;
                endcase
          default: n_trxc_out_lvl = !n_wr[11][7] || rxc_in;
        endcase
      end

      // Auto Enables: /CTS gates the start of each character, /DCD the
      // receiver. Local Loopback ignores both, Auto Echo ignores /CTS.
      auto_en = n_wr[3][5];
      tx_en   = n_wr[5][3] && !(n_wr[3][5] && !cts_now && n_wr[14][4:3] == 2'b00);
      dcd_off = auto_en && !dcd_now && !n_wr[14][4];
      x1  = n_wr[4][7:6] == 2'd0;
      // cm_half is unused in x1: tx_half_stop needs !x1.
      case (n_wr[4][7:6])
        2'd0:    begin cm_end = 7'h7F; cm_half = 7'h7F; rx_mid = 7'd1;  end
        2'd1:    begin cm_end = 7'h70; cm_half = 7'h78; rx_mid = 7'd8;  end
        2'd2:    begin cm_end = 7'h60; cm_half = 7'h70; rx_mid = 7'd16; end
        default: begin cm_end = 7'h40; cm_half = 7'h60; rx_mid = 7'd32; end
      endcase
      // Five or less takes its count from the character: the buffer's
      // as it loads, or the shift register's in async.
      case (n_wr[5][6:5])
        2'd0:    begin tx_bits = {1'b0, five_len(tx_ld[7:4])}; tx_sh_bits = {1'b0, five_len(tx_shift[7:4])}; end
        2'd1:    begin tx_bits = 4'd7; tx_sh_bits = 4'd7; end
        2'd2:    begin tx_bits = 4'd6; tx_sh_bits = 4'd6; end
        default: begin tx_bits = 4'd8; tx_sh_bits = 4'd8; end
      endcase
      tx_mask    = 8'hFF >> (4'd8 - tx_bits);
      tx_sh_mask = 8'hFF >> (4'd8 - tx_sh_bits);
      tx_pbit = ^(tx_ld & tx_mask) ^ ~n_wr[4][1];

      // 1.5 stop bits end on a half bit; x1 has no half bit and sends 1.
      tx_two_stop  = n_wr[4][3:2] == 2'b11 || (n_wr[4][3:2] == 2'b10 && !x1);
      tx_half_stop = n_wr[4][3:2] == 2'b10 && !x1 && n_tx_stop_bit == 2'd1;

      sd_mode = is_sdlc(n_wr[4][5:2]);
      bs_mode = is_bsync(n_wr[4][5:2]);
      bs_ext  = is_ext_sync(n_wr[4][5:2]);
      tsync   = n_wr[4][3:2] == 2'b00;
      // Leaving sync ends a CRC or abort hold.
      if (!tsync) begin n_tbe_hold = 2'd0; n_tbe_vis = 1'b0; n_ev_hold = 3'd0; n_ev_eom = 3'd0; end

      // Loop Mode: TxD repeats RxD while the transmitter parks a flag at
      // the end of the zero inserter. Taking the loop sends the parked
      // flag at once, its 0 in place of the EOP's last 1 (the flags
      // overlap); a flag leaving without Go Active On Poll, or a disabled
      // transmitter, hands TxD back once the inserter clears.
      // Leaving SDLC drops the loop. In monosync and bisync Loop Mode holds
      // TxD marking until a sync match (lp_poll, with Go Active On Poll)
      // and the receiver's next character boundary put the transmitter on
      // (lp_on), for as long as Loop Mode and Tx Enable stay set.
      if (!sd_mode) begin
        n_lp_send = 1'b0; n_lp_eop = 1'b0; n_lp_drain = 3'd0;
        if (!(bs_mode && !bs_ext && n_wr[10][1] && n_wr[5][3])) begin
          n_lp_on = 1'b0; n_lp_poll = 1'b0;
        end
      end
      lp_loop = sd_mode && (n_wr[10][1] || n_lp_on);
      bs_hold = n_wr[10][1] && !n_lp_on;
      // The CRC's bit times while Tx Enable is clear, or once a write has
      // filled the buffer, carry the flag or the sync pattern, repeated
      // over 16 bits. Written data loads at the next CRC byte boundary.
      crc_mid = n_sd_tx_kind == 2'd2 && n_sd_tx_n == 5'd8 && n_tx_buf_v && tx_en;
      if (sd_mode)                        sd_fill = {n_wr[7], n_wr[7]};
      else if (n_wr[4][5:4] == 2'b01) sd_fill = {n_wr[7], n_wr[6]};
      else if (n_wr[10][0])           sd_fill = {n_wr[6][3:0], n_wr[6][5:0], n_wr[6][5:0]};
      else                            sd_fill = {n_wr[6], n_wr[6]};

      // SDLC transmit: at a character boundary load buffered data, else
      // on underrun with the latch reset the CRC (or an abort, WR10 D2),
      // else the idle flag or marks. A 0 follows every five 1s of data
      // or CRC, then five bits of delay to TxD.
      if (tx_edge && sd_mode && (lp_loop && !n_lp_send || n_lp_drain == 3'd1)) begin
        n_txd = n_lp_bit;
        if (n_lp_send) begin n_lp_send = 1'b0; n_lp_drain = 3'd0; end
        n_sd_tx_sr = {13'd0, n_wr[7][7:5]}; n_sd_tx_n = 5'd3; n_sd_tx_kind = 2'd0; n_sd_tx_ones = 3'd0;
        n_sd_tx_pipe = {3'd0, n_wr[7][0], n_wr[7][1], n_wr[7][2], n_wr[7][3], n_wr[7][4]};
      end else if (tx_edge && sd_mode) begin
        if (n_lp_drain != 3'd0) n_lp_drain = n_lp_drain - 3'd1;
        else if (n_sd_tx_n == 5'd0 || crc_mid) begin
          `SCC_TBE_STEP
          if (lp_loop && (!tx_en || n_sd_tx_kind == 2'd0 && !n_wr[10][4])) n_lp_drain = 3'd5;
          else if (!tx_en) ;
          else if (tx_ready) begin
            n_sd_tx_sr = {8'h00, tx_ld}; n_sd_tx_n = {1'b0, tx_bits}; n_sd_tx_kind = 2'd1;
            // Parity follows the data through the zero inserter and the CRC.
            if (n_wr[4][0]) begin
              n_sd_tx_sr[tx_bits] = tx_pbit; n_sd_tx_n = n_sd_tx_n + 5'd1;
            end
            tx_take = 1'b1; n_tbe_hold = 2'd0;
          end else if (!n_tx_underrun_eom) begin
            // No CRC without Tx CRC Enable at the underrun (WR5 D0).
            // Loop mode ignores WR10 D3:D2. TBE reads 0, and Tx IP clears,
            // from the CRC, or the abort, until the flag after it loads.
            if (n_wr[10][2] && !lp_loop || !n_wr[5][0]) begin
              n_sd_tx_sr = {8'h00, (n_wr[10][3:2] != 2'd0 && !lp_loop) ? 8'hFF : n_wr[7]};
              n_sd_tx_n = 5'd8; n_sd_tx_kind = 2'd0;
              if (n_wr[10][2] && !lp_loop) begin n_tbe_hold = 2'd2; tx_hold_go = 1'b1; end
            end else begin
              n_sd_tx_sr = ~n_sd_tx_crc; n_sd_tx_n = 5'd16; n_sd_tx_kind = 2'd2; n_tbe_hold = 2'd1;
              tx_hold_go = 1'b1;
            end
            tx_eom_go = 1'b1;
          end else begin
            n_sd_tx_sr = {8'h00, n_wr[10][3] && !lp_loop ? 8'hFF : n_wr[7]}; n_sd_tx_n = 5'd8; n_sd_tx_kind = 2'd0;
          end
        end
        if (n_sd_tx_n != 5'd0) begin
          if (n_sd_tx_ones == 3'd5) begin
            sd_out = 1'b0; n_sd_tx_ones = 3'd0;
          end else begin
            sd_cut = n_sd_tx_kind == 2'd2 && (!n_wr[5][3] || n_tx_buf_v);
            sd_slot = 4'(5'd16 - n_sd_tx_n);
            sd_out = sd_cut ? sd_fill[sd_slot] : n_sd_tx_sr[0];
            n_sd_tx_sr = {1'b0, n_sd_tx_sr[15:1]};
            n_sd_tx_n = n_sd_tx_n - 5'd1;
            if (n_sd_tx_kind == 2'd0 || sd_cut || !sd_out) n_sd_tx_ones = 3'd0;
            else                                 n_sd_tx_ones = n_sd_tx_ones + 3'd1;
            tx_crc_go = n_sd_tx_kind == 2'd1 && n_wr[5][0];
          end
        end
        n_sd_tx_pipe = {n_sd_tx_pipe[6:0], sd_out};
        n_txd = n_sd_tx_pipe[5];
      end

      // Byte sync transmit: buffered data (and parity), else on underrun
      // with the latch reset the CRC, else the sync pattern. Chained to
      // the SDLC branches: the modes exclude each other, and the chain
      // keeps SDLC's next state out of this branch's logic.
      else if (tx_edge && bs_mode) begin
        if (bs_hold && !bs_ext) n_sd_tx_n = 5'd0;
        else if (n_sd_tx_n == 5'd0 || crc_mid) begin
          `SCC_TBE_STEP
          if (!tx_en) ;
          else if (tx_ready) begin
            n_sd_tx_sr = {8'h00, tx_ld & tx_mask}; n_sd_tx_n = {1'b0, tx_bits}; n_sd_tx_kind = 2'd1;
            if (n_wr[4][0]) begin
              n_sd_tx_sr[tx_bits] = tx_pbit; n_sd_tx_n = n_sd_tx_n + 5'd1;
            end
            n_sd_tx_crc_on = n_wr[5][0];
            tx_take = 1'b1; n_tbe_hold = 2'd0;
          end else if (!n_tx_underrun_eom && n_wr[5][0]) begin
            n_sd_tx_sr = n_sd_tx_crc; n_sd_tx_n = 5'd16; n_sd_tx_kind = 2'd2; n_tbe_hold = 2'd1;
            tx_hold_go = 1'b1;
            tx_eom_go = 1'b1;
          end else begin
            // Sync idle; bisync keeps its 16-bit sync with WR10 D0.
            if (!n_tx_underrun_eom) tx_eom_go = 1'b1;
            if (n_wr[4][5:4] == 2'b01) begin
              n_sd_tx_sr = {n_wr[7], n_wr[6]}; n_sd_tx_n = 5'd16;
            end else if (n_wr[10][0]) begin
              n_sd_tx_sr = {10'd0, n_wr[6][5:0]}; n_sd_tx_n = 5'd6;
            end else begin
              n_sd_tx_sr = {8'h00, n_wr[6]}; n_sd_tx_n = 5'd8;
            end
            n_sd_tx_kind = 2'd0;
          end
        end
        if (n_sd_tx_n != 5'd0) begin
          sd_slot = 4'(5'd16 - n_sd_tx_n);
          sd_out = n_sd_tx_kind == 2'd2 && (!n_wr[5][3] || n_tx_buf_v) ? sd_fill[sd_slot] : n_sd_tx_sr[0];
          n_sd_tx_sr = {1'b0, n_sd_tx_sr[15:1]};
          n_sd_tx_n = n_sd_tx_n - 5'd1;
          tx_crc_go = n_sd_tx_kind == 2'd1 && n_sd_tx_crc_on;
        end
        n_txd = sd_out;
      end
      if (tx_crc_go) n_sd_tx_crc = crc_step(n_sd_tx_crc, sd_out, n_wr[5][2]);

      // Async: an idle transmitter loads the buffer at a transmit clock and
      // starts the start bit there; the next character follows the stop bit
      // on the same edge. Running dry leaves Tx Underrun/EOM alone.
      if (tx_edge && !tsync) begin
        case (n_tx_state)
          TX_IDLE: begin
            if (tx_ready && tx_en) begin
              n_tx_shift = tx_ld; tx_take = 1'b1; n_tx_all_sent = 1'b0;
              n_tx_bit_count = 4'd0; n_tx_sub_count = 7'd0; n_tx_state = TX_START;
            end else if (!n_tx_buf_v) n_tx_all_sent = 1'b1;
          end
          TX_START: begin
            n_tx_sub_count = n_tx_sub_count + 7'd1;
            if (|(n_tx_sub_count & cm_end)) begin
              n_tx_state = TX_DATA; n_tx_sub_count = 7'd0; n_tx_bit_count = 4'd0;
            end
          end
          TX_DATA: begin
            n_tx_sub_count = n_tx_sub_count + 7'd1;
            if (|(n_tx_sub_count & cm_end)) begin
              n_tx_sub_count = 7'd0;
              n_tx_bit_count = n_tx_bit_count + 4'd1;
              if (n_tx_bit_count == tx_sh_bits) begin
                n_tx_state = n_wr[4][0] ? TX_PARITY : TX_STOP;
                if (!n_wr[4][0]) n_tx_stop_bit = 2'd0;
              end
            end
          end
          TX_PARITY: begin
            n_tx_sub_count = n_tx_sub_count + 7'd1;
            if (|(n_tx_sub_count & cm_end)) begin
              n_tx_sub_count = 7'd0; n_tx_state = TX_STOP; n_tx_stop_bit = 2'd0;
            end
          end
          TX_STOP: begin
            n_tx_sub_count = n_tx_sub_count + 7'd1;
            if (|(n_tx_sub_count & (tx_half_stop ? cm_half : cm_end))) begin
              n_tx_sub_count = 7'd0;
              n_tx_stop_bit = n_tx_stop_bit + 2'd1;
              if (n_tx_stop_bit >= (tx_two_stop ? 2'd2 : 2'd1)) begin
                n_tx_state = TX_IDLE;
                if (tx_ready && tx_en) begin
                  n_tx_shift = tx_ld; tx_take = 1'b1; n_tx_all_sent = 1'b0;
                  n_tx_bit_count = 4'd0; n_tx_sub_count = 7'd0; n_tx_state = TX_START;
                end else if (!n_tx_buf_v) n_tx_all_sent = 1'b1;
              end
            end
          end
          default: ;
        endcase

        tx_par  = ^(tx_shift & tx_sh_mask) ^ ~n_wr[4][1];
        case (n_tx_state)
          TX_START:  n_txd = 1'b0;
          TX_DATA:   n_txd = n_tx_shift[n_tx_bit_count[2:0]];
          TX_PARITY: n_txd = tx_par;
          default:   n_txd = 1'b1;
        endcase
      end

      // Send Break starts and ends on the transmit clock edge that begins
      // a bit cell; the transmitter shifts on beneath it.
      if (tx_edge && (tsync || x1 || n_tx_state == TX_IDLE || n_tx_sub_count == 7'd0))
        n_tx_break = n_wr[5][4];

      // The buffer moved to the shift register shows empty 4 PCLKs on in
      // async, 5 in sync, one more on the BRG or DPLL; /W//REQ one PCLK
      // later.
      tdly = (tsync ? 3'd5 : 3'd4) + {2'b00, n_wr[11][4]};
      if (tx_take) begin n_tx_buf_v = 1'b0; n_ev_emp = tdly; n_ev_pin = tdly + 3'd1; end
      if (tx_hold_go) n_ev_hold = tdly;
      if (tx_eom_go)  n_ev_eom = tdly;
      if (tx_ipc_go) begin n_ev_ipc = tdly; n_ev_pcrc = tdly + 3'd1; end

      if (n_rts_hold && n_tx_all_sent && !n_tx_buf_v) n_rts_hold = 1'b0;

      // Receive clock: RTxC, TRxC (their rises), or the BRG's fall.
      // From the DPLL the receiver samples on its output's fall.
      case (n_wr[11][6:5])
        2'd0:    begin rx_edge = rtxc_up; rx_half = prev_rtxc & ~rxc_in;  end
        2'd1:    begin rx_edge = trxc_up; rx_half = prev_trxc & ~trxc_in; end
        2'd2:    begin rx_edge = brg_fall;  rx_half = brg_edge;             end
        default: begin rx_edge = drf;       rx_half = drr;                  end
      endcase

      // Line coding in any x1 mode: NRZ, NRZI, FM1, FM0 (WR10 D6:D5). FM
      // takes its first-half sample on rx_half and decodes on rx_edge.
      enc  = n_wr[10][6:5];
      // The bit a receive edge would decode: the first-half sample never
      // lands on the same PCLK as a receive edge.
      case (enc)
        2'd0:    rx_dec = rx_in;
        2'd1:    rx_dec = rx_in == rx_prev;
        default: rx_dec = (rx_in != rx_prev) == (enc == 2'd2);
      endcase
      // The repeated line bypasses the encoder.
      lp_rep = sd_mode && (n_wr[10][1] || n_lp_on) && !n_lp_send;
      if (tsync || x1) begin
        if (tx_edge && lp_rep) begin
          // The encoder stays silent until the transmitter's own first cell.
          n_tx_line = n_txd; n_tx_raw = enc != 2'd2;
        end
        else if (tx_edge) begin
          case (enc)
            2'd0:    n_tx_line = n_txd;
            2'd1:    n_tx_line = n_tx_line == n_txd;
            default: begin n_tx_line = ~n_tx_line; n_tx_raw = n_txd; end
          endcase
        end else if (tx_mid && enc[1] && lp_own == LP_DLY) begin
          // FM on the loop: the repeated cell's second half.
          n_tx_line = n_lp_b;
        end else if (tx_mid && !lp_rep && enc[1] && n_tx_raw == (enc == 2'd2)) begin
          n_tx_line = ~n_tx_line;
        end
      end
      // The FM loop delay carries a cell as its quarter and three-quarter
      // samples of the RxD pin.
      if (rx_half && sd_mode && enc[1]) n_lp_h = rxd;
      if (sd_mode || bs_mode || x1) begin
        if (rx_half && enc[1]) n_rx_prev = rx_in;
        if (rx_edge && enc == 2'd1) n_rx_prev = rx_in;
      end
      rxa = (enc != 2'd0 && x1) ? rx_dec : rx_in;
      case (n_wr[3][7:6])
        2'd0:    rx_bits = 4'd5;
        2'd1:    rx_bits = 4'd7;
        2'd2:    rx_bits = 4'd6;
        default: rx_bits = 4'd8;
      endcase
      // Bits above the character and its parity bit read as 1s.
      rx_fill = 8'hFF << (rx_bits + {3'd0, n_wr[4][0]});

      // SDLC receive: flags and aborts on the line bits; data bits after
      // zero deletion feed the CRC checker 8 bits late and the character
      // assembler 10 bits late.
      if (rx_edge && sd_mode) begin
        n_lp_bit = enc[1] ? n_lp_h : rxd; n_lp_b = rxd;
        if (!n_wr[3][0] || dcd_off) begin
          if (!n_sd_hunt) begin
            n_sd_hunt = 1'b1;
            if (n_wr[15][4]) `SCC_EXT_RAISE
          end
          n_sd_in_frame = 1'b0; n_sd_rx_ones = 4'd0; n_sd_rx_raw = 8'h00; n_lp_eop = 1'b0;
        end else begin
          sd_b = rx_dec;
          n_sd_rx_raw = {sd_b, n_sd_rx_raw[7:1]};
          sd_del = !sd_b && n_sd_rx_ones == 4'd5;
          if (!sd_b)                       n_sd_rx_ones = 4'd0;
          else if (n_sd_rx_ones < 4'd8)    n_sd_rx_ones = n_sd_rx_ones + 4'd1;
          if (!sd_b && n_rx_break) begin
            n_rx_break = 1'b0;
            if (n_wr[15][7]) `SCC_BRK_RAISE
          end
          if (n_sd_rx_ones == 4'd7) begin
            n_rx_break = 1'b1; n_lp_eop = 1'b1;
            if (n_wr[15][7]) `SCC_BRK_RAISE
            if (!n_sd_hunt) begin
              n_sd_hunt = 1'b1;
              if (n_wr[15][4]) `SCC_EXT_RAISE
            end
            n_sd_in_frame = 1'b0;
          end
          rx_crc_pre = n_sd_hunt;
          // Loop: Go Active On Poll and an EOP (the seventh 1) go on loop;
          // on loop a flag then an EOP with it set and the transmitter
          // enabled take the loop.
          if (n_wr[10][1] || n_lp_on) begin
            if (n_lp_send || !n_wr[10][1] && n_sd_rx_ones >= 4'd7) ;
            else if (n_sd_rx_ones == 4'd7 && !n_lp_on) n_lp_on = n_wr[10][4];
            else if (n_sd_rx_ones == 4'd7) begin
              n_lp_send = n_lp_poll && n_wr[10][4] && tx_en; n_lp_poll = 1'b0;
            end else if (n_lp_on && n_sd_rx_raw == n_wr[7]) n_lp_poll = 1'b1;
          end
          // A parity bit is assembled after the data.
          sd_n = rx_bits + {3'd0, n_wr[4][0]};
          if (n_sd_in_frame && !sd_del) begin
            n_sd_rx_h13 = n_sd_rx_hist[14];
            n_sd_rx_hist = {sd_b, n_sd_rx_hist[31:15]};
            if (n_sd_rx_nb < 4'd11) n_sd_rx_nb = n_sd_rx_nb + 4'd1;
            rx_crc_go = n_sd_rx_nb > 4'd8; rx_crc_b = n_sd_rx_hist[23];
            if (n_sd_rx_nb > 4'd10) begin
              n_sd_rx_cnt = n_sd_rx_cnt + 4'd1;
              if (n_sd_rx_cnt == sd_n) begin
                sd_done = 1'b1; sd_char = sd_snap({n_sd_rx_hist[24:14], n_sd_rx_h13}, sd_n); n_sd_rx_cnt = 4'd0;
                sd_par_err = n_wr[4][0] &&
                             (^({n_sd_rx_hist[21:14], n_sd_rx_h13} & (9'h1FF << (4'd9 - sd_n))) ^ n_wr[4][1]) == 1'b0;
              end
            end
          end
          if (n_sd_rx_raw == n_wr[7]) begin
            sync_hit = 1'b1; n_lp_eop = 1'b0;
            if (n_sd_hunt) begin
              n_sd_hunt = 1'b0;
              if (n_wr[15][4]) `SCC_EXT_RAISE
            end else if (n_sd_in_frame && n_sd_rx_nb > 4'd10 && (n_sd_rx_chars || !n_wr[3][2])) begin
              // End of Frame; RR1 D3..D1 hold the residue count bit-reversed.
              if (!sd_done) sd_char = sd_snap({n_sd_rx_hist[24:14], n_sd_rx_h13}, sd_n);
              n_sd_residue = {n_sd_rx_cnt[0], n_sd_rx_cnt[1], n_sd_rx_cnt[2]};
              rx_push = 1'b1; rx_data = sd_char; rx_err = 4'h8; rx_crc_chk = 1'b1;
            end
            n_sd_in_frame = 1'b1; n_sd_rx_nb = 4'd0; n_sd_rx_cnt = 4'd0;
            n_sd_rx_chars = 1'b0; rx_crc_post = 1'b1;
          end else if (sd_done) begin
            // Address search: WR6 (high nibble with WR3 D1) or all 1s.
            if (!n_sd_rx_chars && n_wr[3][2] && sd_char != 8'hFF &&
                ((sd_char ^ n_wr[6]) & (n_wr[3][1] ? 8'hF0 : 8'hFF)) != 8'h00)
              n_sd_in_frame = 1'b0;
            else begin
              n_sd_rx_chars = 1'b1;
              rx_push = 1'b1; rx_data = sd_char; rx_err = {3'd0, sd_par_err}; rx_crc_chk = 1'b1;
            end
          end
        end
      end
      // With Loop Mode cleared and not sending, the channel leaves the loop
      // at an EOP, or at once while still in the Hunt an EOP started
      // (lp_eop: seven 1s, no flag since).
      if (sd_mode && n_lp_on && !n_wr[10][1] && !n_lp_send && n_lp_eop) begin
        n_lp_on = 1'b0; n_lp_poll = 1'b0;
        if (!(rx_edge && n_sd_rx_ones == 4'd7)) n_lp_own = LP_TX;
      end
      // TxD changes hands at a transmit cell edge, so FM never cuts a
      // cell; after an EOP exit the delay keeps the line to that edge.
      // Setting or clearing Loop Mode off loop, leaving the loop by a
      // write and leaving SDLC act at once.
      if (!sd_mode) n_lp_own = LP_TX;
      else if (tx_edge) n_lp_own = n_lp_send ? LP_TX : n_lp_on ? LP_DLY : n_wr[10][1] ? LP_GATES : LP_TX;
      else if (n_wr[10][1] && !n_lp_on && n_lp_own == LP_TX) n_lp_own = LP_GATES;
      else if (!n_wr[10][1] && !n_lp_on && n_lp_own == LP_GATES) n_lp_own = LP_TX;

      // Byte sync receive: hunt for the sync on the line bits; a character
      // loads once the 8 bits from its first are in (more with parity on 8
      // bits). The CRC checker runs 16 bits behind the line, its enable
      // taken at each load for the character before.
      if (rx_edge && bs_mode) begin
        if (!n_wr[3][0] || dcd_off) begin
          if (!n_sd_hunt) begin
            n_sd_hunt = 1'b1;
            if (n_wr[15][4] && !bs_ext) `SCC_EXT_RAISE
          end
        end else begin
          n_sd_rx_hist = {rx_dec, n_sd_rx_hist[31:15]};
          sync_hit = !bs_ext && sync_match(n_sd_rx_hist[31:16], n_wr[7], n_wr[6], n_wr[4][4], n_wr[10][0]);
          if (n_sd_hunt) begin
            rx_crc_post = 1'b1; n_sd_rx_cnt = 4'd0; n_sd_rx_pend = 2'd0; n_sd_strip_prev = 1'b1;
            if (bs_ext && !n_sync_pin) begin
              // The bit before /SYNC fell was the first of the character.
              n_sd_rx_cnt = 4'd2; n_sd_hunt = 1'b0;
            end else if (sync_hit) begin
              n_sd_hunt = 1'b0;
              if (n_wr[15][4]) `SCC_EXT_RAISE
              if (bs_hold && n_wr[10][4]) n_lp_poll = 1'b1;
            end
          end else begin
            rx_crc_go = n_sd_crc_on; rx_crc_b = n_sd_rx_hist[15];
            bs_n = rx_bits + {3'd0, n_wr[4][0]};
            bs_w = bs_n > 4'd8 ? bs_n : 4'd8;
            if (n_sd_rx_pend != 2'd0) begin
              n_sd_rx_pend = n_sd_rx_pend - 2'd1;
              bs_load = n_sd_rx_pend == 2'd0;
            end
            n_sd_rx_cnt = n_sd_rx_cnt + 4'd1;
            if (n_sd_rx_cnt >= bs_n) begin
              n_sd_rx_cnt = 4'd0;
              // The transmitter goes on at this boundary; Send Break clears.
              if (n_lp_poll) begin
                n_lp_on = 1'b1; n_lp_poll = 1'b0; n_wr[5][4] = 1'b0;
              end
              n_sd_rx_pend = 2'(bs_w - bs_n);
              if (n_sd_rx_pend == 2'd0) bs_load = 1'b1;
            end
            if (bs_load) begin
              bs_win = bs_w == 4'd9 ? n_sd_rx_hist[31:23] : {1'b0, n_sd_rx_hist[31:24]};
              // Parity over the data bits and the bit after them.
              bs_par_err = n_wr[4][0] && (^(bs_win & ((9'h002 << (bs_n - 4'd1)) - 9'h001)) ^ n_wr[4][1]) == 1'b0;
              n_sd_crc_on = n_wr[3][3] && !n_sd_strip_prev;
              n_sd_strip_prev = n_wr[3][1] && bs_win[7:0] == n_wr[6] &&
                                !(n_wr[4][5:4] == 2'b01 && n_wr[10][0]);
              if (!n_sd_strip_prev) begin
                rx_push = 1'b1; rx_data = bs_win[7:0]; rx_err = {3'd0, bs_par_err}; rx_crc_chk = 1'b1;
              end
            end
          end
        end
      end

      // /SYNC is Low for the receive clock after a sync match or flag.
      if (rx_edge) n_sd_sync_out = sync_hit;

      // The one CRC checker. SDLC hunt presets first; a pushed character
      // takes its CRC error from the stepped value; a flag or byte-sync
      // hunt presets after the check.
      if (rx_crc_pre) n_sd_rx_crc = {16{n_wr[10][7]}};
      if (rx_crc_go)  n_sd_rx_crc = crc_step(n_sd_rx_crc, rx_crc_b, n_wr[5][2]);
      if (rx_crc_chk && n_sd_rx_crc != (sd_mode ? 16'hF0B8 : 16'h0000)) rx_err[2] = 1'b1;
      if (rx_crc_post) n_sd_rx_crc = {16{n_wr[10][7]}};

      if (rx_edge) begin
        if (!sd_mode && !bs_mode) begin
        // RxD back High ends a break, an ext/status source.
        if (n_rx_break && rxa) begin
          n_rx_break = 1'b0;
          if (n_wr[15][7]) `SCC_BRK_RAISE
          // One null is left at the end of a break; odd parity flags it.
          rx_push = 1'b1; rx_data = 8'h00;
          rx_err = {3'd0, n_wr[4][0] & ~n_wr[4][1]};
        end

        // Disabled (or /DCD High under Auto Enables): held idle.
        if (!n_wr[3][0] || dcd_off) begin
          n_rx_state = RX_IDLE; n_rx_sub_count = 7'd0; n_rx_bit_count = 4'd0;
          n_rx_shift = 8'h00; n_rx_shift_err = 3'b000;
        end else begin
          case (n_rx_state)
            // Start bit on RxD Low; x1 samples bit 0 on the next edge.
            // The count starts after the detecting clock, so the recheck
            // and the samples land half a bit after it and on each centre.
            // A break holds the receiver until RxD returns High.
            RX_IDLE: if (!rxa && !n_rx_break) begin
              n_rx_shift = 8'h00; n_rx_bit_count = 4'd0;
              n_rx_state     = x1 ? RX_DATA : RX_START;
              n_rx_sub_count = 7'd0;
            end
            // A start bit gone High half a bit after detection was a glitch.
            RX_START: begin
              n_rx_sub_count = n_rx_sub_count + 7'd1;
              if (n_rx_sub_count == rx_mid && rxa) begin
                n_rx_state = RX_IDLE; n_rx_sub_count = 7'd0;
              end else if (|(n_rx_sub_count & cm_end)) begin
                n_rx_state = RX_DATA; n_rx_sub_count = 7'd0;
              end
            end
            RX_DATA: begin
              n_rx_sub_count = n_rx_sub_count + 7'd1;
              if (n_rx_sub_count == rx_mid && rxa)
                n_rx_shift[n_rx_bit_count[2:0]] = 1'b1;
              if (|(n_rx_sub_count & cm_end)) begin
                n_rx_sub_count = 7'd0;
                n_rx_bit_count = n_rx_bit_count + 4'd1;
                if (n_rx_bit_count == rx_bits) begin
                  n_rx_state = n_wr[4][0] ? RX_PARITY : RX_STOP;
                end
              end
            end
            RX_PARITY: begin
              n_rx_sub_count = n_rx_sub_count + 7'd1;
              rx_par = ^n_rx_shift ^ ~n_wr[4][1];
              if (n_rx_sub_count == rx_mid && rxa != rx_par)
                n_rx_shift_err = n_rx_shift_err | 3'b001;
              // The parity bit is loaded above the data when it fits.
              if (n_rx_sub_count == rx_mid && rxa && rx_bits != 4'd8)
                n_rx_shift[rx_bits[2:0]] = 1'b1;
              if (|(n_rx_sub_count & cm_end)) begin
                n_rx_sub_count = 7'd0; n_rx_state = RX_STOP;
              end
            end
            RX_STOP: begin
              n_rx_sub_count = n_rx_sub_count + 7'd1;
              if (n_rx_sub_count == rx_mid && !rxa)
                n_rx_shift_err = n_rx_shift_err | 3'b100;
              // A good stop bit ends the character at its centre, so a
              // fast sender's next start bit is not missed; a framing
              // error waits out the bit.
              if (|(n_rx_sub_count & cm_end) || (n_rx_sub_count == rx_mid && rxa)) begin
                n_rx_sub_count = 7'd0;
                // One stop bit is checked whatever WR4 D3:D2 select.
                // The break character itself is not loaded.
                if (n_rx_shift_err[2] && n_rx_shift == 8'h00 && !n_rx_break) begin
                  n_rx_break = 1'b1;
                  if (n_wr[15][7]) `SCC_BRK_RAISE
                end else begin
                  rx_push = 1'b1; rx_data = n_rx_shift; rx_err = {1'b0, n_rx_shift_err};
                end
                n_rx_shift_err = 3'b000;
                n_rx_state = RX_IDLE; n_rx_sub_count = 7'd0;
              end
            end
            default: ;
          endcase
        end

        end

        if (rx_push && !sd_mode) rx_data = rx_data | rx_fill;
      end

      // A received character waits in the stage and reaches the FIFO 8
      // PCLK rises after its sampling rise in async, 9 in sync and SDLC,
      // one more on the BRG or DPLL; a third character sends the oldest in
      // at once.
      for (int i = 0; i < 2; i++) if (rs_v[i]) n_rs_cnt[i] = rs_cnt[i] - 4'd1;
      rs_ld = rs_v[0] && (rs_cnt[0] == 4'd1 || (rx_push && rs_v[1]));
      if (rs_ld) begin
        n_rs_v[0] = rs_v[1]; n_rs_data[0] = rs_data[1]; n_rs_err[0] = rs_err[1];
        n_rs_res[0] = rs_res[1]; n_rs_cnt[0] = rs_cnt[1] - 4'd1;
        n_rs_v[1] = 1'b0;
        // Into the FIFO; a full FIFO loses its newest entry to this
        // character, tagged with overrun.
        if (n_rx_fifo_len == 2'd3) begin
          n_rx_fifo_data[2] = rs_data[0];
          n_rx_fifo_err[2]  = rs_err[0] | 4'h2;
        end else begin
          n_rx_fifo_data[n_rx_fifo_len] = rs_data[0];
          n_rx_fifo_err[n_rx_fifo_len]  = rs_err[0];
          n_rx_fifo_len = n_rx_fifo_len + 2'd1;
        end
        n_rx_err_sticky = n_rx_err_sticky | n_rx_fifo_err[0][1:0];
        n_rx_res_vis    = rs_res[0];
        if (n_rx_int_next_char) begin
          n_rx_int_forced = 1'b1; n_rx_int_next_char = 1'b0;
        end
      end
      rs_n = (sync_mode ? 4'd9 : 4'd8) + {3'd0, wr[11][6]};
      if (rx_push) begin
        if (n_rs_v[0]) begin
          n_rs_v[1] = 1'b1; n_rs_data[1] = rx_data; n_rs_err[1] = rx_err;
          n_rs_res[1] = n_sd_residue; n_rs_cnt[1] = rs_n;
        end else begin
          n_rs_v[0] = 1'b1; n_rs_data[0] = rx_data; n_rs_err[0] = rx_err;
          n_rs_res[0] = n_sd_residue; n_rs_cnt[0] = rs_n;
        end
      end

      // A latch closed from here on holds this PCLK's DCD and CTS.
      if (!ext_mid && n_ext_latch_closed) begin
        n_dcd_latch = dcd_now; n_cts_latch = cts_now;
      end else begin
        n_dcd_latch = dcd_mid; n_cts_latch = cts_mid;
      end
    end
  end

  // The DPLL's next count and its outputs, straight from the
  // registers: a counting PCLK never also has a command or a search exit.
  always_comb begin
    s_adj = (dp_cnt == 5'd5 && dp_adj == 2'd1) || (dp_cnt == 5'd4 && dp_adj == 2'd2);
    if (dp_cnt == 5'd5 && dp_adj == 2'd1)      s_cnt = 5'd5;
    else if (dp_cnt == 5'd4 && dp_adj == 2'd2) s_cnt = 5'd6;
    else                                       s_cnt = dp_cnt + 5'd1;
    dp_srx[0] = s_cnt[4]; dp_stx[0] = s_cnt[4];
    // FM's second miss enters search at 16, where both outputs are Low.
    if (s_cnt == 5'd2 && dp_miss_n == 2'd2) begin
      dp_srx[1] = 1'b0; dp_stx[1] = 1'b0;
    end else begin
      dp_srx[1] = s_cnt[3:0] >= 4'd4 && s_cnt[3:0] < 4'd12; dp_stx[1] = s_cnt[3];
    end
  end

  always_ff @(posedge clk) begin
    for (int i = 0; i < 16; i++) if (WR_HELD[i]) wr[i] <= n_wr[i];
    tx_buf <= n_tx_buf; tx_shift <= n_tx_shift;
    tx_buf_v <= n_tx_buf_v; tbe_vis <= n_tbe_vis;
    pin_full <= n_pin_full; pin_crc <= n_pin_crc; dtr_full <= n_dtr_full;
    ev_emp <= n_ev_emp; ev_hold <= n_ev_hold; ev_ipc <= n_ev_ipc; ev_pin <= n_ev_pin; ev_pcrc <= n_ev_pcrc;
    ev_eom <= n_ev_eom;
    for (int i = 0; i < WQ; i++) begin
      wq_v[i] <= n_wq_v[i]; wq_arm[i] <= n_wq_arm[i];
      wq_cnt[i] <= n_wq_cnt[i]; wq_reg[i] <= n_wq_reg[i]; wq_dat[i] <= n_wq_dat[i];
    end
    tx_buf_empty <= n_tx_buf_empty; tx_all_sent <= n_tx_all_sent;
    tx_underrun_eom <= n_tx_underrun_eom; tx_ip <= n_tx_ip; txd_q <= n_txd; crc_end <= n_crc_end;
    tbe_hold <= n_tbe_hold;
    tx_state <= n_tx_state; tx_bit_count <= n_tx_bit_count;
    tx_sub_count <= n_tx_sub_count; tx_stop_bit <= n_tx_stop_bit;
    baud_counter <= n_baud_counter; brg_out <= n_brg_out; brg_reload <= n_brg_reload; brg_zc <= n_brg_zc;
    brg_sync <= n_brg_sync;
    tx_break <= n_tx_break;
    ext_ip <= n_ext_ip; ext_latch_closed <= n_ext_latch_closed;
    dcd_latch <= n_dcd_latch; cts_latch <= n_cts_latch;
    break_latch <= n_break_latch; underrun_latch <= n_underrun_latch; brk_seen <= n_brk_seen;
    dcd_sync1 <= n_dcd_sync;
    cts_sync1 <= n_cts_sync;
    trxc_out_lvl <= n_trxc_out_lvl; rts_hold <= n_rts_hold;

    for (int i = 0; i < 3; i++) begin
      rx_fifo_data[i] <= n_rx_fifo_data[i]; rx_fifo_err[i] <= n_rx_fifo_err[i];
    end
    rx_fifo_len <= n_rx_fifo_len; rx_err_sticky <= n_rx_err_sticky; rx_held <= n_rx_held;
    for (int i = 0; i < 2; i++) begin
      rs_v[i] <= n_rs_v[i]; rs_data[i] <= n_rs_data[i]; rs_err[i] <= n_rs_err[i];
      rs_res[i] <= n_rs_res[i]; rs_cnt[i] <= n_rs_cnt[i];
    end
    rx_res_vis <= n_rx_res_vis;
    rx_shift_err <= n_rx_shift_err; rx_shift <= n_rx_shift; rx_state <= n_rx_state;
    rx_bit_count <= n_rx_bit_count; rx_sub_count <= n_rx_sub_count;
    rx_break <= n_rx_break;
    rx_int_next_char <= n_rx_int_next_char; rx_int_forced <= n_rx_int_forced;
    rx_lock <= n_rx_lock;
    sd_tx_sr <= n_sd_tx_sr; sd_tx_n <= n_sd_tx_n; sd_tx_kind <= n_sd_tx_kind;
    sd_tx_ones <= n_sd_tx_ones; sd_tx_crc <= n_sd_tx_crc; sd_tx_pipe <= n_sd_tx_pipe;
    sd_hunt <= n_sd_hunt; sd_in_frame <= n_sd_in_frame; sd_rx_chars <= n_sd_rx_chars;
    hunt_latch <= n_hunt_latch; sd_rx_raw <= n_sd_rx_raw; sd_rx_ones <= n_sd_rx_ones;
    sd_rx_nb <= n_sd_rx_nb; sd_rx_cnt <= n_sd_rx_cnt; sd_rx_hist <= n_sd_rx_hist;
    sd_rx_crc <= n_sd_rx_crc; sd_residue <= n_sd_residue; sd_rx_h13 <= n_sd_rx_h13;
    sd_tx_crc_on <= n_sd_tx_crc_on; sd_rx_pend <= n_sd_rx_pend; sd_crc_on <= n_sd_crc_on;
    sd_strip_prev <= n_sd_strip_prev; sd_sync_out <= n_sd_sync_out; sync_pin <= n_sync_pin;
    lp_on <= n_lp_on; lp_send <= n_lp_send; lp_poll <= n_lp_poll; lp_bit <= n_lp_bit;
    lp_eop <= n_lp_eop; lp_h <= n_lp_h; lp_b <= n_lp_b; lp_own <= n_lp_own; lp_drain <= n_lp_drain;
    dp_on <= n_dp_on; dp_search <= n_dp_search; dp_brg <= n_dp_brg; dp_fm <= n_dp_fm;
    dp_seen <= n_dp_seen; dp_miss1 <= n_dp_miss1; dp_miss2 <= n_dp_miss2; dp_cnt <= n_dp_cnt;
    dp_adj <= n_dp_adj; dp_next <= n_dp_next; dp_miss_n <= n_dp_miss_n; dp_clk <= n_dp_clk;
    dp_rx_in <= n_dp_rx_in; dp_rxo <= n_dp_rxo; dp_txo <= n_dp_txo; tx_line <= n_tx_line;
    tx_raw <= n_tx_raw; rx_prev <= n_rx_prev;

    // Pins sampled at every PCLK rise.
    if (pclk_rise) begin
      dcd_live  <= dcd_now;
      cts_live  <= cts_now;
      prev_rtxc <= rxc_in;
      prev_trxc <= trxc_in;
    end
  end

  // /SYNC reaches the pin four PCLKs after the receive clock edge that
  // moves it (TdRXC(SY), 4 to 7 PCLKs).
  logic [3:0] sync_dly;
  always_ff @(posedge clk) begin
    if (reset_ch)       sync_dly <= 4'd0;
    else if (pclk_rise) sync_dly <= {sync_dly[2:0], sd_sync_out};
  end
  assign sync_low_o = sync_dly[3];

  assign txd = wr[14][3] ? rxd : tx_out;
  assign trxc_out_level = trxc_out_lvl;
  assign rts_n          = ~wr[5][1] & ~rts_hold;
  // WR14 D2: /DTR//REQ is Low while the transmit buffer is empty, High
  // for one PCLK as the flag or sync after a CRC loads.
  assign dtr_n          = wr[14][2] ? dtr_full | crc_end : ~wr[5][7];
  // An input while it clocks the receiver or transmitter.
  assign trxc_drive     = wr[11][2] & (wr[11][6:5] != 2'd1) & (wr[11][4:3] != 2'd1);
  assign wreq_mode      = wr[1][7:5];
  assign req_tx         = ~pin_full & ~pin_crc;
  assign req_rx         = rx_avail & ~rx_lock;
  assign tbe            = ~pin_full;
  assign rx_any         = rx_avail;


`undef SCC_HUNT
`undef SCC_EXT_RAISE
`undef SCC_BRK_RAISE
`undef SCC_TBE_STEP

endmodule

`default_nettype wire
