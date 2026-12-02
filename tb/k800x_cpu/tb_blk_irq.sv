// tb_blk_irq -- interrupts against block instructions.
//
// A single block instruction (INIB, OUTIB, LDIB, CPIB) is one instruction:
// a request is taken after it, pushing the next instruction's address, and
// it runs once. A repeat form (LDIRB, INIRB) is interruptible after each
// element, pushing its own address, and resumes to finish its count. Jan83
// TM PDF p.70 (6-11) and the LDI/LDIR pages, PDF pp.143-144.
//
// Each case asserts /NVI, /VI or an /NMI edge k clocks after the block
// instruction's IF1 T1, k swept over the whole instruction and past it. A
// JR $ follows it, so a request after it pushes the same address. The PSA
// entries all point at an IRET, whose FCW (as each entry's PC) masks VI
// and NVI; the request is withdrawn at its acknowledge.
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
  localparam logic [15:0] BLK  = PROG + 16'd32;   // after eight LDs
  localparam logic [15:0] SRC  = 16'h1000, DST = 16'h1800, STK = 16'h7000;
  localparam logic [15:0] PORT = 16'h0011, PORT_DATA = 16'h5A5A;

  // Word memory; the segment is ignored.
  logic [15:0] mem [0:32767];
  logic [15:0] lat_addr;
  logic [3:0]  lat_st;
  logic        lat_rw, lat_bw;
  logic        as_q = 1'b1;
  logic        if1_now = 1'b0;
  wire         lat_io = lat_st == ST_IO || lat_st == ST_SPECIAL_IO;
  wire         lat_ack = lat_st == ST_NMI_ACK || lat_st == ST_NVI_ACK || lat_st == ST_VI_ACK;
  assign ad_in = lat_io ? PORT_DATA : lat_ack ? 16'h0000 : mem[lat_addr[15:1]];

  int unsigned n_io, n_src, n_ack, io_at_ack, src_at_ack;
  logic [3:0]  ack_st;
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
      if1_now  <= st == ST_INSTR_FETCH_FIRST && ad_out == BLK;
      if (st == ST_IO || st == ST_SPECIAL_IO) begin
        n_io++;
        if (ad_out != PORT) io_bad = 1'b1;
      end
      if (st == ST_DATA_MEM && r_w && ad_out >= SRC && ad_out < SRC + 16'h0100) n_src++;
      if (st == ST_NMI_ACK || st == ST_NVI_ACK || st == ST_VI_ACK) begin
        ack_now    <= 1'b1;
        n_ack++;
        ack_st     = st;
        io_at_ack  = n_io;
        src_at_ack = n_src;
        push_wait  = 1'b1;
      end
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

  task automatic fail(input string name, input int k, input string why);
    failed++;
    $display("FAIL  %s k=%0d: %s", name, k, why);
  endtask

  // One run: `w0`/`w1` at BLK with count `n`; request `irq` (0 NVI, 1 VI,
  // 2 NMI) k clocks after its IF1 T1. `io` counts I/O cycles as elements,
  // else source reads. A repeat form copies or reads all n.
  task automatic run(input string name, input logic [15:0] w0, w1, input int n,
                     input bit rep, input bit io, input int irq, input int k,
                     output bit early);
    int i, t0, a, el, el_ack;
    logic [15:0] r1;
    for (i = 0; i < 32768; i++) mem[i] = 16'h0000;
    for (i = 3; i < 512; i++) mem[i] = HND;
    mem[1] = FCW;
    if (SEGMENTED) begin mem[2] = 16'h0000; mem[3] = PROG; end
    else           mem[2] = PROG;
    for (i = 0; i < 128; i++) mem[(SRC >> 1) + i] = 16'h0102 + 16'(i) * 16'h0202;
    a = PROG >> 1;
    mem[a++] = 16'h2104; mem[a++] = SEGMENTED ? 16'h0000 : DST;   // LD R4
    mem[a++] = 16'h2105; mem[a++] = DST;                          // LD R5
    mem[a++] = 16'h2106; mem[a++] = SEGMENTED ? 16'h0000 : SRC;   // LD R6
    mem[a++] = 16'h2107; mem[a++] = SRC;                          // LD R7
    mem[a++] = 16'h2101; mem[a++] = 16'(n);                       // LD R1
    mem[a++] = 16'h2108; mem[a++] = PORT;                         // LD R8
    mem[a++] = 16'h210E; mem[a++] = 16'h0000;                     // LD R14
    mem[a++] = 16'h210F; mem[a++] = STK;                          // LD R15
    mem[a++] = w0;
    mem[a++] = w1;
    mem[a++] = 16'hE8FF;                                          // JR $
    mem[HND >> 1] = 16'h7B00;                                     // IRET
    n_io = 0; n_src = 0; n_ack = 0; io_at_ack = 0; src_at_ack = 0;
    push_wait = 1'b0; pushed = 1'b0; push_pc = 16'h0000;
    ack_st = 4'h0; io_bad = 1'b0;
    nmi_n = 1'b1; nvi_n = 1'b1; vi_n = 1'b1;
    reset_n = 1'b0;
    repeat (4) @(posedge clk);
    reset_n = 1'b1;
    t0 = -1;
    for (i = 0; i < 2000; i++) begin
      @(negedge clk);
      #1;
      if (if1_now && t0 < 0) t0 = i;
      if (t0 >= 0 && i - t0 == k) begin
        if (irq == 0) nvi_n = 1'b0;
        else if (irq == 1) vi_n = 1'b0;
        else nmi_n = 1'b0;
      end
      if (ack_now) begin nvi_n = 1'b1; vi_n = 1'b1; nmi_n = 1'b1; end
      if (t0 >= 0 && i - t0 > k + 300) break;
    end
    el     = io ? n_io : n_src;
    el_ack = io ? io_at_ack : src_at_ack;
    r1     = dut.u_regfile.r[1];
    early  = 1'b0;
    if (dut.check_q || dut.u_execute.check_q || dut.u_sequencer.check_q)
      fail(name, k, "DUT self-check fired");
    else if (t0 < 0)
      fail(name, k, "no IF1 at the block instruction");
    else if (n_ack != 1 || !pushed)
      fail(name, k, $sformatf("%0d acknowledges, PC pushed %0b", n_ack, pushed));
    else if (ack_st != (irq == 0 ? ST_NVI_ACK : irq == 1 ? ST_VI_ACK : ST_NMI_ACK))
      fail(name, k, $sformatf("acknowledge status %04b", ack_st));
    else if (io_bad)
      fail(name, k, "I/O cycle off the port");
    else if (el != (rep ? n : 1) || r1 != 16'(rep ? 0 : n - 1))
      fail(name, k, $sformatf("%0d elements, R1 %04h", el, r1));
    else if (push_pc != BLK + 16'd4 && !(rep && push_pc == BLK && el_ack < n))
      fail(name, k, $sformatf("pushed %04h with %0d elements done", push_pc, el_ack));
    else if (push_pc == BLK + 16'd4 && el_ack != (rep ? n : 1))
      fail(name, k, $sformatf("pushed %04h with %0d elements done", push_pc, el_ack));
    else if (rep && !io && !copied(n))
      fail(name, k, "destination differs from source");
    else begin
      passed++;
      early = push_pc == BLK;
    end
  endtask

  function automatic bit copied(input int n);
    int i;
    logic [7:0] s, d;
    for (i = 0; i < n; i++) begin
      s = i[0] ? mem[(SRC >> 1) + i / 2][7:0] : mem[(SRC >> 1) + i / 2][15:8];
      d = i[0] ? mem[(DST >> 1) + i / 2][7:0] : mem[(DST >> 1) + i / 2][15:8];
      if (s != d) return 1'b0;
    end
    return 1'b1;
  endfunction

  // Sweep k over 0..`kmax` for each request kind. A repeat form must be
  // interrupted mid-count at some k.
  task automatic sweep(input string name, input logic [15:0] w0, w1, input int n,
                       input bit rep, input bit io, input int kmax);
    int irq, k, mid;
    bit early;
    string kind;
    for (irq = 0; irq < 3; irq++) begin
      kind = irq == 0 ? "NVI" : irq == 1 ? "VI" : "NMI";
      mid = 0;
      for (k = 0; k <= kmax; k++) begin
        run({name, " ", kind}, w0, w1, n, rep, io, irq, k, early);
        if (early) mid++;
      end
      if (rep && mid == 0) fail({name, " ", kind}, kmax, "never interrupted mid-count");
    end
  endtask

  initial begin
    reset_n = 1'b0;
    nmi_n = 1'b1; nvi_n = 1'b1; vi_n = 1'b1;
    lat_addr = 16'h0000; lat_st = 4'h0; lat_rw = 1'b1; lat_bw = 1'b0;
    // Memory pointers: R4/RR4 the destination, R6/RR6 the source; R8 the
    // port; R1 the count. The memory pointer is in w0[7:4] for OUTIB, in
    // w1[7:4] for INIB, the port in the other. CPIB compares RH0, condition F.
    sweep("INIB",   16'h3A80, 16'h0148, 3, 1'b0, 1'b1, 40);
    sweep("OUTIB",  16'h3A62, 16'h0188, 3, 1'b0, 1'b1, 40);
    sweep("LDIB",   16'hBA61, 16'h0148, 3, 1'b0, 1'b0, 40);
    sweep("CPIB",   16'hBA60, 16'h0100, 3, 1'b0, 1'b0, 40);
    sweep("LDIRB",  16'hBA61, 16'h0140, 4, 1'b1, 1'b0, 70);
    sweep("INIRB",  16'h3A80, 16'h0140, 4, 1'b1, 1'b1, 70);

    if (failed == 0) $display("RESULT PASS  tb_blk_irq  %0d cases", passed);
    else             $display("RESULT FAIL  tb_blk_irq  %0d of %0d cases", failed, passed + failed);
    $finish;
  end
endmodule
