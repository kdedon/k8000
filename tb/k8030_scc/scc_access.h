// scc_access.h -- THE HARNESS CONTRACT between tb_scc.cpp and the SCC RTL.
//
// tb_scc replays vectors that poke register state between records
// (`P <field> <hex>`: register state set without the pins) and always
// compares the final register inventory (`F <field> <hex>`). Field names
// are the vector's: chip-level bare, per-channel prefixed A_ / B_, arrays
// suffixed with the index.
//
// The harness reaches into the Verilated model through the table below
// (built with --public-flat-rw, so every signal is visible as
// rootp->z8030_scc__DOT__<hier>__DOT__<name>). If you rename or move any
// register, update THIS FILE in the same change -- nothing else in the
// harness knows the hierarchy. A field missing here makes vectors that
// poke it SKIP (and F records for it are reported as unknown).
//
//   z8030_scc: int_vector int_pending int_latch shift_right ius wr9
//     ip_cond ip_st0 ip_st1 ip_arm ip_clr (receive pokes settle the Rx IP bit)
//   u_cha / u_chb: wr[16] tx_buf tx_buf_empty tx_all_sent rx_fifo_data[3]
//     rx_fifo_err[3] rx_fifo_len rx_err_sticky rx_held rx_shift_err tx_underrun_eom
//     baud_counter brg_out brg_reload brg_sync rx_state rx_shift rx_bit_count rx_sub_count
//     rx_break txd_q tx_state tx_shift tx_bit_count tx_sub_count
//     tx_stop_bit tx_break tx_ip rx_int_next_char rx_int_forced rx_lock ext_ip dcd_latch
//     cts_latch dcd_sync1 cts_sync1 ext_latch_closed
//     break_latch underrun_latch prev_rtxc
//     prev_trxc trxc_out_lvl rts_hold sd_tx_sr sd_tx_n sd_tx_kind sd_tx_ones
//     sd_tx_crc sd_tx_pipe sd_hunt sd_rx_raw sd_rx_ones sd_in_frame sd_rx_hist
//     sd_rx_nb sd_rx_cnt sd_rx_chars sd_rx_crc sd_residue sd_tx_crc_on
//     sd_rx_pend sd_crc_on sd_strip_prev sd_sync_out lp_on lp_send lp_poll lp_bit
//     lp_conv lp_drain hunt_latch sync_pin
//     dp_on dp_search dp_brg dp_fm dp_cnt dp_adj dp_seen dp_next dp_miss_n
//     dp_miss1 dp_miss2 dp_clk dp_rx_in dp_rxo dp_txo tx_line tx_raw rx_prev
//     tbe_hold

#pragma once
#include <cstdint>
#include <string>
#include "Vz8030_scc.h"
#include "Vz8030_scc___024root.h"

struct SccAccess {
    Vz8030_scc* top;
    explicit SccAccess(Vz8030_scc* t) : top(t) {}

    // Generic accessor: returns false when the field name is unknown.
    // set==true writes v into the register, else reads it into v.
    bool access(const std::string& name, uint64_t& v, bool set) {
        auto* r = top->rootp;
#define FIELD(nm, ref)  if (name == nm) { if (set) (ref) = (decltype(ref))v; else v = (uint64_t)(ref); return true; }
        // -- chip level --
        FIELD("IntVector",  r->z8030_scc__DOT__int_vector)
        FIELD("IntPending", r->z8030_scc__DOT__int_pending)
        FIELD("IntLatch",   r->z8030_scc__DOT__int_latch)
        FIELD("ShiftRight", r->z8030_scc__DOT__shift_right)
        FIELD("IUSMask",    r->z8030_scc__DOT__ius)
        // WR2 and WR9 are chip registers, WR8 is the transmit buffer.
        FIELD("A_WR2", r->z8030_scc__DOT__int_vector)
        FIELD("B_WR2", r->z8030_scc__DOT__int_vector)
        FIELD("A_WR9", r->z8030_scc__DOT__wr9)
        FIELD("B_WR9", r->z8030_scc__DOT__wr9)
        FIELD("A_WR8", r->z8030_scc__DOT__u_cha__DOT__tx_buf)
        FIELD("B_WR8", r->z8030_scc__DOT__u_chb__DOT__tx_buf)
        // -- channels --
#define CHANNEL(P, H) \
        for (int i = 0; i < 16; i++) FIELD(std::string(P "WR") + std::to_string(i), r->H##wr[i]) \
        for (int i = 0; i < 3; i++) FIELD(std::string(P "RxFIFOData") + std::to_string(i), r->H##rx_fifo_data[i]) \
        for (int i = 0; i < 3; i++) FIELD(std::string(P "RxFIFOErr") + std::to_string(i), r->H##rx_fifo_err[i]) \
        FIELD(P "TxBuf",          r->H##tx_buf) \
        FIELD(P "TxBufEmpty",     r->H##tx_buf_empty) \
        FIELD(P "TxAllSent",      r->H##tx_all_sent) \
        FIELD(P "RxFIFOLen",      r->H##rx_fifo_len) \
        FIELD(P "RxErrSticky",    r->H##rx_err_sticky) \
        FIELD(P "RxHeld",         r->H##rx_held) \
        FIELD(P "RxShiftErr",     r->H##rx_shift_err) \
        FIELD(P "TxUnderrunEOM",  r->H##tx_underrun_eom) \
        FIELD(P "BaudCounter",    r->H##baud_counter) \
        FIELD(P "BrgOut",         r->H##brg_out) \
        FIELD(P "BrgReload",      r->H##brg_reload) \
        FIELD(P "BrgSync",        r->H##brg_sync) \
        FIELD(P "RxState",        r->H##rx_state) \
        FIELD(P "RxShift",        r->H##rx_shift) \
        FIELD(P "RxBitCount",     r->H##rx_bit_count) \
        FIELD(P "RxSubCount",     r->H##rx_sub_count) \
        FIELD(P "RxBreak",        r->H##rx_break) \
        FIELD(P "TxD",            r->H##txd_q) \
        FIELD(P "TxState",        r->H##tx_state) \
        FIELD(P "TxShift",        r->H##tx_shift) \
        FIELD(P "TxBitCount",     r->H##tx_bit_count) \
        FIELD(P "TxSubCount",     r->H##tx_sub_count) \
        FIELD(P "TxStopBit",      r->H##tx_stop_bit) \
        FIELD(P "TxBreak",        r->H##tx_break) \
        FIELD(P "TxIP",           r->H##tx_ip) \
        FIELD(P "RxIntNextChar",  r->H##rx_int_next_char) \
        FIELD(P "RxIntForced",    r->H##rx_int_forced) \
        FIELD(P "RxLocked",       r->H##rx_lock) \
        FIELD(P "ExtIP",          r->H##ext_ip) \
        FIELD(P "DcdLatch",       r->H##dcd_latch) \
        FIELD(P "CtsLatch",       r->H##cts_latch) \
        FIELD(P "DcdSync0",       r->H##dcd_sync1) \
        FIELD(P "DcdSync1",       r->H##dcd_sync1) \
        FIELD(P "CtsSync0",       r->H##cts_sync1) \
        FIELD(P "CtsSync1",       r->H##cts_sync1) \
        FIELD(P "ExtLatchClosed", r->H##ext_latch_closed) \
        FIELD(P "BreakLatch",     r->H##break_latch) \
        FIELD(P "UnderrunLatch",  r->H##underrun_latch) \
        FIELD(P "PrevRTxC",       r->H##prev_rtxc) \
        FIELD(P "PrevTRxC",       r->H##prev_trxc) \
        FIELD(P "TrxcOutLevel",   r->H##trxc_out_lvl) \
        FIELD(P "RtsHold",        r->H##rts_hold) \
        FIELD(P "SDLC_TxSR",      r->H##sd_tx_sr) \
        FIELD(P "SDLC_TxN",       r->H##sd_tx_n) \
        FIELD(P "SDLC_TxKind",    r->H##sd_tx_kind) \
        FIELD(P "SDLC_TxOnes",    r->H##sd_tx_ones) \
        FIELD(P "SDLC_TxCRC",     r->H##sd_tx_crc) \
        FIELD(P "SDLC_TxPipe",    r->H##sd_tx_pipe) \
        FIELD(P "SDLC_Hunt",      r->H##sd_hunt) \
        FIELD(P "SDLC_RxRaw",     r->H##sd_rx_raw) \
        FIELD(P "SDLC_RxOnes",    r->H##sd_rx_ones) \
        FIELD(P "SDLC_InFrame",   r->H##sd_in_frame) \
        FIELD(P "SDLC_RxHist",    r->H##sd_rx_hist) \
        FIELD(P "SDLC_RxNB",      r->H##sd_rx_nb) \
        FIELD(P "SDLC_RxCnt",     r->H##sd_rx_cnt) \
        FIELD(P "SDLC_RxChars",   r->H##sd_rx_chars) \
        FIELD(P "SDLC_RxCRC",     r->H##sd_rx_crc) \
        FIELD(P "SDLC_Residue",   r->H##sd_residue) \
        FIELD(P "SDLC_TxCRCOn",   r->H##sd_tx_crc_on) \
        FIELD(P "SDLC_RxPend",    r->H##sd_rx_pend) \
        FIELD(P "SDLC_CRCOn",     r->H##sd_crc_on) \
        FIELD(P "SDLC_StripPrev", r->H##sd_strip_prev) \
        FIELD(P "SDLC_SyncOut",   r->H##sd_sync_out) \
        FIELD(P "SDLC_LoopOn",    r->H##lp_on) \
        FIELD(P "SDLC_LoopSend",  r->H##lp_send) \
        FIELD(P "SDLC_LoopPoll",  r->H##lp_poll) \
        FIELD(P "SDLC_LoopBit",   r->H##lp_bit) \
        FIELD(P "SDLC_LoopConv",  r->H##lp_conv) \
        FIELD(P "SDLC_LoopDrain", r->H##lp_drain) \
        FIELD(P "HuntLatch",      r->H##hunt_latch) \
        FIELD(P "SyncPin",        r->H##sync_pin) \
        FIELD(P "DPLL_On",             r->H##dp_on) \
        FIELD(P "DPLL_Search",         r->H##dp_search) \
        FIELD(P "DPLL_BRG",            r->H##dp_brg) \
        FIELD(P "DPLL_FM",             r->H##dp_fm) \
        FIELD(P "DPLL_Cnt",            r->H##dp_cnt) \
        FIELD(P "DPLL_Adj",            r->H##dp_adj) \
        FIELD(P "DPLL_Seen",           r->H##dp_seen) \
        FIELD(P "DPLL_Next",           r->H##dp_next) \
        FIELD(P "DPLL_MissN",          r->H##dp_miss_n) \
        FIELD(P "DPLL_Miss1",          r->H##dp_miss1) \
        FIELD(P "DPLL_Miss2",          r->H##dp_miss2) \
        FIELD(P "DPLL_Clk",            r->H##dp_clk) \
        FIELD(P "DPLL_RxIn",           r->H##dp_rx_in) \
        FIELD(P "DPLL_RxO",            r->H##dp_rxo) \
        FIELD(P "DPLL_TxO",            r->H##dp_txo) \
        FIELD(P "DPLL_TxLine",         r->H##tx_line) \
        FIELD(P "DPLL_TxRaw",          r->H##tx_raw) \
        FIELD(P "DPLL_RxPrev",         r->H##rx_prev) \
        FIELD(P "TBEHold",             r->H##tbe_hold)
        CHANNEL("A_", z8030_scc__DOT__u_cha__DOT__)
        CHANNEL("B_", z8030_scc__DOT__u_chb__DOT__)
#undef CHANNEL
#undef FIELD
        return false;
    }
    // Vector fields with no state in the chip: neither poked nor compared.
    // WR0 is commands, RxD the pin, the others bookkeeping.
    bool vectorOnly(const std::string& name) const {
        static const char* const f[] = {"WR0", "RxD", "RxStopBit", "PendingWR0", "PendingWR0Cmd", "DPLL_RxBit"};
        if (name.size() < 2 || (name[0] != 'A' && name[0] != 'B') || name[1] != '_') return false;
        for (const char* n : f) if (name.compare(2, std::string::npos, n) == 0) return true;
        return false;
    }

    // A vector value in the RTL's form: the vector keeps IUS per source
    // code (RTL: per level) and the whole receive history (RTL: D31:D14).
    uint64_t canon(const std::string& name, uint64_t v) const {
        if (name == "IUSMask") {
            static const int level[8] = {1, 0, 2, 2, 4, 3, 5, 5};
            uint64_t l = 0;
            for (int i = 0; i < 8; i++) if (v >> i & 1) l |= 1ull << level[i];
            return l;
        }
        if (name.size() > 2 && name.compare(2, std::string::npos, "SDLC_RxHist") == 0) return v >> 14;
        if (name.size() > 2 && name.compare(2, std::string::npos, "SDLC_Residue") == 0) return v >> 1;
        return v;
    }
    bool poke(const std::string& name, uint64_t v)  { v = canon(name, v); return access(name, v, true); }
    bool peek(const std::string& name, uint64_t& v) { return access(name, v, false); }

    // Poked receive state has no /AS history: after the poke settles,
    // the channel's Rx IP bit counts as set by the /AS stages.
    void settlePoke(const std::string& name) {
        if (name.size() < 3 || (name[0] != 'A' && name[0] != 'B') || name[1] != '_') return;
        const std::string f = name.substr(2);
        auto* r = top->rootp;
        // A poked buffer state holds for the write side, /W//REQ and
        // /DTR//REQ too.
        if (f == "TxBufEmpty") {
            const uint8_t full = name[0] == 'A' ? !r->z8030_scc__DOT__u_cha__DOT__tx_buf_empty
                                                : !r->z8030_scc__DOT__u_chb__DOT__tx_buf_empty;
            auto st = [&](auto& v, auto& p, auto& d, auto& s) { v = full; p = full; d = full; if (full) s = 0; };
            if (name[0] == 'A')
                st(r->z8030_scc__DOT__u_cha__DOT__tx_buf_v, r->z8030_scc__DOT__u_cha__DOT__pin_full,
                   r->z8030_scc__DOT__u_cha__DOT__dtr_full, r->z8030_scc__DOT__u_cha__DOT__tx_all_sent);
            else
                st(r->z8030_scc__DOT__u_chb__DOT__tx_buf_v, r->z8030_scc__DOT__u_chb__DOT__pin_full,
                   r->z8030_scc__DOT__u_chb__DOT__dtr_full, r->z8030_scc__DOT__u_chb__DOT__tx_all_sent);
            return;
        }
        if (f != "RxFIFOLen" && f.compare(0, 10, "RxFIFOData") != 0 && f != "RxIntForced") return;
        const uint8_t bit = name[0] == 'A' ? 0x20 : 0x04;
        const uint8_t c = r->z8030_scc__DOT__ip_cond & bit;
        auto set = [&](auto& reg) { reg = (reg & ~bit) | c; };
        set(r->z8030_scc__DOT__ip_st0);
        set(r->z8030_scc__DOT__ip_st1);
        set(r->z8030_scc__DOT__ip_arm);
        r->z8030_scc__DOT__ip_clr &= (uint8_t)~bit;
    }
};
