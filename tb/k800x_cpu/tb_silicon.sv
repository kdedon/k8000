// tb_silicon -- replays silicon vectors (K8000VEC 1 silicon) on a Z8001:
// programs captured on a physical Z8001, judged by the final state it
// dumped, where captured, and its bus trace and instruction clock count,
// where recorded.
//
// The board is the capture rig's: 8 KiB of RAM indexed by {SN0, AD[11:0]}
// (AD[15:12] and SN[6:1] alias), I/O ports 0x0100-0x010F as twelve 16-bit
// registers (standard I/O registers 0-5 at AD[3:1], special I/O 6-11),
// 0xFFFF for any other I/O read, no wait states.  The I/O registers persist
// from test to test, as on the rig.  The rig's instrumentation is copied
// too: the trace records every completed data-strobe cycle while the last
// first-word fetch was at an offset of 0x0200 or above (the gate is updated
// after the cycle is recorded); the instruction count is CLK rises while
// the gate is open.  A test ends at the data-strobe rise of the fetch of
// HALT (0x7A00).
//
// Run: make test-cpu-silicon; +vec=FILE, +limit=N (CLK rises per test),
// +verbose (one line per test).

module tb_silicon
  import z8000_zbus_pkg::*;
#(parameter bit SEGMENTED = 1'b1);
  logic clk = 1'b0;
  always #5 clk = ~clk;
  logic mclk = 1'b0;
  initial begin #0.5; forever #1 mclk = ~mclk; end
  logic clk_pq = 1'b0;
  always @(posedge mclk) clk_pq <= clk;
  wire  clk_rise = clk & ~clk_pq;
  wire  clk_fall = ~clk & clk_pq;

  logic        reset_n = 1'b0;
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
    .nmi_n(1'b1), .nvi_n(1'b1), .vi_n(1'b1), .segt_n(1'b1),
    .abort_n(1'b1), .mi_n(1'b1),
    .ad_out(ad_out), .ad_drive(ad_drive), .bus_drive(bus_drive), .sn(sn),
    .as_n(as_n), .ds_n(ds_n), .mreq_n(mreq_n),
    .r_w(r_w), .b_w(b_w), .n_s(n_s), .st(st),
    .busack_n(busack_n), .mo_n(mo_n)
  );

  // ---- the rig ---------------------------------------------------------------
  localparam int TMAX = 1024;
  logic [15:0] mem [0:4095];
  logic [15:0] base [0:4095];
  logic [15:0] ioreg [0:15];
  logic [15:0] ioseq [0:15][0:3];
  int          seq_n [0:15];
  int          seq_pos [0:15];

  logic [15:0] a_addr, c_addr, c_wdata;
  logic [3:0]  c_st;
  logic        c_sn, c_rw, c_bw, c_mreq;
  logic        as_q = 1'b1, ds_q = 1'b1;
  logic        running = 1'b0, halt_seen = 1'b0, gate = 1'b0;
  int unsigned n_icc;

  // the observed trace: addr, data, rw, bw, io, seg, st
  logic [15:0] ot_addr [0:TMAX-1];
  logic [15:0] ot_data [0:TMAX-1];
  logic [3:0]  ot_bits [0:TMAX-1];   // {seg, io, bw, rw}
  logic [3:0]  ot_st   [0:TMAX-1];
  int          n_ot;

  function automatic bit io_space(input logic [3:0] s);
    return s == ST_IO || s == ST_SPECIAL_IO;
  endfunction
  function automatic logic [3:0] io_index(input logic [15:0] a, input logic [3:0] s);
    return {1'b0, a[3:1]} + ((s == ST_SPECIAL_IO) ? 4'd6 : 4'd0);
  endfunction
  function automatic bit io_match(input logic [15:0] a, input logic [3:0] s);
    return io_space(s) && a[15:4] == 12'h010;
  endfunction

  logic [15:0] rdata;
  always_comb begin
    logic [3:0] ix;
    ix = io_index(c_addr, c_st);
    if (!c_mreq && !io_space(c_st))  rdata = mem[{c_sn, c_addr[11:1]}];
    else if (io_match(c_addr, c_st)) rdata = (seq_n[ix] != 0) ? ioseq[ix][(seq_pos[ix] >= seq_n[ix]) ? seq_n[ix] - 1 : seq_pos[ix]]
                                                              : ioreg[ix];
    else                             rdata = 16'hFFFF;
  end
  assign ad_in = rdata;

  // Sampled on the master clock's fall, half a master clock after the pins move.
  always @(negedge mclk) begin
    logic [3:0] ix;
    if (!as_n && ad_drive) a_addr <= ad_out;
    if (!as_q && as_n) begin
      c_addr <= a_addr;
      c_st   <= st;
      c_sn   <= sn[0];
      c_rw   <= r_w;
      c_bw   <= b_w;
    end
    if (!ds_n) begin
      c_wdata <= ad_out;
      c_mreq  <= mreq_n;
    end
    if (!ds_q && ds_n && running) begin
      ix = io_index(c_addr, c_st);
      if (gate && n_ot < TMAX) begin
        ot_addr[n_ot] <= c_addr;
        ot_data[n_ot] <= c_rw ? rdata : c_wdata;
        ot_bits[n_ot] <= {c_sn, io_space(c_st), c_bw, c_rw};
        ot_st[n_ot]   <= c_st;
      end
      if (gate) n_ot <= n_ot + 1;
      if (c_st == ST_INSTR_FETCH_FIRST) begin
        gate <= c_addr >= 16'h0200;
        if (c_rw && rdata == 16'h7A00) halt_seen <= 1'b1;
      end
      if (!c_rw && !c_mreq && !io_space(c_st)) begin
        if (!c_bw || !c_addr[0]) mem[{c_sn, c_addr[11:1]}][15:8] <= c_wdata[15:8];
        if (!c_bw ||  c_addr[0]) mem[{c_sn, c_addr[11:1]}][7:0]  <= c_wdata[7:0];
      end
      if (io_match(c_addr, c_st) && !c_rw && ix < 4'd12) begin
        if (!c_bw || !c_addr[0]) ioreg[ix][15:8] <= c_wdata[15:8];
        if (!c_bw ||  c_addr[0]) ioreg[ix][7:0]  <= c_wdata[7:0];
      end
      if (io_match(c_addr, c_st) && c_rw && seq_n[ix] != 0 && seq_pos[ix] < seq_n[ix])
        seq_pos[ix] <= seq_pos[ix] + 1;
    end
    as_q <= as_n;
    ds_q <= ds_n;
  end

  always @(posedge mclk)
    if (clk_rise && running && gate) n_icc <= n_icc + 1;

  // ---- the vectors -------------------------------------------------------------
  string vec, line, name, w0, w1;
  int fd, code, i, limit, n_test, n_pass, n_fail, n_end, n_bad, lineno, n_full, n_trace;
  int unsigned a, v, dump_regs, dump_fcw, exp_icc;
  bit verbose, in_test, have_icc, have_final;
  // expectations
  logic [15:0] x_reg [0:15];
  logic [15:0] x_regm [0:15];
  logic [15:0] x_fcw, x_fcwm;
  bit          have_fcw;
  logic [15:0] x_maddr [0:4095];
  logic [15:0] x_mval  [0:4095];
  int          n_xm;
  int          x_io [0:15];
  logic [15:0] x_iov [0:15];
  int          n_xio;
  logic [15:0] xt_addr [0:TMAX-1];
  logic [15:0] xt_data [0:TMAX-1];
  int          xt_f [0:TMAX-1][0:4];      // rw bw io seg st; -1 = not recorded
  int          n_xt;

  // Parsing stops at the first bad line; RESULT FAIL is its only result.
  bit    vec_bad;
  string tk [$];
  task automatic bad_line(input string why);
    if (!vec_bad) $display("RESULT FAIL  tb_silicon  %s:%0d: %s: %s", vec, lineno + 1, why, line);
    vec_bad = 1'b1;
  endtask

  function automatic void split(input string l);
    string t;
    tk.delete();
    t = "";
    for (int k = 0; k < l.len(); k++)
      if (l[k] == " " || l[k] == "\t" || l[k] == "\n" || l[k] == "\r") begin
        if (t.len() != 0) tk.push_back(t);
        t = "";
      end else t = {t, l[k]};
    if (t.len() != 0) tk.push_back(t);
  endfunction

  // 1 to n hex digits, nothing else (no x or z).
  function automatic bit hexok(input string t, input int n);
    if (t.len() < 1 || t.len() > n) return 1'b0;
    for (int k = 0; k < t.len(); k++)
      if (!((t[k] >= "0" && t[k] <= "9") || (t[k] >= "a" && t[k] <= "f") || (t[k] >= "A" && t[k] <= "F")))
        return 1'b0;
    return 1'b1;
  endfunction

  function automatic bit decok(input string t);
    if (t.len() < 1 || t.len() > 9) return 1'b0;
    for (int k = 0; k < t.len(); k++) if (t[k] < "0" || t[k] > "9") return 1'b0;
    return 1'b1;
  endfunction

  task automatic note(input string msg);
    if (n_bad < 8) $display("FAIL %s  %s", name, msg);
    n_bad++;
  endtask

  task automatic run_test();
    logic [15:0] got;
    string f;
    reset_n = 1'b0;
    running = 1'b0; halt_seen = 1'b0; gate = 1'b0; n_icc = 0; n_ot = 0;
    repeat (8) @(posedge clk);
    @(negedge clk);
    reset_n = 1'b1;
    running = 1'b1;
    for (int k = 0; k < limit && !halt_seen; k++) @(posedge clk);
    repeat (2) @(posedge mclk);
    running = 1'b0;
    reset_n = 1'b0;
    n_bad = 0;
    if (!halt_seen) note($sformatf("no HALT within %0d clocks", limit));
    if (dut.check_q || dut.u_execute.check_q || dut.u_sequencer.check_q || dut.u_bus.check_q)
      note("an RTL self-check fired");
    for (int r = 0; r < 16; r++) begin
      got = mem[(dump_regs[12:0] + 2 * r) >> 1];
      if (((got ^ x_reg[r]) & x_regm[r]) != 0)
        note($sformatf("R%0d want %04h got %04h", r, x_reg[r] & x_regm[r], got & x_regm[r]));
    end
    if (have_fcw) begin
      got = mem[dump_fcw[12:1]];
      if (((got ^ x_fcw) & x_fcwm) != 0)
        note($sformatf("FCW want %04h got %04h (mask %04h)", x_fcw, got & x_fcwm, x_fcwm));
    end
    for (int k = 0; k < n_xm; k++)
      if (mem[x_maddr[k][12:1]] != x_mval[k])
        note($sformatf("MEM %04h want %04h got %04h", x_maddr[k], x_mval[k], mem[x_maddr[k][12:1]]));
    for (int k = 0; k < n_xio; k++)
      if (ioreg[x_io[k]] != x_iov[k])
        note($sformatf("IO %0h want %04h got %04h", x_io[k], x_iov[k], ioreg[x_io[k]]));
    if (n_xt != 0) begin
      if (n_ot != n_xt) note($sformatf("trace length want %0d got %0d", n_xt, n_ot));
      if (n_xt > TMAX || n_ot > TMAX) note($sformatf("trace past %0d cycles not compared", TMAX));
      for (int k = 0; k < n_xt && k < n_ot && k < TMAX; k++) begin
        f = "";
        if (ot_addr[k] != xt_addr[k] || ot_data[k] != xt_data[k]
            || xt_f[k][0] != int'(ot_bits[k][0])
            || (xt_f[k][1] >= 0 && xt_f[k][1] != int'(ot_bits[k][1]))
            || xt_f[k][2] != int'(ot_bits[k][2])
            || (xt_f[k][3] >= 0 && xt_f[k][3] != int'(ot_bits[k][3]))
            || (xt_f[k][4] >= 0 && xt_f[k][4] != int'(ot_st[k]))) begin
          note($sformatf("trace #%0d want %04h %04h rw=%0d bw=%0d io=%0d seg=%0d st=%0d got %04h %04h rw=%0d bw=%0d io=%0d seg=%0d st=%0d",
                         k, xt_addr[k], xt_data[k], xt_f[k][0], xt_f[k][1], xt_f[k][2], xt_f[k][3], xt_f[k][4],
                         ot_addr[k], ot_data[k], ot_bits[k][0], ot_bits[k][1], ot_bits[k][2], ot_bits[k][3], ot_st[k]));
          break;
        end
      end
    end
    if (have_icc && n_icc != exp_icc) note($sformatf("ICC want %0d got %0d", exp_icc, n_icc));
    if (!have_final && n_xt == 0) note("nothing compared");
    n_test++;
    if (have_final) n_full++;
    else if (n_xt != 0) n_trace++;
    if (n_bad == 0) begin n_pass++; if (verbose) $display("PASS %s", name); end
    else n_fail++;
  endtask

  initial begin
    for (i = 0; i < 16; i++) begin
      ioreg[i] = 16'h0000; seq_n[i] = 0; seq_pos[i] = 0;
      for (int j = 0; j < 4; j++) ioseq[i][j] = 16'h0000;
    end
    for (i = 0; i < 4096; i++) begin base[i] = 16'h0000; mem[i] = 16'h0000; end
    c_addr = 16'h0; c_st = 4'h0; c_sn = 1'b0; c_rw = 1'b1; c_bw = 1'b0; c_mreq = 1'b1;
    a_addr = 16'h0; c_wdata = 16'h0; n_icc = 0; n_ot = 0;
    n_test = 0; n_pass = 0; n_fail = 0; n_full = 0; n_trace = 0; n_end = -1; in_test = 0; lineno = 0;
    dump_regs = 0; dump_fcw = 0; vec_bad = 1'b0; fd = 0;
    if (!$value$plusargs("limit=%d", limit)) limit = 200000;
    verbose = $test$plusargs("verbose");
    if (!$value$plusargs("vec=%s", vec)) begin $display("RESULT FAIL  tb_silicon  no +vec"); vec_bad = 1'b1; end
    else begin
      fd = $fopen(vec, "r");
      if (fd == 0) begin $display("RESULT FAIL  tb_silicon  cannot open %s", vec); vec_bad = 1'b1; end
      else begin
        code = $fgets(line, fd);
        if (line != "K8000VEC 1 silicon\n") begin
          $display("RESULT FAIL  tb_silicon  %s: not a silicon vector", vec); vec_bad = 1'b1;
        end
      end
    end
    while (!vec_bad && !$feof(fd)) begin
      code = $fgets(line, fd);
      lineno++;
      if (code == 0) continue;
      split(line);
      if (tk.size() == 0) continue;
      w0 = tk[0];
      w1 = (tk.size() > 1) ? tk[1] : "";
      if (w0[0] == "#") continue;
      if (line[line.len() - 1] == "\n") line = line.substr(0, line.len() - 2);
      if (tk[0] == "variant") begin
        if (tk.size() != 2 || n_test != 0 || in_test) bad_line("malformed");
        else if (tk[1] != "Z8001") bad_line("not a Z8001 file");
      end else if (tk[0] == "dump") begin
        if (tk.size() != 3 || !hexok(tk[1], 4) || !hexok(tk[2], 4)) bad_line("malformed");
        else begin dump_regs = tk[1].atohex(); dump_fcw = tk[2].atohex(); end
      end else if (tk[0] == "test") begin
        if (tk.size() != 2 || in_test) bad_line("malformed");
        else begin
          name = tk[1];
          for (i = 0; i < 4096; i++) mem[i] = base[i];
          for (i = 0; i < 16; i++) begin
            seq_n[i] = 0; seq_pos[i] = 0; x_reg[i] = 16'h0; x_regm[i] = 16'h0;
          end
          n_xm = 0; n_xio = 0; n_xt = 0; have_fcw = 0; have_icc = 0; have_final = 0; in_test = 1;
        end
      end else if (tk[0] == "M") begin
        if (tk.size() != 3 || !hexok(tk[1], 4) || !hexok(tk[2], 4)) bad_line("malformed");
        else begin
          a = tk[1].atohex(); v = tk[2].atohex();
          if (a >= 32'h2000 || a[0]) bad_line("address outside the RAM or odd");
          else if (in_test) mem[a[12:1]] = v[15:0];
          else if (n_test != 0) bad_line("base image after the first test");
          else base[a[12:1]] = v[15:0];
        end
      end else if (tk[0] == "P" || tk[0] == "Q") begin
        if (tk.size() != 3 || !hexok(tk[1], 1) || !hexok(tk[2], 4) || !in_test) bad_line("malformed");
        else begin
          a = tk[1].atohex(); v = tk[2].atohex();
          if (a >= 12) bad_line("no such I/O register");
          else if (tk[0] == "P") ioreg[a[3:0]] = v[15:0];
          else if (seq_n[a[3:0]] >= 4) bad_line("more than 4 scripted reads");
          else begin
            ioseq[a[3:0]][seq_n[a[3:0]]] = v[15:0];
            seq_n[a[3:0]] = seq_n[a[3:0]] + 1;
          end
        end
      end else if (tk[0] == "F") begin
        if (tk.size() < 3 || !in_test) bad_line("malformed");
        else if (tk[1] == "FCW") begin
          if (tk.size() != 4 || !hexok(tk[2], 4) || !hexok(tk[3], 4)) bad_line("malformed");
          else begin x_fcw = tk[2].atohex(); x_fcwm = tk[3].atohex(); have_fcw = 1; have_final = 1; end
        end else if (tk[1] == "MEM") begin
          if (tk.size() != 4 || !hexok(tk[2], 4) || !hexok(tk[3], 4)) bad_line("malformed");
          else begin
            a = tk[2].atohex();
            if (a >= 32'h2000 || a[0] || n_xm >= 4096) bad_line("address outside the RAM or odd");
            else begin x_maddr[n_xm] = a[15:0]; x_mval[n_xm] = tk[3].atohex(); n_xm++; have_final = 1; end
          end
        end else if (tk[1] == "IO") begin
          if (tk.size() != 4 || !hexok(tk[2], 1) || !hexok(tk[3], 4)) bad_line("malformed");
          else begin
            a = tk[2].atohex();
            if (a >= 12 || n_xio >= 16) bad_line("no such I/O register");
            else begin x_io[n_xio] = a; x_iov[n_xio] = tk[3].atohex(); n_xio++; have_final = 1; end
          end
        end else if (tk[1] == "ICC") begin
          if (tk.size() != 3 || !decok(tk[2])) bad_line("malformed");
          else begin exp_icc = tk[2].atoi(); have_icc = 1; end
        end else if (w1.len() >= 2 && w1[0] == "R" && decok(w1.substr(1, w1.len() - 1))) begin
          a = w1.substr(1, w1.len() - 1).atoi();
          if (a >= 16) bad_line("no such register");
          else if (tk.size() == 3 && tk[2] == "----") x_regm[a] = 16'h0000;
          else if (!hexok(tk[2], 4) || !(tk.size() == 3 || (tk.size() == 4 && hexok(tk[3], 4)))) bad_line("malformed");
          else begin
            x_reg[a]  = tk[2].atohex();
            x_regm[a] = (tk.size() == 4) ? tk[3].atohex() : 16'hFFFF;
            have_final = have_final || x_regm[a] != 16'h0000;
          end
        end else bad_line("unknown F field");
      end else if (tk[0] == "B") begin
        if (tk.size() != 8 || !in_test || !hexok(tk[1], 4) || !hexok(tk[2], 4)
            || !(tk[3] == "R" || tk[3] == "W") || !(tk[4] == "B" || tk[4] == "W" || tk[4] == "-")
            || !(tk[5] == "M" || tk[5] == "I") || !(tk[6] == "0" || tk[6] == "1" || tk[6] == "-")
            || !(tk[7] == "-" || hexok(tk[7], 1)))
          bad_line("malformed");
        else begin
          if (n_xt < TMAX) begin
            xt_addr[n_xt] = tk[1].atohex(); xt_data[n_xt] = tk[2].atohex();
            xt_f[n_xt][0] = (tk[3] == "R") ? 1 : 0;
            xt_f[n_xt][1] = (tk[4] == "-") ? -1 : (tk[4] == "B") ? 1 : 0;
            xt_f[n_xt][2] = (tk[5] == "I") ? 1 : 0;
            xt_f[n_xt][3] = (tk[6] == "-") ? -1 : (tk[6] == "1") ? 1 : 0;
            xt_f[n_xt][4] = (tk[7] == "-") ? -1 : tk[7].atohex();
          end
          n_xt++;
        end
      end else if (tk[0] == "E") begin
        if (tk.size() != 1 || !in_test) bad_line("malformed");
        else begin
          run_test();
          in_test = 0;
        end
      end else if (tk[0] == "END") begin
        if (tk.size() != 2 || !decok(tk[1]) || in_test) bad_line("malformed");
        else n_end = tk[1].atoi();
      end else bad_line("bad record");
    end
    if (fd != 0) $fclose(fd);
    if (vec_bad) ;
    else if (n_end != n_test)
      $display("RESULT FAIL  tb_silicon  %s: END says %0d tests, %0d run", vec, n_end, n_test);
    else if (n_fail != 0)
      $display("RESULT FAIL  tb_silicon  %s: %0d of %0d pass, %0d fail (%0d full, %0d trace-only)",
               vec, n_pass, n_test, n_fail, n_full, n_trace);
    else
      $display("RESULT PASS  tb_silicon  %s: %0d of %0d pass (%0d full, %0d trace-only)",
               vec, n_pass, n_test, n_full, n_trace);
    $finish;
  end
endmodule
