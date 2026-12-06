// tb_blk_irq -- interrupts against block instructions.
//
// A single block instruction is one instruction: a request is taken after
// it, pushing the next instruction's address, and it runs once. A repeat
// form is interruptible after each element, pushing its own address, and
// resumes to finish as if never interrupted. Jan83 TM PDF p.70 (6-11) and
// the LDI/LDIR pages, PDF pp.143-144.
//
// Each case drives /NVI, /VI or /NMI Low just after the fall of clock k
// (the block instruction's IF1 T1 is clock 0), k swept over the
// instruction and into the NOPs after it. The PSA entries all point at an
// IRET, whose FCW (as each entry's PC) masks VI and NVI; the request is
// withdrawn at its acknowledge. Each run must end as an uninterrupted one
// does: registers, flags, memory, OUT data, the I/O and memory write
// counts. Over
// the sweep each request must be taken at the first boundary after it:
// at k = 0 the first element's end on a repeat form, else the
// instruction's; never skipping one; one acknowledge clock per boundary;
// the same clocks from the last request taken at an element end to its
// acknowledge at every element end; and the last request taken after the
// block instruction is the one seen as its closing 4-clock internal
// cycle's third clock opens, k = clocks - 3. That clock is both T3 and
// the penultimate clock, so the readings of 9.4.6 and 9.6.1 agree here.
//
// Run: make test-blk-irq

module tb_blk_irq
  import z8000_zbus_pkg::*;
#(parameter bit SEGMENTED = 1'b0);
  logic clk = 1'b0;
  always #5 clk = ~clk;
  logic mclk = 1'b0;
  initial begin #0.5; forever #1 mclk = ~mclk; end
  logic clk_pq = 1'b0;
  always @(posedge mclk) clk_pq <= clk;
  wire  clk_rise = clk & ~clk_pq;
  wire  clk_fall = ~clk & clk_pq;

  logic        reset_n, nmi_n, nvi_n, vi_n;
  logic [15:0] ad_in;
  logic [15:0] ad_out;
  logic        ad_drive, bus_drive;
  logic [6:0]  sn;
  logic        as_n, ds_n, mreq_n, r_w, b_w, n_s;
  logic [3:0]  st;
  logic        busack_n, mo_n;

  z8000_cpu #(.SEGMENTED(SEGMENTED), .VMPU(1'b0)) dut (
    .clk(mclk), .clk_rise(clk_rise), .clk_fall(clk_fall), .reset_n(reset_n),
    .ad_in(ad_in), .stop_n(1'b1), .wait_n(1'b1), .busreq_n(1'b1),
    .nmi_n(nmi_n), .nvi_n(nvi_n), .vi_n(vi_n), .segt_n(1'b1),
    .abort_n(1'b1), .mi_n(1'b1),
    .ad_out(ad_out), .ad_drive(ad_drive), .bus_drive(bus_drive), .sn(sn),
    .as_n(as_n), .ds_n(ds_n), .mreq_n(mreq_n),
    .r_w(r_w), .b_w(b_w), .n_s(n_s), .st(st),
    .busack_n(busack_n), .mo_n(mo_n)
  );

  // Handler address, also each PSA entry's FCW: system, VI and NVI off.
  localparam logic [15:0] HND  = SEGMENTED ? 16'hC000 : 16'h4000;
  localparam logic [15:0] FCW  = SEGMENTED ? 16'hD800 : 16'h5800;   // VIE, NVIE
  localparam logic [15:0] PROG = 16'h0400;
  localparam logic [15:0] BLK  = PROG + 16'd44;   // after eleven LDs
  localparam int          NNOP = 6;
  localparam logic [15:0] FIN  = BLK + 16'd4 + 16'(2 * NNOP);   // JR $
  localparam logic [15:0] SRC  = 16'h1000, DST = 16'h1800, TBL = 16'h2000, STK = 16'h7000;
  localparam logic [15:0] SRCP = SRC + 16'h0020, DSTP = DST + 16'h0020;
  localparam logic [15:0] PORT = 16'h0011, PORT_DATA = 16'h5A5A;
  localparam int          N    = 6;               // count

  // Word memory; the segment is ignored.
  logic [15:0] mem [0:32767];
  logic [15:0] lat_addr;
  logic [3:0]  lat_st;
  logic        lat_rw, lat_bw;
  logic        as_q = 1'b1;
  logic        if1_now = 1'b0;   // an IF1 /AS fall in this clock, at if1_addr
  logic [15:0] if1_addr;
  wire         lat_io = lat_st == ST_IO || lat_st == ST_SPECIAL_IO;
  wire         lat_ack = lat_st == ST_NMI_ACK || lat_st == ST_NVI_ACK || lat_st == ST_VI_ACK;
  assign ad_in = lat_io ? PORT_DATA : lat_ack ? 16'h0000 : mem[lat_addr[15:1]];

  int unsigned n_io, n_mw, n_ack, n_out;
  logic [15:0] out_d [0:63];     // OUT data in order
  logic        out_got;
  logic [3:0]  ack_st;
  logic [15:0] r2_ack;
  logic        io_bad;   // an I/O cycle not at PORT
  logic        push_wait, pushed;
  logic [15:0] push_pc;
  logic        ack_now = 1'b0;   // an acknowledge /AS fall in this clock

  always @(negedge clk) begin
    if1_now <= 1'b0;
    ack_now <= 1'b0;
    if (as_q && !as_n && ad_drive) begin
      lat_addr <= ad_out;
      lat_st   <= st;
      lat_rw   <= r_w;
      lat_bw   <= b_w;
      if1_now  <= st == ST_INSTR_FETCH_FIRST;
      if1_addr <= ad_out;
      out_got = 1'b0;
      if (st == ST_IO || st == ST_SPECIAL_IO) begin
        n_io++;
        if (ad_out != PORT) io_bad = 1'b1;
      end
      if (st == ST_DATA_MEM && !r_w) n_mw++;
      if (st == ST_NMI_ACK || st == ST_NVI_ACK || st == ST_VI_ACK) begin
        ack_now   <= 1'b1;
        n_ack++;
        ack_st    = st;
        r2_ack    = dut.u_regfile.r[2];
        push_wait = 1'b1;
      end
    end
    if (!ds_n && !lat_rw && ad_drive && lat_io && !out_got) begin
      if (n_out < 64) out_d[n_out] = ad_out;
      n_out++;
      out_got = 1'b1;
    end
    // Memory writes, byte lanes as the address says. The first stack write
    // after an acknowledge is the PC offset.
    if (!ds_n && !lat_rw && ad_drive && !lat_io && !lat_ack) begin
      if (!lat_bw)            mem[lat_addr[15:1]]       = ad_out;
      else if (!lat_addr[0])  mem[lat_addr[15:1]][15:8] = ad_out[15:8];
      else                    mem[lat_addr[15:1]][7:0]  = ad_out[7:0];
      if (push_wait && lat_st == ST_STACK_MEM) begin
        push_pc   = ad_out;
        pushed    = 1'b1;
        push_wait = 1'b0;
      end
    end
    as_q <= as_n;
  end

  int unsigned failed = 0, passed = 0;

  // The uninterrupted run: registers, flags, SRC..TBL+0x100, OUT data, counts, and
  // clocks from the block instruction's IF1 to the next IF1.
  logic [15:0] ref_r [0:15];
  logic [15:0] ref_out [0:63];
  int unsigned ref_nout;
  logic [15:0] ref_fcw;
  logic [15:0] ref_mem [0:4223];
  int unsigned ref_io, ref_mw;
  int          ref_len;

  task automatic fail(input string name, input int k, input string why);
    failed++;
    $display("FAIL  %s k=%0d: %s", name, k, why);
  endtask

  // One run of `w0`,`w1` at BLK with R2 = N, R0 = `r0`, the destination
  // filled with byte `m` and the translate table mapping `m` to 77 (else
  // to 00, or to the complement with `tinv`). irq -1 is the reference
  // run; else request `irq` (0 NVI, 1 VI, 2 NMI) k clocks after the IF1
  // T1. ok: the run matched the reference; ack_at: its acknowledge clock.
  task automatic run(input string name, input logic [15:0] w0, w1, input logic [15:0] r0,
                     input logic [7:0] m, input bit tinv, input int irq, input int k,
                     output bit ok, output int ack_at);
    int i, t0, a, fin;
    bit bad;
    for (i = 0; i < 16384; i++) mem[i] = 16'h0000;
    for (i = 3; i < 512; i++) mem[i] = HND;
    mem[1] = FCW;
    if (SEGMENTED) begin mem[2] = 16'h0000; mem[3] = PROG; end
    else           mem[2] = PROG;
    for (i = 0; i < 128; i++) mem[(SRC >> 1) + i] = 16'h0102 + 16'(i) * 16'h0202;
    for (i = 0; i < 128; i++) mem[(DST >> 1) + i] = {m, m};
    for (i = 0; i < 128; i++) begin
      logic [7:0] b0, b1;
      b0 = 8'(2 * i); b1 = 8'(2 * i + 1);
      mem[(TBL >> 1) + i] = {b0 == m ? 8'h77 : tinv ? ~b0 : 8'h00, b1 == m ? 8'h77 : tinv ? ~b1 : 8'h00};
    end
    a = PROG >> 1;
    mem[a++] = 16'h2104; mem[a++] = SEGMENTED ? 16'h0000 : DSTP;  // LD R4
    mem[a++] = 16'h2105; mem[a++] = DSTP;                         // LD R5
    mem[a++] = 16'h2106; mem[a++] = SEGMENTED ? 16'h0000 : SRCP;  // LD R6
    mem[a++] = 16'h2107; mem[a++] = SRCP;                         // LD R7
    mem[a++] = 16'h210A; mem[a++] = SEGMENTED ? 16'h0000 : TBL;   // LD R10
    mem[a++] = 16'h210B; mem[a++] = TBL;                          // LD R11
    mem[a++] = 16'h2102; mem[a++] = 16'(N);                       // LD R2
    mem[a++] = 16'h2100; mem[a++] = r0;                           // LD R0
    mem[a++] = 16'h2108; mem[a++] = PORT;                         // LD R8
    mem[a++] = 16'h210E; mem[a++] = 16'h0000;                     // LD R14
    mem[a++] = 16'h210F; mem[a++] = STK;                          // LD R15
    mem[a++] = w0;
    mem[a++] = w1;
    for (i = 0; i < NNOP; i++) mem[a++] = 16'h8D07;               // NOP
    mem[a++] = 16'hE8FF;                                          // JR $
    mem[HND >> 1] = 16'h7B00;                                     // IRET
    n_io = 0; n_mw = 0; n_ack = 0; n_out = 0; out_got = 1'b0; r2_ack = 16'hDEAD;
    push_wait = 1'b0; pushed = 1'b0; push_pc = 16'h0000;
    ack_st = 4'h0; io_bad = 1'b0;
    nmi_n = 1'b1; nvi_n = 1'b1; vi_n = 1'b1;
    reset_n = 1'b0;
    repeat (4) @(posedge clk);
    reset_n = 1'b1;
    t0 = -1; fin = 0; ack_at = -1; ok = 1'b0;
    for (i = 0; i < 4000 && fin == 0; i++) begin
      @(negedge clk);
      #1;
      if (if1_now && if1_addr == BLK && t0 < 0) t0 = i;
      if (irq < 0 && if1_now && if1_addr == BLK + 16'd4 && t0 >= 0 && ref_len < 0) ref_len = i - t0;
      if (if1_now && if1_addr == FIN && t0 >= 0 && i - t0 > k) fin = 1;
      if (irq >= 0 && t0 >= 0 && i - t0 == k) begin
        if (irq == 0) nvi_n = 1'b0;
        else if (irq == 1) vi_n = 1'b0;
        else nmi_n = 1'b0;
      end
      if (ack_now) begin
        nvi_n = 1'b1; vi_n = 1'b1; nmi_n = 1'b1;
        if (ack_at < 0) ack_at = i - t0;
      end
    end
    if (irq < 0) begin
      for (i = 0; i < 16; i++) ref_r[i] = dut.u_regfile.r[i];
      for (i = 0; i < 64; i++) ref_out[i] = out_d[i];
      ref_nout = n_out;
      ref_fcw = dut.fcw;
      for (i = 0; i < 4224; i++) ref_mem[i] = mem[(SRC >> 1) + i];
      ref_io = n_io; ref_mw = n_mw;
      if (t0 < 0 || fin == 0 || n_ack != 0 || ref_len < 0) fail(name, -1, "reference run did not finish");
      else ok = 1'b1;
      return;
    end
    bad = 1'b0;
    for (i = 0; i < 16; i++) if (dut.u_regfile.r[i] != ref_r[i]) bad = 1'b1;
    if (n_out != ref_nout) bad = 1'b1;
    for (i = 0; i < 64 && i < n_out; i++) if (out_d[i] != ref_out[i]) bad = 1'b1;
    for (i = 0; i < 4224; i++) if (ref_mem[i] != mem[(SRC >> 1) + i]) bad = 1'b1;
    if (dut.check_q || dut.u_execute.check_q || dut.u_sequencer.check_q)
      fail(name, k, "DUT self-check fired");
    else if (t0 < 0 || fin == 0)
      fail(name, k, "did not reach the JR $");
    else if (n_ack != 1 || !pushed)
      fail(name, k, $sformatf("%0d acknowledges, PC pushed %0b", n_ack, pushed));
    else if (ack_st != (irq == 0 ? ST_NVI_ACK : irq == 1 ? ST_VI_ACK : ST_NMI_ACK))
      fail(name, k, $sformatf("acknowledge status %04b", ack_st));
    else if (io_bad)
      fail(name, k, "I/O cycle off the port");
    else if (bad || dut.fcw != ref_fcw)
      fail(name, k, $sformatf("final state differs from the uninterrupted run: R2 %04h R4 %04h R5 %04h R6 %04h R7 %04h FCW %04h (pushed %04h, R2 at acknowledge %04h)",
           dut.u_regfile.r[2], dut.u_regfile.r[4], dut.u_regfile.r[5], dut.u_regfile.r[6], dut.u_regfile.r[7],
           dut.fcw, push_pc, r2_ack));
    else if (n_io != ref_io || n_mw != ref_mw)
      fail(name, k, $sformatf("I/O cycles %0d (want %0d), memory writes %0d (want %0d)", n_io, ref_io, n_mw, ref_mw));
    else begin
      ok = 1'b1;
      passed++;
    end
  endtask

  // Sweep one form and request kind; rep: a repeat form.
  task automatic sweep(input string name, input logic [15:0] w0, w1, input bit rep,
                       input logic [15:0] r0, input logic [7:0] m, input bit tinv);
    int irq, k, kmax, el, key, prev, ack, done_el, lead_el, last_k, last_ack, gk;
    bit ok;
    string nm;
    ref_len = -1;
    run(name, w0, w1, r0, m, tinv, -1, 0, ok, ack);
    if (!ok) return;
    done_el = N - int'(ref_r[2]);   // elements the instruction runs
    kmax = ref_len + 8;             // into the first NOP's boundary
    for (irq = 0; irq < 3; irq++) begin
      nm = {name, irq == 0 ? " NVI" : irq == 1 ? " VI" : " NMI"};
      prev = -1; lead_el = -1; last_k = -1; last_ack = -1;
      for (k = 0; k <= kmax; k++) begin
        run(nm, w0, w1, r0, m, tinv, irq, k, ok, ack);
        if (!ok) return;
        // The boundary it was taken at: elements done, then instructions.
        if (rep && push_pc == BLK) begin
          el = N - int'(r2_ack);
          if (el < 1 || el >= done_el) begin
            fail(nm, k, $sformatf("own address pushed after %0d of %0d elements", el, done_el));
            return;
          end
          key = el;
        end else if (push_pc >= BLK + 16'd4 && push_pc < FIN && !push_pc[0] && r2_ack == ref_r[2]) begin
          key = done_el + int'(push_pc - BLK - 16'd4) / 2;
        end else begin
          fail(nm, k, $sformatf("pushed %04h, R2 at acknowledge %04h", push_pc, r2_ack));
          return;
        end
        if (k == 0 && key != (rep && done_el > 1 ? 1 : done_el)) begin
          fail(nm, k, $sformatf("taken at boundary %0d, not the first", key));
          return;
        end
        if (k > 0 && key != prev && key != prev + 1) begin
          fail(nm, k, $sformatf("boundary %0d skipped", prev + 1));
          return;
        end
        if (key == prev && ack != last_ack) begin
          fail(nm, k, $sformatf("acknowledge at clock %0d, earlier ones at this boundary %0d", ack, last_ack));
          return;
        end
        // A boundary closed: its last request's lead to the acknowledge.
        if (k > 0 && key != prev) begin
          gk = last_ack - last_k;
          if (prev < done_el) begin
            if (lead_el < 0) lead_el = gk;
            else if (gk != lead_el) begin
              fail(nm, k, $sformatf("element end %0d: last request %0d clocks before its acknowledge, %0d at the others", prev, gk, lead_el));
              return;
            end
          end else if (prev == done_el && last_k != ref_len - 3) begin
            fail(nm, k, $sformatf("last request taken after the instruction at k=%0d, want %0d (%0d clocks: the closing cycle's third clock)",
                                  last_k, ref_len - 3, ref_len));
            return;
          end
        end
        prev = key; last_k = k; last_ack = ack;
      end
      if (prev <= done_el) fail(nm, kmax, $sformatf("sweep ended at boundary %0d", prev));
    end
  endtask

  initial begin
    reset_n = 1'b0;
    nmi_n = 1'b1; nvi_n = 1'b1; vi_n = 1'b1;
    lat_addr = 16'h0000; lat_st = 4'h0; lat_rw = 1'b1; lat_bw = 1'b0;
    // Pointers: RR4/R5 the destination, RR6/R7 the source, RR10/R11 the
    // translate table; R8 the port; R2 the count; RH0 or R0 the compare
    // value; m the destination fill. Condition F, EQ or NE.
    sweep("INIB",       16'h3A80, 16'h0248, 0, 16'h0000, 8'hEE, 0);
    sweep("INDB",       16'h3A88, 16'h0248, 0, 16'h0000, 8'hEE, 0);
    sweep("INI",        16'h3B80, 16'h0248, 0, 16'h0000, 8'hEE, 0);
    sweep("SINIB",      16'h3A81, 16'h0248, 0, 16'h0000, 8'hEE, 0);
    sweep("OUTIB",      16'h3A62, 16'h0288, 0, 16'h0000, 8'hEE, 0);
    sweep("OUTDB",      16'h3A6A, 16'h0288, 0, 16'h0000, 8'hEE, 0);
    sweep("SOUTIB",     16'h3A63, 16'h0288, 0, 16'h0000, 8'hEE, 0);
    sweep("OUTI",       16'h3B62, 16'h0288, 0, 16'h0000, 8'hEE, 0);
    sweep("LDIB",       16'hBA61, 16'h0248, 0, 16'h0000, 8'hEE, 0);
    sweep("LDDB",       16'hBA69, 16'h0248, 0, 16'h0000, 8'hEE, 0);
    sweep("LDI",        16'hBB61, 16'h0248, 0, 16'h0000, 8'hEE, 0);
    sweep("CPIB F",     16'hBA60, 16'h0200, 0, 16'h0000, 8'hEE, 0);
    sweep("CPIB EQ",    16'hBA60, 16'h0206, 0, 16'h2121, 8'hEE, 0);
    sweep("CPDB EQ",    16'hBA68, 16'h0206, 0, 16'h2121, 8'hEE, 0);
    sweep("CPI EQ",     16'hBB60, 16'h0206, 0, 16'h2122, 8'hEE, 0);
    sweep("CPSIB EQ",   16'hBA62, 16'h0246, 0, 16'h0000, 8'h21, 0);
    sweep("CPSDB NE",   16'hBA6A, 16'h0246, 0, 16'h0000, 8'hEE, 0);
    sweep("CPSI",       16'hBB62, 16'h0246, 0, 16'h0000, 8'hEE, 0);
    sweep("TRIB",       16'hB860, 16'h02A0, 0, 16'h0000, 8'hEE, 1);
    sweep("TRDB",       16'hB868, 16'h02A0, 0, 16'h0000, 8'hEE, 1);
    sweep("TRTIB",      16'hB862, 16'h02A0, 0, 16'h0000, 8'h21, 0);
    sweep("TRTDB",      16'hB86A, 16'h02A0, 0, 16'h0000, 8'hEE, 0);

    sweep("INIRB",      16'h3A80, 16'h0240, 1, 16'h0000, 8'hEE, 0);
    sweep("INDRB",      16'h3A88, 16'h0240, 1, 16'h0000, 8'hEE, 0);
    sweep("INIR",       16'h3B80, 16'h0240, 1, 16'h0000, 8'hEE, 0);
    sweep("SINIRB",     16'h3A81, 16'h0240, 1, 16'h0000, 8'hEE, 0);
    sweep("OTIRB",      16'h3A62, 16'h0280, 1, 16'h0000, 8'hEE, 0);
    sweep("OTDRB",      16'h3A6A, 16'h0280, 1, 16'h0000, 8'hEE, 0);
    sweep("SOTIRB",     16'h3A63, 16'h0280, 1, 16'h0000, 8'hEE, 0);
    sweep("OTIR",       16'h3B62, 16'h0280, 1, 16'h0000, 8'hEE, 0);
    sweep("LDIRB",      16'hBA61, 16'h0240, 1, 16'h0000, 8'hEE, 0);
    sweep("LDDRB",      16'hBA69, 16'h0240, 1, 16'h0000, 8'hEE, 0);
    sweep("LDIR",       16'hBB61, 16'h0240, 1, 16'h0000, 8'hEE, 0);
    sweep("CPIRB F",    16'hBA64, 16'h0200, 1, 16'h2323, 8'hEE, 0);
    sweep("CPIRB EQ",   16'hBA64, 16'h0206, 1, 16'h2323, 8'hEE, 0);
    sweep("CPDRB EQ",   16'hBA6C, 16'h0206, 1, 16'h1F1F, 8'hEE, 0);
    sweep("CPIR EQ",    16'hBB64, 16'h0206, 1, 16'h2526, 8'hEE, 0);
    sweep("CPSIRB EQ",  16'hBA66, 16'h0246, 1, 16'h0000, 8'h23, 0);
    sweep("CPSIRB NE",  16'hBA66, 16'h0246, 1, 16'h0000, 8'hEE, 0);
    sweep("CPSDRB EQ",  16'hBA6E, 16'h0246, 1, 16'h0000, 8'h1F, 0);
    sweep("CPSIR NE",   16'hBB66, 16'h0246, 1, 16'h0000, 8'hEE, 0);
    sweep("TRIRB",      16'hB864, 16'h02A0, 1, 16'h0000, 8'hEE, 1);
    sweep("TRDRB",      16'hB86C, 16'h02A0, 1, 16'h0000, 8'hEE, 1);
    sweep("TRTIRB hit", 16'hB866, 16'h02AE, 1, 16'h0000, 8'h23, 0);
    sweep("TRTIRB no",  16'hB866, 16'h02AE, 1, 16'h0000, 8'hEE, 0);
    sweep("TRTDRB hit", 16'hB86E, 16'h02AE, 1, 16'h0000, 8'h1F, 0);

    if (failed == 0) $display("RESULT PASS  tb_blk_irq  %0d runs", passed);
    else             $display("RESULT FAIL  tb_blk_irq  %0d failures, %0d runs passed", failed, passed);
    $finish;
  end
endmodule
