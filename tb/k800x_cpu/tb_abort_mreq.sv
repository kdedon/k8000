// tb_abort_mreq -- MREQ in an IF1 that /ABORT kills, on a Z8003 (Z8004
// with SEGMENTED=0).
//
// MREQ R5 (7B5D) in system mode samples /MI and moves /MO on the rise
// ending its IF1's T3: /MI High drives /MO Low. Aborted, the word must
// have no effect: /MI unsampled (`mq_pend_q` never set) and /MO High.
//
// Pins move just after a CLK fall, indexed from the IF1's T1 fall (0).
// /WAIT is sampled on the fall, /ABORT on the next rise: index 0 is
// /ABORT's T2 sample (the rise opening T2); index n >= 1 goes with the
// /WAIT sample at fall n (T2's fall is 1) and counts only if that sample
// is Low. Five waits hold /WAIT Low at falls 1-5, as the manual asks with
// an abort.
//
// Each case also checks the IF1's length (/DS rises at fall 2 + waits);
// with /STOP Low into the fetch, that the next cycle other than a refresh
// waits for it; and, aborted, that the next IF1 fetches the word after
// MREQ, at the clock after T3 or once /STOP rises.
//
// Run: make test-abort-mreq

module tb_abort_mreq #(parameter bit SEGMENTED = 1'b1);
  logic clk = 1'b0;
  always #5 clk = ~clk;
  logic mclk = 1'b0;
  initial begin #0.5; forever #1 mclk = ~mclk; end
  logic clk_pq = 1'b0;
  always @(posedge mclk) clk_pq <= clk;
  wire  clk_rise = clk & ~clk_pq;
  wire  clk_fall = ~clk & clk_pq;

  logic        reset_n, abort_n, wait_n, stop_n, mi_n;
  logic [15:0] ad_in;
  logic [15:0] ad_out;
  logic        ad_drive, bus_drive;
  logic [6:0]  sn;
  logic        as_n, ds_n, mreq_n, r_w, b_w, n_s;
  logic [3:0]  st;
  logic        busack_n, mo_n;

  z8000_cpu #(.SEGMENTED(SEGMENTED), .VMPU(1'b1)) dut (
    .clk(mclk), .clk_rise(clk_rise), .clk_fall(clk_fall), .reset_n(reset_n),
    .ad_in(ad_in), .stop_n(stop_n), .wait_n(wait_n), .busreq_n(1'b1),
    .nmi_n(1'b1), .nvi_n(1'b1), .vi_n(1'b1), .segt_n(1'b1),
    .abort_n(abort_n), .mi_n(mi_n),
    .ad_out(ad_out), .ad_drive(ad_drive), .bus_drive(bus_drive), .sn(sn),
    .as_n(as_n), .ds_n(ds_n), .mreq_n(mreq_n),
    .r_w(r_w), .b_w(b_w), .n_s(n_s), .st(st),
    .busack_n(busack_n), .mo_n(mo_n)
  );

  localparam logic [15:0] PROG = 16'h0100;
  logic [15:0] mem [0:255];
  logic [15:0] lat_addr;
  logic        as_q, ds_q;
  always @(negedge clk) begin
    if (as_q && !as_n && ad_drive) lat_addr <= ad_out;
    as_q <= as_n;
    ds_q <= ds_n;
  end
  assign ad_in = mem[lat_addr[8:1]];

  // Fall index within the MREQ IF1 (0 at its T1 fall), where /DS rose,
  // where the next /AS other than a refresh fell, and where the IF1 of
  // the word after MREQ fell.
  wire   if1_t1 = as_q && !as_n && ad_drive && ad_out == PROG && st == 4'b1101;
  logic  seen;
  int    cnt, ds_at, as_at, nx_at;
  always @(negedge clk or negedge reset_n) begin
    if (!reset_n) begin seen <= 1'b0; cnt <= 0; ds_at <= -1; as_at <= -1; nx_at <= -1; end
    else begin
      if (if1_t1) seen <= 1'b1;
      if (seen) cnt <= cnt + 1;
      if (seen && ds_n && !ds_q && ds_at < 0) ds_at <= cnt;
      if (seen && as_q && !as_n && st != 4'b0001 && as_at < 0) as_at <= cnt + 1;
      if (seen && as_q && !as_n && ad_drive && st == 4'b1101 && ad_out == PROG + 16'd2 && nx_at < 0)
        nx_at <= cnt + 1;
    end
  end
  wire live = reset_n && (seen || if1_t1);
  wire int fall = seen ? cnt + 1 : 0;

  // Indexed as the fall is reached, driven just after it. /STOP is Low
  // from reset to fall nstop, so the CPU stops at the MREQ fetch.
  int a_from, a_to, nwait, nstop;
  bit armed = 1'b0;                 // reset released
  always @(negedge clk) begin
    int  f;
    bit  l, r;
    f = fall; l = live; r = armed && !seen && !if1_t1;
    #1;
    abort_n = !(l && f >= a_from && f <= a_to);
    wait_n  = !(l && f >= 1 && f <= nwait);
    stop_n  = !(nstop > 0 && (r || (l && f < nstop)));
  end

  int unsigned mo_low = 0, abt_n = 0, pend_n = 0;
  always @(posedge mclk) begin
    if (!mo_n)                  mo_low <= mo_low + 1;
    if (dut.u_sequencer.abt_q)  abt_n  <= abt_n + 1;
    if (dut.mq_pend_q)          pend_n <= pend_n + 1;
  end

  int unsigned failed = 0, n_case = 0;

  // abort Low over falls af..at (af < 0: never), nw Low /WAIT samples,
  // /STOP Low before fall ns, /MI level; aborted: the abort should be taken.
  task automatic run(input string what, input int af, input int at, input int nw,
                     input int ns, input bit mi, input bit aborted);
    int i;
    int unsigned mo0, abt0, p0;
    bit took, pend, mo;
    for (i = 0; i < 256; i++) mem[i] = 16'h8D07;   // NOP
    if (SEGMENTED) begin mem[1] = 16'hC000; mem[2] = 16'h0000; mem[3] = PROG; end
    else           begin mem[1] = 16'h4000; mem[2] = PROG; end
    mem[PROG >> 1] = 16'h7B5D;                     // MREQ R5
    a_from = af; a_to = at; nwait = nw; nstop = ns; mi_n = mi;
    reset_n = 1'b0;
    armed   = 1'b0;
    repeat (4) @(posedge clk);
    mo0 = mo_low; abt0 = abt_n; p0 = pend_n;
    reset_n = 1'b1;
    armed   = 1'b1;
    repeat (200) @(posedge clk);
    n_case++;
    took = abt_n != abt0;
    pend = pend_n != p0;
    mo   = mo_low != mo0;
    if (!seen || took != aborted || pend == aborted || mo != (!aborted && mi)
        || ds_at != 2 + nw || (ns > 0 && as_at <= ns)
        || (aborted && (ns > 0 ? nx_at <= ns : nx_at != ds_at + 1))) begin
      failed++;
      $display("FAIL  %s: abort taken %0b (want %0b), /MI sampled %0b, /MO Low %0b (want %0b), /DS rose at fall %0d (want %0d), next /AS at fall %0d, next IF1 at fall %0d",
               what, took, aborted, pend, mo, !aborted && mi, ds_at, 2 + nw, as_at, nx_at);
    end
  endtask

  initial begin
    as_q = 1'b1; ds_q = 1'b1; lat_addr = 16'h0000;
    abort_n = 1'b1; wait_n = 1'b1; stop_n = 1'b1; mi_n = 1'b1;
    run("no abort",                          -1, -1, 0,  0, 1'b1, 1'b0);
    run("no abort, five waits",              -1, -1, 5,  0, 1'b1, 1'b0);
    run("no abort, /MI Low",                 -1, -1, 0,  0, 1'b0, 1'b0);
    run("abort at T2 only, five waits",       0,  0, 5,  0, 1'b1, 1'b1);
    run("abort at T2 only, no waits",         0,  0, 0,  0, 1'b1, 1'b1);
    run("abort at index 1, no waits",         1,  1, 0,  0, 1'b1, 1'b0);
    run("abort held, five waits",             0, 99, 5,  0, 1'b1, 1'b1);
    run("abort at the first wait sample",     1,  1, 5,  0, 1'b1, 1'b1);
    run("abort at the middle wait sample",    3,  3, 5,  0, 1'b1, 1'b1);
    run("abort at the fourth wait sample",    4,  4, 5,  0, 1'b1, 1'b1);
    run("abort at the last wait sample",      5,  5, 5,  0, 1'b1, 1'b1);
    run("abort after the waits",              6,  6, 5,  0, 1'b1, 1'b0);
    run("abort held, five waits, /MI Low",    0, 99, 5,  0, 1'b0, 1'b1);
    run("abort at T2 only, /MI Low",          0,  0, 5,  0, 1'b0, 1'b1);
    run("no abort, /STOP Low",               -1, -1, 0, 12, 1'b1, 1'b0);
    run("abort held, five waits, /STOP",      0, 99, 5, 12, 1'b1, 1'b1);
    run("abort at a wait, /STOP, /MI Low",    2,  2, 5, 12, 1'b0, 1'b1);
    if (failed == 0) $display("RESULT PASS  tb_abort_mreq  %s: %0d cases", SEGMENTED ? "Z8003" : "Z8004", n_case);
    else             $display("RESULT FAIL  tb_abort_mreq  %s: %0d of %0d cases", SEGMENTED ? "Z8003" : "Z8004", failed, n_case);
    $finish;
  end
endmodule
