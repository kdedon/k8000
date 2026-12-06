// tb_mmu_dmasync -- Z8010 DMA cycles and the DMASYNC hand-back.
//
// z8010_mmu.pdf (00-2046-03): DMASYNC is taken at the CLK rise (AC #20/#22
// p.573, waveform p.572); High after >= 2 Low samples starts a DMA cycle,
// and two High samples give the bus back to the CPU (p.566); a Low DMASYNC
// is a master that does not use the MMU (p.571). DMA cycles are drawn as the
// Z8016 does (1988 Data Book p.201 Fig 14): DMASYNC High at the T1 rise
// only, offset, status and a /AS pulse after it, /AS High by the T2 rise
// (AC #36), /DS Low in T2-T3. They are translated at the /AS rise with DMA
// Inhibit in place of CPU Inhibit, suppress for that cycle only, no /SEGT,
// no status capture (p.565-566), REF/CHG as for the CPU.
// With DMASYNC = /BUSACK, the rise after /BUSACK rises starts a DMA cycle
// that never comes and the next gives the bus to the CPU (CPU Fig 15).
//
// Every case runs at 1, 2, 3, 5 and 8 master clocks per CLK.
//
// Run: make test-mmu-dmasync

`default_nettype none
module tb_mmu_dmasync;

  logic mclk = 1'b0;
  always #5 mclk = ~mclk;

  // CLK rise pulse every `div` master clocks.
  int   div = 2;
  int   cnt = 0;
  logic clk_in = 1'b0;
  always @(posedge mclk) begin
    cnt    <= (cnt + 1 >= div) ? 0 : cnt + 1;
    clk_in <= (cnt + 1 >= div);
  end

  logic       reset_n = 1'b0;
  logic [7:0] ad = 8'h00;
  logic [6:0] sn = 7'h00;
  logic [3:0] st = 4'h0;
  logic       as_n = 1'b1, ds_n = 1'b1, r_w = 1'b1, cs_n = 1'b1;
  logic       dmasync = 1'b1;

  logic [15:0] pa;
  logic        pa_drive, segt_n, sup_n;
  logic [7:0]  data, data_drive;

  z8010_mmu dut (
    .clk(mclk), .clk_in(clk_in), .reset_n(reset_n),
    .ad(ad), .sn(sn), .st(st), .as_n(as_n), .ds_n(ds_n), .r_w(r_w), .n_s(1'b0),
    .cs_n(cs_n), .dmasync(dmasync),
    .pa(pa), .pa_drive(pa_drive), .segt_n(segt_n), .sup_n(sup_n),
    .data(data), .data_drive(data_drive)
  );

  localparam logic [3:0] ST_SIO = 4'h3;
  localparam logic [3:0] ST_MEM = 4'h8;

  localparam int DIVS [5] = '{1, 2, 3, 5, 8};

  // Set by any master clock with /SUP Low; tasks clear it.
  logic sup_seen = 1'b0;
  always @(posedge mclk) if (!sup_n) sup_seen <= 1'b1;

  // Status of DMA and foreign-master cycles.
  logic [3:0] dst = ST_MEM, fst = ST_MEM;

  int unsigned checks = 0, fails = 0;
  task automatic ck(input bit ok, input string name, input string detail);
    checks++;
    if (!ok) begin
      fails++;
      $display("  FAIL  div %0d  %s: %s", div, name, detail);
    end
  endtask

  task automatic rise();
    @(posedge mclk iff clk_in); #1;
  endtask
  task automatic mck();
    @(posedge mclk); #1;
  endtask

  // REF and CHG of descriptor `i` ({REF, CHG, DIRW, EXC, SYS, RD}).
  function automatic logic [1:0] refchg(input int i);
    return dut.desc_at[i][5:4];
  endfunction

  // One CPU cycle: /AS Low across a CLK rise, /DS Low for two rises. PA is
  // sampled in the master clock after the /AS rise and again with /DS Low.
  // A command cycle (ST 3) puts `d` on AD for its data phase.
  task automatic cycle(input logic [3:0] s, input logic [6:0] seg, input logic [7:0] a,
                       input logic rd, input logic [7:0] d,
                       output logic [15:0] pa_as, output logic drv_as,
                       output logic [15:0] pa_ds, output logic drv_ds);
    st = s; sn = seg; ad = a; r_w = rd; cs_n = (s != ST_SIO); as_n = 1'b0;
    rise(); as_n = 1'b1;
    mck(); pa_as = pa; drv_as = pa_drive;
    if (s == ST_SIO) ad = d;
    rise(); ds_n = 1'b0;
    mck(); pa_ds = pa; drv_ds = pa_drive;
    rise(); rise(); ds_n = 1'b1; cs_n = 1'b1; r_w = 1'b1;
    rise();
  endtask

  task automatic cmd(input logic [7:0] c, input logic [7:0] d);
    logic [15:0] p1, p2; logic v1, v2;
    rise();
    cycle(ST_SIO, 7'h00, c, 1'b0, d, p1, v1, p2, v2);
  endtask

  task automatic desc(input logic [7:0] i, input logic [15:0] b, input logic [7:0] lim,
                      input logic [7:0] at);
    cmd(8'h01, i);
    cmd(8'h0B, b[15:8]); cmd(8'h0B, b[7:0]); cmd(8'h0B, lim); cmd(8'h0B, at);
  endtask

  // A CPU read of segment `seg`, page `page`, starting at the next CLK rise;
  // PA must be `want` and driven at both samples, /SUP and /SEGT High.
  task automatic cpu_read(input logic [6:0] seg, input logic [7:0] page,
                          input logic [15:0] want, input string what);
    logic [15:0] p1, p2; logic v1, v2;
    rise();
    cycle(ST_MEM, seg, page, 1'b1, 8'h00, p1, v1, p2, v2);
    ck(v1 && p1 == want, {what, ", /AS rise"}, $sformatf("pa %04h drive %0b, want %04h", p1, v1, want));
    ck(v2 && p2 == want, {what, ", /DS Low"},  $sformatf("pa %04h drive %0b, want %04h", p2, v2, want));
  endtask

  // A master's cycle with DMASYNC Low throughout (p.571: it does not use the
  // MMU): no PA, no /SUP, no /SEGT, no REF/CHG, no capture, even writing a
  // read-only segment.
  task automatic foreign_write(input logic [6:0] seg, input logic [7:0] page, input string what);
    logic [15:0] p1, p2; logic v1, v2, s, t, t0; logic [1:0] rc; logic [7:0] vt;
    rc = refchg(seg); vt = dut.viol_type; t0 = segt_n;
    st = fst; sn = seg; ad = page; r_w = 1'b0; as_n = 1'b0;
    mck(); v1 = pa_drive;
    rise(); as_n = 1'b1;
    mck(); v2 = pa_drive; s = sup_n; t = segt_n;
    rise(); ds_n = 1'b0;
    mck(); v2 = v2 | pa_drive; s = s & sup_n; t = t & segt_n;
    rise(); rise(); ds_n = 1'b1; r_w = 1'b1;
    ck(!v1 && !v2, {what, ", no PA"}, $sformatf("drive %0b %0b", v1, v2));
    ck(s && t == t0, {what, ", no /SUP or /SEGT"}, $sformatf("sup_n %0b segt_n %0b", s, t));
    ck(refchg(seg) == rc && dut.viol_type == vt, {what, ", no REF/CHG or VTR"},
       $sformatf("refchg %02b->%02b vtr %02h->%02h", rc, refchg(seg), vt, dut.viol_type));
  endtask

  // DMASYNC = /BUSACK: High in CPU cycles, Low for `n` rises of a grant with
  // SN at `gseg` and the held status of a write. `fm` puts a foreign
  // master's write in the grant. Then the CPU's read, after one more High
  // rise when `gap`, else at once after the second High rise (CPU Fig 15).
  // The rise that first sees /BUSACK High writes no REF/CHG.
  task automatic busack(input int n, input bit gap, input bit fm, input logic [6:0] gseg,
                        input string what);
    logic [1:0] rc;
    dmasync = 1'b1; rise(); rise(); rise();
    rc = refchg(gseg);
    dmasync = 1'b0; sn = gseg; ad = 8'h14; st = ST_MEM; r_w = 1'b0;
    repeat (n) rise();
    if (fm) foreign_write(7'h01, 8'h22, {what, ", foreign master"});
    sn = gseg; st = ST_MEM; r_w = 1'b0;
    dmasync = 1'b1;
    rise();
    if (gap) rise();
    cpu_read(7'h00, 8'hF5, 16'h0115, what);
    ck(refchg(gseg) == rc, {what, ", no REF/CHG at the hand-back"},
       $sformatf("refchg %02b->%02b", rc, refchg(gseg)));
    cpu_read(7'h00, 8'hF5, 16'h0115, {what, ", next cycle"});
  endtask

  // DMASYNC idle Low with High pulses of `n` rises and no /AS: nothing is
  // translated or recorded; a later /AS cycle with DMASYNC Low is not
  // translated; with DMASYNC High again the CPU's cycle is.
  task automatic pulse(input int n, input string what);
    logic [1:0] rc;
    dmasync = 1'b0; rise(); rise(); rise();
    rc = refchg(2);
    dmasync = 1'b1; sn = 7'h02; ad = 8'h14; st = ST_MEM; r_w = 1'b0;
    repeat (n) rise();
    dmasync = 1'b0; r_w = 1'b1;
    rise();
    ck(refchg(2) == rc, {what, ", no REF/CHG"}, $sformatf("refchg %02b->%02b", rc, refchg(2)));
    foreign_write(7'h01, 8'h22, {what, ", then a cycle with DMASYNC Low"});
    dmasync = 1'b1; rise();
    cpu_read(7'h00, 8'hF5, 16'h0115, {what, ", then the CPU"});
  endtask

  // A Z8016 flowthrough memory cycle (Fig 14), entered just after a CLK
  // rise that sampled DMASYNC Low, with one Low sample before it. Checks PA
  // with /AS Low and with /DS Low, /SUP, no /SEGT, REF/CHG and no capture.
  // `t2hi` holds DMASYNC High at the T2 rise too (the second High sample),
  // `next` raises it in T3 for a back-to-back DMA cycle on `nseg`, which
  // the next call runs with `cont`.
  task automatic dma(input logic [6:0] seg, input logic [7:0] page, input logic rd,
                     input logic [15:0] want, input bit viol, input logic [1:0] want_rc,
                     input bit t2hi, input bit next, input logic [6:0] nseg, input bit cont,
                     input string what);
    logic [15:0] p1, p2; logic v1, v2, s1, s2, s3, v3, t, t0;
    logic [7:0] vt, bc; logic cap;
    vt = dut.viol_type; bc = dut.bcsr; cap = dut.viol_captured; t0 = segt_n;
    sup_seen = 1'b0;
    if (cont) begin
      if (div >= 2) rise();                                                 // T1
    end else begin
      mck(); dmasync = 1'b1; sn = seg; ad = 8'hEE; st = 4'h0; r_w = 1'b1; // prior T3
      rise();                                                               // T1
    end
    dmasync = 1'b0; st = dst; r_w = rd; ad = page; as_n = 1'b0;
    repeat ((div >= 2) ? div / 2 : 1) mck();
    p1 = pa; v1 = pa_drive;
    as_n = 1'b1;
    if (t2hi) dmasync = 1'b1;
    if (div >= 2) rise();                                                   // T2
    dmasync = 1'b0; ds_n = 1'b0;
    mck(); p2 = pa; v2 = pa_drive; s1 = sup_n; t = segt_n;
    rise();                                                                 // T3
    s2 = sup_n; t = t & segt_n;
    ds_n = 1'b1; ad = 8'hEE; st = 4'h0; r_w = 1'b1;
    sn = next ? nseg : 7'h3F;
    if (next) dmasync = 1'b1;
    mck(); s3 = sup_n; v3 = pa_drive;
    ck(v1 && p1 == want, {what, ", PA with /AS Low"}, $sformatf("pa %04h drive %0b, want %04h", p1, v1, want));
    ck(v2 && p2 == want, {what, ", PA with /DS Low"}, $sformatf("pa %04h drive %0b, want %04h", p2, v2, want));
    ck(s1 == !viol && s2 == !viol, {what, ", /SUP to the /DS rise"},
       $sformatf("sup_n %0b %0b, want %0b", s1, s2, !viol));
    ck(sup_seen == viol, {what, ", /SUP only on a violation"}, $sformatf("seen %0b", sup_seen));
    ck(s3 && !v3, {what, ", /SUP and PA released at the /DS rise"}, $sformatf("sup_n %0b drive %0b", s3, v3));
    ck(t == t0, {what, ", no /SEGT"}, $sformatf("segt_n %0b, was %0b", t, t0));
    ck(refchg(seg) == want_rc, {what, ", REF/CHG"}, $sformatf("%02b, want %02b", refchg(seg), want_rc));
    ck(dut.viol_type == vt && dut.bcsr == bc && dut.viol_captured == cap, {what, ", no capture"},
       $sformatf("vtr %02h bcsr %02h", dut.viol_type, dut.bcsr));
  endtask

  // DMASYNC Low for two rises, so the next High starts a DMA cycle.
  task automatic arm();
    dmasync = 1'b0; rise(); rise();
  endtask

  // A CPU cycle from the next CLK rise; /SEGT and /SUP sampled after its
  // /AS rise.
  task automatic cpu_cyc(input logic [3:0] s, input logic [6:0] seg, input logic [7:0] page,
                         input logic rd, output logic t, output logic u);
    rise();
    st = s; sn = seg; ad = page; r_w = rd; as_n = 1'b0;
    rise(); as_n = 1'b1;
    mck(); t = segt_n; u = sup_n;
    rise(); ds_n = 1'b0;
    rise(); rise(); ds_n = 1'b1; r_w = 1'b1;
    rise();
  endtask

  // A violating CPU cycle: /SEGT, /SUP and VTR `vt`; then Reset VTR.
  task automatic cpu_viol(input logic [6:0] seg, input logic [7:0] page, input logic rd,
                          input logic [7:0] vt, input string what);
    logic t, u;
    cpu_cyc(ST_MEM, seg, page, rd, t, u);
    ck(!t && !u, {what, ", /SEGT and /SUP"}, $sformatf("segt_n %0b sup_n %0b", t, u));
    ck(dut.viol_type == vt, {what, ", VTR"}, $sformatf("%02h, want %02h", dut.viol_type, vt));
    dmasync = 1'b1; rise();
    cmd(8'h11, 8'h00);
  endtask

  // /BUSACK grant of `n` rises, then the CPU's write to the read-only
  // segment right after the second High rise: a CPU cycle, so it traps.
  task automatic busack_viol(input int n, input string what);
    dmasync = 1'b1; rise(); rise(); rise();
    dmasync = 1'b0; sn = 7'h02; st = ST_MEM; r_w = 1'b0;
    repeat (n) rise();
    dmasync = 1'b1;
    rise();
    cpu_viol(7'h01, 8'h22, 1'b0, 8'h01, what);
  endtask

  // DMASYNC High at a T1 rise after one Low sample only (p.566 asks two):
  // not a DMA cycle, so a read of a CPU-Inhibit segment traps. At one
  // master clock per CLK the /AS rise follows the Low T2 sample, a cycle
  // neither protocol draws; not run there.
  task automatic one_low(input string what);
    logic t;
    dmasync = 1'b1; rise(); rise(); rise();
    dmasync = 1'b0; rise();
    mck(); dmasync = 1'b1; sn = 7'h05; ad = 8'hEE; st = 4'h0; r_w = 1'b1;
    rise();                                                                 // T1
    dmasync = 1'b0; st = ST_MEM; ad = 8'h40; as_n = 1'b0;
    repeat (div / 2) mck();
    as_n = 1'b1;
    rise();                                                                 // T2
    ds_n = 1'b0;
    mck(); t = segt_n;
    rise(); ds_n = 1'b1;
    mck();
    ck(!t && dut.viol_type == 8'h08, {what, ", CPU-Inhibit trap"},
       $sformatf("segt_n %0b vtr %02h", t, dut.viol_type));
    dmasync = 1'b1; rise();
    cmd(8'h11, 8'h00);
  endtask

  // A CPU violation holds /SUP on the instruction's later memory cycles
  // (p.565): DMA and foreign cycles in between are not suppressed, and
  // neither, with ST = 1101, ends the hold.
  task automatic hold(input string what);
    logic t, u;
    dmasync = 1'b1; rise(); rise();
    cpu_cyc(ST_MEM, 7'h01, 8'h22, 1'b0, t, u);                              // RDV
    arm();
    dma(7'h02, 8'h30, 1'b1, 16'h0230, 1'b0, 2'b10, 1'b0, 1'b0, 7'h00, 1'b0, {what, ", DMA read"});
    arm(); dst = 4'hD;
    dma(7'h02, 8'h31, 1'b1, 16'h0231, 1'b0, 2'b10, 1'b0, 1'b0, 7'h00, 1'b0, {what, ", DMA ST 1101"});
    dst = ST_MEM; dmasync = 1'b0;
    foreign_write(7'h04, 8'h22, {what, ", foreign write"});
    fst = 4'hD;
    foreign_write(7'h04, 8'h23, {what, ", foreign ST 1101"});
    fst = ST_MEM;
    dmasync = 1'b1; rise();
    cpu_cyc(ST_MEM, 7'h00, 8'h10, 1'b1, t, u);
    ck(!u, {what, ", the CPU's next memory cycle still suppressed"}, "sup_n 1");
    rise();
    cmd(8'h11, 8'h00);
  endtask

  // ISN/IOFF follow the CPU's first-word fetches only (Fawcett p.172).
  task automatic isn(input string what);
    logic t, u;
    dmasync = 1'b1; rise(); rise();
    cpu_cyc(4'hD, 7'h04, 8'h77, 1'b1, t, u);
    arm(); dst = 4'hD;
    dma(7'h02, 8'h31, 1'b1, 16'h0231, 1'b0, 2'b10, 1'b0, 1'b0, 7'h00, 1'b0, {what, ", DMA ST 1101"});
    dst = ST_MEM; dmasync = 1'b0; fst = 4'hD;
    foreign_write(7'h02, 8'h42, {what, ", foreign ST 1101"});
    fst = ST_MEM;
    ck(dut.isn == 7'h04 && dut.ioffset == 8'h77, {what, ", ISN/IOFF"},
       $sformatf("%02h:%02h, want 04:77", dut.isn, dut.ioffset));
    dmasync = 1'b1; rise();
  endtask

  // p.566: a Low DMASYNC keeps the MMU off an indeterminate SN.
  task automatic sn_hold(input string what);
    dmasync = 1'b1; sn = 7'h12; rise(); rise();
    dmasync = 1'b0; sn = 7'h3F; rise(); rise(); rise();
    ck(dut.sn_clk == 7'h12, {what, ", held while Low"}, $sformatf("sn_clk %02h", dut.sn_clk));
    dmasync = 1'b1; rise();
    ck(dut.sn_clk == 7'h3F, {what, ", loaded when High"}, $sformatf("sn_clk %02h", dut.sn_clk));
  endtask

  initial begin
    repeat (20) @(posedge mclk);
    reset_n = 1'b1;
    cmd(8'h00, 8'hC0);                                    // MSEN, TRNS

    foreach (DIVS[i]) begin
      div = DIVS[i];
      dmasync = 1'b1;
      repeat (4) rise();
      desc(8'h00, 16'h0020, 8'hFF, 8'h00);                // plain
      desc(8'h01, 16'h0100, 8'hFF, 8'h01);                // read only
      desc(8'h02, 16'h0200, 8'hFF, 8'h00);                // SN during grants and pulses
      desc(8'h03, 16'h0300, 8'hFF, 8'h10);                // DMA Inhibit
      desc(8'h04, 16'h0400, 8'hFF, 8'h00);                // plain
      desc(8'h05, 16'h0500, 8'hFF, 8'h04);                // CPU Inhibit
      desc(8'h06, 16'h0600, 8'h80, 8'h20);                // DIRW, warning page 80
      cmd(8'h11, 8'h00);                                  // reset VTR

      busack(1, 1'b1, 1'b0, 7'h02, "/BUSACK one-CLK grant");
      busack(4, 1'b1, 1'b0, 7'h02, "/BUSACK long grant");
      busack(4, 1'b0, 1'b0, 7'h02, "/BUSACK long grant, /AS after the second High rise");
      busack(2, 1'b0, 1'b1, 7'h02, "/BUSACK grant with a foreign master's cycle");
      pulse(1, "one-CLK DMASYNC pulse");
      pulse(2, "two-CLK DMASYNC pulse");
      pulse(5, "long DMASYNC pulse");

      arm();
      dma(7'h02, 8'h14, 1'b1, 16'h0214, 1'b0, 2'b10, 1'b0, 1'b0, 7'h00, 1'b0, "DMA read");
      arm();
      dma(7'h01, 8'h22, 1'b0, 16'h0122, 1'b1, 2'b00, 1'b0, 1'b0, 7'h00, 1'b0, "DMA write to read-only");
      arm();
      dma(7'h03, 8'h40, 1'b1, 16'h0340, 1'b1, 2'b00, 1'b0, 1'b0, 7'h00, 1'b0, "DMA read of a DMA-Inhibit segment");
      arm();
      dma(7'h01, 8'h23, 1'b0, 16'h0123, 1'b1, 2'b00, 1'b1, 1'b0, 7'h00, 1'b0, "DMA write to read-only, DMASYNC High at T2");
      arm();
      dma(7'h00, 8'h15, 1'b1, 16'h0035, 1'b0, 2'b10, 1'b0, 1'b1, 7'h04, 1'b0, "back-to-back DMA read");
      dma(7'h04, 8'h16, 1'b0, 16'h0416, 1'b0, 2'b11, 1'b0, 1'b0, 7'h00, 1'b1, "back-to-back DMA write");
      dmasync = 1'b1; rise();
      cpu_read(7'h03, 8'h40, 16'h0340, "CPU read of the DMA-Inhibit segment");
      ck(dut.viol_type == 8'h00 && segt_n, "CPU after DMA, nothing recorded",
         $sformatf("vtr %02h segt_n %0b", dut.viol_type, segt_n));

      // p.563: DMA Inhibit, not CPU Inhibit, governs DMA. Fawcett p.173
      // Table 9.1: a DMA write warning gives no signal.
      arm();
      dma(7'h05, 8'h40, 1'b1, 16'h0540, 1'b0, 2'b10, 1'b0, 1'b0, 7'h00, 1'b0, "DMA read of a CPU-Inhibit segment");
      arm();
      dma(7'h06, 8'h80, 1'b0, 16'h0680, 1'b0, 2'b11, 1'b0, 1'b0, 7'h00, 1'b0, "DMA write to a warning page");
      busack_viol(4, "/BUSACK grant, then the CPU writes read-only");
      busack_viol(1, "/BUSACK one-CLK grant, then the CPU writes read-only");
      if (div >= 2) one_low("High after one Low sample");
      hold("CPU suppress hold");
      isn("ISN/IOFF");
      sn_hold("SN");
      $display("  div %0d done", div);
    end

    if (fails == 0) $display("RESULT PASS  tb_mmu_dmasync  %0d checks", checks);
    else            $display("RESULT FAIL  tb_mmu_dmasync  %0d/%0d checks failed", fails, checks);
    $finish;
  end
endmodule
`default_nettype wire
