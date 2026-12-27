# k8030_scc (Z8030 SCC) -- tests

## Scope

RTL `rtl/k8030_scc/z8030_scc.sv` + `z8030_scc_channel.sv`; replay harness
`tb/k8030_scc/tb_scc.cpp` with `scc_access.h`; vectors
`vectors/k8030_scc/*.vec` (255 files from 168 tests); make fragment
`mk/k8030_scc.mk`.

Sources: z8030_scc.pdf (= 1985 data book pp.631-652); 1988 Z8000 Family
Data Book (Z8030/Z8530 spec, pp.253-288; "1988 DB"); Zilog SCC/ESCC User
Manual UM0109 ("UM", printed folios); Z8030 Technical Manual 00-2057-03
(1986).
UM has two editions here: older rows cite UM010902 by sequential page;
the copy on disk is UM010901-0601, cited as "UM010901 PDF p.N (printed
C-P)" with chapter-page folios.

## How to run

```
make lint-scc         # verilator -Wall on rtl/k8030_scc (zero suppressions)
make build-scc        # obj_dir/tb_scc/tb_scc
make test-scc         # replay every vector: PASS/FAIL/SKIP, shortest failing first
make ladder-scc       # every vector, shortest first, with status
make scc ONLY=TestPins_TX_8N1_x16 [VCD=1] [CONTEXT=20]   # one vector, full context
make test-scc-timing  # datasheet strobe bench (15 checks; docs/TIMING_TESTS.md)
make test-scc-iack    # two chips on one daisy chain, acknowledge (11 checks)
make test-scc-async-rx  # async receive from a fast or slow sender (14 checks)
```

### Vector format (`K8000VEC 1 scc`)

One file per test x chip instance: `<TestName>.<NNN>.vec`.

```
K8000VEC 1 scc
test TestPins_TX_8N1_x16 0     test name, chip instance index
base 0100                      informational
P A_WR5 68                     poke: a register set outside the pins
T 2A7F00 00 03F00 00           one pin sample
...
F IntVector A0                 final register inventory (every field)
F TICKS 1234                   number of T records, informational
F POKES 0                      number of P records (0 = pure pin vector)
END
```

`X unsupported <reason>` before the first `T` means SKIP; no file has one.
Some hand-built vectors list only part of the register inventory in `F`;
only listed fields are compared.

`T <in:6hex> <in_AD:2hex> <out:5hex or 6hex> <out_AD:2hex>`

* `in` (bit 21 = MSB): `PCLK AS_n DS_n R_W CS0_n CS1 INTACK_n IEI RxD_A
  RxD_B CTS_n_A CTS_n_B DCD_n_A DCD_n_B TRxCIn_A TRxCIn_B TxCIn_A TxCIn_B
  RxCIn_A RxCIn_B SYNCIn_A SYNCIn_B` (TxCIn has no chip pin and is
  ignored; RxCIn is /RTxC)
* `out` (bit 20 = MSB): `WREQOut_A WREQOut_B WREQDrive_A WREQDrive_B
  ADDrive INT_n IEO TxD_A TxD_B RTS_n_A RTS_n_B DTR_n_A DTR_n_B TRxCOut_A
  TRxCOut_B TRxCDrive_A TRxCDrive_B SYNCOut_A SYNCOut_B SYNCDrive_A
  SYNCDrive_B`; a 5-digit field has the /W//REQ bits 0 (floating)
* `out_AD` `XX`: AD driven (ADDrive still compared), its value undefined
  and not compared

Pokes and final state use register-inventory names: chip-level bare
(`IntVector IntPending ShiftRight IUSMask`), per channel `A_`/`B_`, arrays
suffixed with the index (`A_WR5`, `B_RxFIFOData2`). `scc_access.h` maps
every name to an RTL register or marks it vector-only; an unknown name SKIPs the vector (poke) or
fails it (F). Inventory `TxD` is the TxD output register. A poke of
receive state (`RxFIFOLen`, `RxFIFOData`, `RxIntForced`) has no /AS
history: the harness sets that channel's Rx IP stages to the condition the
poke leaves.

### Clocking

Each record has two time bases:

* every record: strobe edges (/AS, /DS, /INTACK against the previous
  record; AD, CS0 and INTACK transparent while /AS is Low and frozen at the
  /AS rise; R/W and CS1 taken at the /DS fall; AD and IEI at the /DS fall),
  the /AS+/DS reset, the /AS-rise copy of the interrupt request onto the
  /INT latch (ledger row 9), and the combinational outputs (INT_n, IEO, AD
  float on /DS High);
* PCLK rise: bus-cycle service (read mux, write, acknowledge vector),
  sampling RxD/DCD/CTS/RTxC/TRxC/SYNC, and the BRG, transmitter, receiver,
  WR0 commands and ext/status.

Replay: **one `T` record = one posedge of the master clock `clk`, then
N-1 more with the inputs held** (N cycles through `--mclk P` /
`K8000_MCLK`, default `1,2,1,3`). The clock pins are one-master-clock edge
pulses from the board divider: `pclk_rise/pclk_fall`, `rxc_rise/rxc_fall`,
`trxc_rise/trxc_fall` ([1:0] per channel), fired on the first master clock
after the record that changed the level. /RTxC and /TRxC rebuild their
level per channel and are sampled only at PCLK rises against the level at
the previous one, so an edge between PCLK rises is seen at the next.
Strobe edges are `<x>_q & ~<x>_n` (registered previous level vs the live
input), so a strobe transition in the same record as a PCLK rise is
serviced in that record, strobe part first. Pokes are applied between
records.

The Z8030 has no reset pin and the RTL no reset port. tb_scc idles two
PCLKs, holds /AS and /DS Low across three PCLK rises, then idles six: the
hardware-reset state, which is also the RTL's power-up state.

### What is compared

| pin group | rule |
|---|---|
| ADDrive, INT_n, IEO, TxD, RTS_n, DTR_n, TRxCDrive, SYNCDrive, WREQDrive (A/B) | every record |
| AD | only while both sides drive it and `out_AD` is not `XX`; a drive mismatch is reported as ADDrive |
| TRxCOut (A/B) | only while TRxCDrive |
| SYNCOut (A/B) | only while SYNCDrive |
| WREQOut (A/B) | only while WREQDrive |
| register inventory | `F` records after the last `T` (`TICKS`/`POKES` informational); IUSMask per priority level, SDLC_RxHist D31:D14 and SDLC_Residue D3:D1 only; WR0, RxD, RxStopBit, PendingWR0, PendingWR0Cmd and DPLL_RxBit have no RTL state and are neither poked nor compared; WR2 and WR9 read the chip's register, WR8 the transmit buffer |

### Hand-written vectors

No generator makes the vectors below, an exception to docs/VECTOR_FORMAT.md.
Each was written by a throwaway Python script with expectations worked out
by hand from the cited pages, then confirmed against the RTL. Each new
vector, except the controls named, fails on the RTL before its change.

* Tx Underrun/EOM reset needs Tx Enable (ledger row 25):
  TestPins_ResetEOMNeedsTxEnable, TestPins_ResetEOMNeedsTxEnableAsync;
  TestPins_ResetEOMWithTxEnable is a control. The first two clear WR15
  before the command, so the interrupt TM p.7-2 adds for it (not built)
  cannot arise.
* Disabling the transmitter sets Tx Underrun/EOM (row 26):
  TestPins_TxDisableSetsEOM; TestPins_TxDisableEOMAlreadySet is a control.
  Expectations edited by script to TM PDF p.94 (printed 7-19): the RR0
  read at tick 2248 of TestSDLCTxDisableInData (90 to D0) and its final
  A_TxUnderrunEOM and A_UnderrunLatch (0 to 1); the final A_TxUnderrunEOM
  of TestSDLCLoopTxDisable (0 to 1).
* Send Abort outside SDLC (row 27): TestPins_SendAbortAsync.
* Zero Count (row 28): TestPins_ZeroCount; TestPins_ZeroCountIEOff is a
  control. Expectations edited by script to TM PDF p.69 and p.95 (printed
  6-4, 7-20): in TestPins_ReadRegisterImages the RR0 and RR4 reads of both
  channels after WR15 = FF, 44 to 46.
* RR0 D4 polarity in External Sync (row 29), no new vector. Stimulus
  changed by script: the bench idles /SYNC High (inactive) and every vector
  holds it High, except TestSyncRxExternal, where /SYNC A stays Low and
  /SYNC B is High until its fall; final SyncPin fields follow.
  Expectations edited by script to TM PDF p.94 (printed 7-19): in
  TestSyncRxExternal two RR0 reads of B (54 to 44 with /SYNC High, 44 to
  54 with it Low) and the final B_HuntLatch (0 to 1).
* /SYNC input in async (row 30): TestPins_SyncInputAsync. Expectations
  edited by script to TM PDF p.42 and p.94 (printed 4-7, 7-19): the final
  A_HuntLatch of ten async vectors whose latch closes with /SYNC High,
  1 to 0; in TestSyncRxExternal, whose /SYNC A falls at the first record
  while A is still async, the final A_ExtIP and A_ExtLatchClosed, 0 to 1.
* Parity in SDLC (row 31): TestPins_SDLCParityRx, TestPins_SDLCParityTx.
* Sync-mode loop (row 32): TestPins_SyncLoopX21.
* Ext/status re-close at Reset Ext/Status (row 35):
  TestPins_ExtStatusReclose.
* /DTR//REQ request (row 33): TestPins_DTRReqAsync, TestPins_DTRReqSyncCRC,
  TestPins_DTRReqIdleWrite.
* /W//REQ (row 34): TestPins_WReqTxRequest, TestPins_WReqRxRequest, TestPins_WReqWaitTx, TestPins_WReqWaitRx, TestPins_WReqTxSyncCRC, TestPins_WReqTxShortDS.
  TestPins_WReqWaitRx drives AD through the held read (TM PDF p.27), the
  value XX until the service. TestPins_WReqRxRequestLongDS (Fig 4-9 counted
  from the /DS rise, /DS Low six PCLKs), TestPins_WReqRxRequestDSHigh
  (the /DS rise in a record with PCLK held High), TestPins_WReqWaitRxLoadAtDS (the
  /DS fall one master clock after the FIFO load: no Wait).
* /SYNC output delay TdRXC(SY) (row 36), no new vector. Expectations
  edited by script to UM010901 PDF p.87 Fig 4-7 and DS PDF p.21 (printed
  4-12, 651): the /SYNC output bits of TestSyncPinOutput,
  TestDPLLManchester, TestPins_SyncLoopX21, TestSyncBisync12NoLoadInhibit,
  TestSyncLoopbackCRC (2), TestSyncParity, TestSyncRxBisyncHunt (2),
  TestSyncRxCRCEnableDelay (2) and TestSyncWriteOnReceiveEdge.001; each
  Low pulse moves four PCLKs later.
* /TRxC direction and source 00, RR10 D7:D6 in NRZI (row 38):
  TestPins_TRxCDirection, TestPins_RR10MissNRZI.
* TBE and Tx IP around the CRC (row 39): TestPins_SDLCTxTBEAroundCRC,
  TestPins_SyncTxTBEAroundCRC, TestPins_SDLCTxTBEAroundAbort,
  TestPins_SDLCTxIPNoResetAroundCRC.
* Tx Underrun/EOM at the CRC or abort load (row 49):
  TestPins_SDLCTxIPNoResetAroundCRC, TestPins_SDLCTxTBEAroundAbort,
  TestPins_SyncTxTBEAroundCRC, TestSyncTxUnderrunNoCRC,
  TestPins_SDLCTxEOMNoCRC.
* Data written during the CRC (row 40): TestPins_SDLCTxWriteDuringCRC,
  TestPins_SyncTxWriteDuringCRC.
* Five or less bits per character (row 41): TestPins_TxFiveOrLessAsync,
  TestPins_TxFiveOrLessAsyncParity, TestPins_SDLCTxFiveOrLess.
* Transmit clock pin edge (row 42): TestG81_8_ClockMuxRouting.001 and the
  pin-clocked transmit vectors, TxD on the pin's fall.
* /TRxC echo inverted (row 43): TestPins_TRxCOutBRG, TestPins_TRxCEchoBRGOff
  and the vectors that echo the BRG or the DPLL receive output.
* RR1 status with the FIFO empty (row 44): TestPins_SDLCRR1HeldAfterCRCError,
  TestPins_BSyncRR1CRCHeld, TestPins_RR1EOFResetOutsideSDLC (End of Frame
  outside SDLC, after a mode change), TestPins_SDLCRR1NextFrameUpdates.
* Receiver on the BRG fall (row 45): TestPins_AsyncRxOnBRGFall.
* Async start bit recheck (row 46): TestPins_AsyncStartGlitchHalfBit.
* Receive load at S+8/S+9 (row 15): 40 vectors re-derived from the
  reference receive model with the load rule; stimulus edits (RxD shifts,
  bus moves for read margin of at least 2 PCLK, TestPins_SDLCParityRx's
  bus program 4 records later, TestPins_WReqWaitRx's /DS lengthened)
  listed in the commit. Page-undefined internal final fields dropped.
* IP bits at the /AS stages (rows 9, 15): TestPins_ExtStatusDCDPulse
  (a /DCD pulse between two /AS rises). 28 interrupt vectors re-derived
  from the reference model with the /AS rule; bus programs given idle /AS
  pulses where a service would precede /INT, listed in the commit.
  IP bits cleared only at /AS: TestPins_SyncInputAsync, TestPins_ZeroCount
  (now two /INT windows) and TestTickPinsRXInterruptUnderALConfig
  re-derived.
* Error Reset with an unheld exit character (row 47):
  TestPins_SDLCErrorResetUnlockedHead, TestPins_AsyncErrorResetUnlockedParity,
  TestPins_SDLCErrorResetLosesSpecial.
* /SYNC as an output in SDLC (row 37): TestPins_SyncCrystalOption, a
  copy of TestSyncPinOutput with WR11 D7 set on B (/SYNC B not driven).
  Expectations edited by script to UM010901 PDF p.18 and p.98, TM PDF p.14
  and p.59 (printed 1-7, 4-23, 1-5, 5-10): the /SYNC drive and output
  bits, and the final SDLC_SyncOut fields, of the 55 vectors that select
  SDLC.

## What is covered

255 files from 168 tests, all PASS. 202 are pure pin vectors (`F POKES
0`); 53 set the chip up by poke, then run on the pins (TestTickPinsStartBitIsAFullBitWide
alone is 40, one per phase offset).

| area | vectors |
|---|---|
| bus interface | TestTickPinsCSGatesBus, TestTickPinsReadRR0, TestTickPinsDirectWrite, TestTickPinsOneAccessPerAS, TestTickPinsRWAndCS1AtDSFall, TestPins_ReadFloatsAtDSRise, TestPins_CSGatesBothHalves, TestPins_AddressLatchedAtASRise, TestPins_ShiftRightAddressing, TestPins_StrayDSIgnored, TestPins_ReadRegisterImages |
| resets | TestPins_HardwareResetViaASDS, TestPins_HardwareResetStretchIgnoresAccess, TestPins_BriefASDSOverlapIsNotReset, TestPins_WR9Resets, TestPins_WR9HardwareResetKeepsShiftRight |
| interrupts and acknowledge | TestTickPinsINTOnRxAvailable, TestTickPinsINTACKVector, TestTickPinsIEIBlocksINTACK, TestINTACKVectorFloatsAtDSRise, TestG81_12_IEOIntackAndDLC, TestW2_19_NVFloatsADDuringINTACK (2), TestTickPinsRXInterruptUnderALConfig, TestPins_TxInterrupt, TestPins_RxInterruptINTACKAndIUS, TestPins_RxIntFirstCharOneShot, TestPins_RR3RxIPFollowsInterrupt (2), TestPins_AckTakesOnlyASLatchedRequest, TestPins_IEILowHoldsINT, TestPins_RR2BStatusAfterNVAck, TestPins_RR2BPollingMIEOff |
| ext/status, modem | TestPins_ExtStatusDCD, TestPins_ExtStatusDCDPulse, TestPins_Break, TestPins_AutoEnablesCTS, TestPins_AutoEnablesRTSHold, TestPins_SyncInputAsync, TestPins_DTRReqAsync, TestPins_DTRReqSyncCRC, TestPins_DTRReqIdleWrite, TestPins_DTRReqDSInPCLKLow, TestPins_WReqTxRequest, TestPins_WReqRxRequest, TestPins_WReqWaitTx, TestPins_WReqWaitRx, TestPins_WReqTxSyncCRC, TestPins_WReqTxShortDS, TestPins_WReqRxRequestDSHigh, TestPins_ExtStatusReclose |
| Local Loopback, Auto Echo | TestPins_LocalLoopbackAsync, TestPins_LocalLoopbackCTSInterrupt, TestPins_AutoEchoAsync, TestPins_AutoEchoDCDGates, TestPins_LoopbackAndEchoBoth |
| BRG and clock mux | TestPins_ZeroCount, TestPins_ZeroCountIEOff, TestPins_BRGTimeConstant (2), TestPins_BRGTimeConstantAtReload, TestPins_BRGChannelResetKeepsCount, TestPins_BRGHardwareResetLoadClock, TestPins_BRGRestartResumesCount, TestPins_BRGStartUp, TestPins_TRxCOutBRG, TestPins_TRxCEchoBRGOff, TestPins_TRxCDirection, TestG81_8_BRGSourceRTxC, TestG81_8_ClockMuxRouting (2) |
| Tx Underrun/EOM | TestPins_ResetEOMNeedsTxEnable, TestPins_ResetEOMNeedsTxEnableAsync, TestPins_ResetEOMWithTxEnable, TestPins_TxDisableSetsEOM, TestPins_TxDisableEOMAlreadySet, TestPins_SendAbortAsync, TestPins_ResetTxUnderrunClearsLatchedD6 |
| async transmit | TestTickPinsTXShiftsOut, TestTickPinsTXAdvancesSerialFSM, TestPins_TX_8N1_x16, TestPins_TX_7E2_x1_Underrun, TestPins_TX_BackToBack, TestPins_TxDisableCompletesCharacter, TestPins_SendBreak, TestPins_SendBreakAtBitCells, TestPins_OneAndAHalfStopBits (3), TestPins_TxFiveOrLessAsync, TestPins_TxFiveOrLessAsyncParity |
| async receive | TestTickPinsRXDelivers, TestTickPinsStartBitIsAFullBitWide (40), TestPins_RX_8N1_x16, TestPins_RX_FIFOOverrunLatchesAtTop, TestPins_RX_ParityAndFramingErrors, TestPins_RX_BreakLoadsOneNull, TestPins_RX_OneStopBitChecked, TestPins_RX_ShortCharFill, TestPins_RxAllCharsNoLock, TestPins_AsyncErrorResetUnlockedParity, TestPins_RxLockedFIFOOverruns, TestPins_RxSpecialLocksFIFO, TestPins_LoopbackTxToRx, TestPins_AsyncRxOnBRGFall, TestPins_AsyncStartGlitchHalfBit |
| SDLC and SDLC Loop | TestSDLC* (49 files), TestPins_SDLCParityRx, TestPins_SDLCParityTx, TestPins_SDLCTxTBEAroundCRC, TestPins_SDLCTxTBEAroundAbort, TestPins_SDLCTxIPNoResetAroundCRC, TestPins_SDLCTxEOMNoCRC, TestPins_SDLCTxWriteDuringCRC, TestPins_SDLCTxFiveOrLess, TestPins_SDLCRR1HeldAfterCRCError, TestPins_SDLCRR1NextFrameUpdates, TestPins_RR1EOFResetOutsideSDLC, TestPins_SDLCErrorResetUnlockedHead, TestPins_SDLCErrorResetLosesSpecial |
| monosync, bisync, external sync | TestSync* (22 files), TestPins_SyncLoopX21, TestPins_SyncCrystalOption, TestPins_SyncTxTBEAroundCRC, TestPins_SyncTxWriteDuringCRC, TestPins_BSyncRR1CRCHeld |
| DPLL, NRZI, FM | TestDPLL*, TestEncode* (16 files), TestPins_RR10MissNRZI |

### Ladder (suggested order, shortest first)

1. TestTickPinsINTOnRxAvailable: `int_latch <= int_pending & iei` at the
   /AS rise, `int_n = ~int_latch`.
2. TestG81_12_IEOIntackAndDLC, TestW2_19_*: IEO, acknowledge with NV (no
   AD drive), IUS.
3. TestTickPinsReadRR0, TestPins_ReadFloatsAtDSRise,
   TestPins_AddressLatchedAtASRise, TestTickPinsRWAndCS1AtDSFall: strobe
   capture, decode at the /AS rise, RR0 read, AD float on /DS High.
4. TestTickPinsCSGatesBus, TestPins_CSGatesBothHalves,
   TestTickPinsDirectWrite, TestTickPinsOneAccessPerAS,
   TestPins_StrayDSIgnored: CS0/CS1 gate, write core, one access per /AS.
5. TestPins_HardwareResetViaASDS, TestPins_BriefASDSOverlapIsNotReset,
   TestPins_WR9Resets, TestPins_WR9HardwareResetKeepsShiftRight: the UM
   reset table (row 7), RTS/DTR from WR5.
6. TestPins_ShiftRightAddressing: WR0B D1:0.
7. TestPins_TxInterrupt, TestTickPinsINTACKVector,
   TestINTACKVectorFloatsAtDSRise, TestPins_RxInterruptINTACKAndIUS,
   TestPins_AckTakesOnlyASLatchedRequest, TestPins_IEILowHoldsINT: Tx IP,
   RR3, vector modification, Reset Highest IUS, the acknowledge latch.
8. TestPins_ExtStatusDCD, TestPins_Break: one-PCLK sample (row 1),
   ext/status latch, WR15 gating.
9. Async transmit, BRG and the /RTS hold.
10. Async receive: midpoint sampling, glitch filter, 3-deep FIFO, error
    FIFO, sticky latch, special receive, one-shot.
11. TestG81_8_*: /RTxC and /TRxC as bit clock and BRG source.
12. TestPins_LoopbackTxToRx, then the WR14 test modes:
    TestPins_LocalLoopbackAsync, TestPins_LocalLoopbackCTSInterrupt,
    TestPins_AutoEchoAsync, TestPins_AutoEchoDCDGates,
    TestPins_LoopbackAndEchoBoth.
13. SDLC, byte sync, DPLL and encodings.

### Behaviour the vectors encode

1. **DCD/CTS take one PCLK sample**: a transition is seen one PCLK after
   the pin changes (row 1).
2. **Power-up = hardware reset with idle pins** (WR4 = 04, WR11 = 08,
   WR14 = 20, WR15 = F8, ...; DCD/CTS deasserted), so the first PCLK is not
   a modem transition.
3. **WR0 commands run in the PCLK step that services the /DS-fall
   write** (row 4).
4. **RR0 D7 Break/Abort follows the line** while the ext/status latch is
   open; with the reset WR15 = F8 the break transition itself closes the
   latch unless software wrote WR15 first.
5. **/INT moves only on /AS**: the request reaches the pin latch at an /AS
   rise and is released by the acknowledge /DS fall (row 9). A Z8001
   issues one /AS per transaction, so /INT lags by up to one bus cycle.

### Spec conformance ledger

Verdicts: SPEC = the source settles it and the vectors follow it;
INFERRED = read from the sources, unverified on silicon; OPEN = the
source is silent; the reading taken is stated.
OBSERVED = behaviour shown by original software on real hardware.

| # | item | source | verdict | behaviour / vectors |
|---|---|---|---|---|
| 1 | DCD/CTS synchroniser depth | z8030 p.633 pin descriptions (Schmitt, pulse detect); p.647 row 21 TwEXT 200 ns; 1988 DB p.280 row 10b TdEXT(INT) = 2..3 /AS units; TM PDF p.94 (printed 7-19) "Any transition" | SPEC; INFERRED (no stage inside the chip) | a transition closes the ext/status latches on the master clock it happens; /INT then follows the /AS stages (row 15). The system top's synchroniser is the only depth. TestPins_ExtStatusDCDPulse |
| 2 | Auto Enables with /CTS High | z8030 p.633 "a Low on the inputs enables the respective transmitters"; UM p.95/p.110 "/CTS High, the transmitter is disabled"; UM p.102, p.153 WR5 D3: a disabled transmitter completes the character in progress | SPEC | the TBR-to-TSR handoff and a character start wait for /CTS; TxD marks; a frame in progress completes; All Sent needs the TBR empty. TestPins_AutoEnablesCTS, TestPins_TxDisableCompletesCharacter |
| 3 | DCD/CTS state after reset | UM p.26-27 reset table: RR0 D3/D5 = X | SPEC | latches and sync at the pin level |
| 4 | WR0 command timing | z8030 p.645 recovery time 6 TcPC + 200 ns; UM p.28 | SPEC | runs in the PCLK step that services the write; no pin effect before the next access |
| 5 | /AS+/DS reset width | z8030 p.648 rows 37-39: no reset <= 30 ns, TwRES >= 250 ns; UM p.26: stretched 4-5 PCLK, accesses ignored | OPEN between 30 and 250 ns | TestPins_HardwareResetViaASDS holds the coincidence two PCLK and idles six before the next access; see row 17 |
| 6 | external clock pins | z8030 p.633 RTxC/TRxC; WR11 p.644 | SPEC | TestG81_8_* drive /RTxC and /TRxC |
| 7 | reset register values | UM p.26-27 reset table and bit text (WR15 p.173, WR14 D4 p.171, WR11 p.74/80, RR1 p.179) | SPEC | WR0 = 0, WR1 &= 24, WR3 &= FE, WR4 \|= 04, WR5 &= 61, WR10 (hardware 0 / channel &= 60), WR11 (hardware 08 / channel kept), WR14 (hardware 20 / channel D5 = 1, D4:2 = 0), WR15 = F8, WR9 D5:2 clear, D1:0 kept, WR2 kept, IUS clear, Shift Left; RR1 D3:1 = 011 in Async; WR9 D5:2 kept by a channel reset (TM PDF p.28 text over Fig 3-4). WR14 D4: the table prints 1, the bit text says reset to 0; 0 is taken. TestPins_HardwareResetViaASDS, TestPins_WR9Resets |
| 8 | address, CS0, INTACK latch | z8030 p.645 "latched by the rising edge of AS"; p.633; UM p.21 | SPEC | transparent while /AS is Low, frozen at the rise; decode at the rise. TestPins_AddressLatchedAtASRise |
| 9 | /INT timing | TM PDF p.26 (printed 3-1) "AS is used by the interrupt section to set the Interrupt Pending (IP) bits"; TM PDF p.38 (printed 4-3) no /INT during an acknowledge; UM p.21 "/INT ... goes inactive in response to the falling edge of /DS"; DS PDF p.21 (printed 651) rows 4, 8-10 in /AS units | SPEC; INFERRED (the third /AS rise) | IP bits change only at /AS rises (TM PDF p.27 "up-dated by AS"): each IP condition passes two /AS stages and the IP bit sets at the third /AS rise, /INT with it; the first /AS rise after the condition clears clears the bit and /INT; a clear between /AS rises restarts the stages; an /AS rise with /INTACK Low leaves /INT as it is; the acknowledge's /DS fall releases it. TestPins_ExtStatusDCD, TestPins_ExtStatusDCDPulse, TestPins_RxInterruptINTACKAndIUS, TestPins_AckTakesOnlyASLatchedRequest |
| 10 | IEO and /INTACK | z8030 p.633 "INTACK is latched by the rising edge of AS"; p.648 row 35 TdAS(IEO) | SPEC | IEO uses the /AS-latched INTACK and the /INT latch. TestG81_12_IEOIntackAndDLC |
| 11 | /RTS with Auto Enables | z8030 p.633 RTS: "When the RTS bit is reset in the Asynchronous mode and Auto Enable is on, the signal goes High after the transmitter is empty"; UM p.95, p.154 | SPEC | a 1-to-0 write of WR5 D1 in Async with Auto Enables holds /RTS Low until TSR and TBR are empty. A bit that was never set does not assert the pin. TestPins_AutoEnablesRTSHold |
| 12 | RR1 D0 All Sent | z8030 p.643 WR4 D3:2 = 00 sync modes; UM p.187 "always set in synchronous and SDLC modes" | SPEC | sync case is WR4 D3:2 = 00. TestPins_AutoEnablesCTS |
| 13 | acknowledge vector drive and float | z8030 p.646 Fig 14, p.648 rows 30-31 TdDSA(DR), row 23 TdDS(DRz); UM p.21 IUS set at the /DS fall if IEI High | SPEC | TestINTACKVectorFloatsAtDSRise, TestW2_19_NVFloatsADDuringINTACK |
| 14 | IEI/IEO settle | z8030 p.648 rows 32-35, note 5 | SPEC | settles between the /AS rise and the /DS fall; IEI sampled at the /DS fall |
| 15 | /INT latency vs spec minimum | 1988 DB p.280 row 10b TdEXT(INT) min 2 /AS units, TdRXC(INT) 8 TcPC + 2 /AS; DS PDF p.21 (printed 651) System Timing rows 1-2, 4 | SPEC; INFERRED (the third /AS rise) | the receive load, RR0 D0 and the Rx IP condition at S+8 async / S+9 sync (S+1 more on the BRG or DPLL), the receive /W//REQ at the next PCLK fall; the IP bit and /INT at the third /AS rise after the condition, (2, 3] /AS (rows 4, 8-10); /DCD, /CTS and /SYNC transitions counted as they happen (master clock: the model's resolution) |
| 16 | reset stretch (4-5 PCLK, accesses ignored) | UM p.26; TM PDF p.28 (printed 3-3) 3.1.5 | SPEC; INFERRED (the fifth PCLK rise ends it; a WR9 channel reset ignoring accesses chip-wide) | the /AS+/DS reset holds through four PCLK rises after the strobes rise, a WR9 reset through four after its landing; no register access is taken meanwhile. TestPins_HardwareResetStretchIgnoresAccess |
| 17 | /AS+/DS reset qualified by width | z8030 p.648 row 39 TwRES "AS and DS Coincident Low for Reset" >= 250 ns vs rows 37/38 "Delay for No Reset" (15-30 ns) | SPEC | reset after two PCLK rises with both strobes Low, so a bus turnaround overlap does not wipe the chip. The threshold is a choice: at 6 MHz PCLK, 250 ns spans one or two rises and 30 ns zero or one. Counting master clocks against 250 ns would separate the bands. TestPins_BriefASDSOverlapIsNotReset, tb_scc_timing [5], [6] |
| 18 | a /DS fall is a data strobe only after an /AS rise | z8030 p.645 read/write timing (address phase ends at the /AS rise, data phase from the /DS fall after it); rows 37/38 | SPEC | the /DS capture is gated on /AS High |
| 19 | R/W and CS1 | 1988 DB p.225 CS1 "must remain active throughout the transaction"; p.237; p.246 rows 5-6 TsCS1(DS)/ThCS1(DS), 9-11 TsRWR(DS)/ThRW(DS)/TsRWW(DS) | SPEC | taken at the /DS fall; an access needs CS1 High there. TestTickPinsRWAndCS1AtDSFall |
| 20 | one access per /AS | Technical Manual 3.1.2 ("the coincidence of CS1 HIGH and DS LOW latches the write data") reads as per /DS; 3.1.3 asks for "only one DS per acknowledge cycle" | INFERRED | the first /DS rise after an /AS spends the select; a further /DS without a new /AS does nothing. TestTickPinsOneAccessPerAS, TestPins_StrayDSIgnored |
| 21 | /INT needs IEI High; acknowledge takes only the /AS-latched request | UM 2.4.5.1, Technical Manual 4.2: /INT Low "only if ... no higher-priority interrupt is being serviced (IEI is High)"; UM: "no additional interrupt requests during an Interrupt Acknowledge cycle" | SPEC | `int_latch <= int_pending & iei` at the /AS rise; a request arising later waits for the next /AS. TestPins_IEILowHoldsINT, TestPins_AckTakesOnlyASLatchedRequest, `make test-scc-iack` |
| 22 | WR9 Force Hardware Reset and Shift Right/Left | UM p.160, p.21 | SPEC | WR9 keeps the Shift Right/Left bit; only the /AS+/DS reset forces Shift Left. TestPins_WR9HardwareResetKeepsShiftRight |
| 23 | Local Loopback (WR14 D4) | For: UM010901 PDF p.60 (printed 2-41) 2.6.1 and Fig 2-35; UM010901 PDF p.127 (printed 5-20) 5.2.17 D4; TM PDF p.73-74 (printed 6-8, 6-9) 6.8 and Fig 6-10. Against: the D3 text of UM010901 PDF p.127 (printed 5-20) 5.2.17 and TM PDF p.92 (printed 7-17) 7.1.15, "the TxD pin is connected to RxD as in Local Loopback mode"; 1988 DB PDF p.235 (printed 228), "TxD is RxD" | INFERRED (four texts and both figures against three texts) | transmitter to receiver with no delay, TxD keeps the transmitter, RxD only to the DPLL, /CTS and /DCD not enables; Send Break reaches the receiver (inferred). TestPins_LocalLoopbackAsync: the TestPins_LoopbackTxToRx stimulus without the wire, RxD Low for 600 records, Auto Enables on with both pins High; same pins and reads. TestPins_LocalLoopbackCTSInterrupt: a /CTS fall still raises the ext/status interrupt (/INT Low at the next /AS rise, RR0 64) |
| 24 | Auto Echo (WR14 D3), alone and with D4 | UM010901 PDF p.60 (printed 2-41) 2.6.2 and Fig 2-36; UM010901 PDF p.127 (printed 5-20) 5.2.17 D3; UM010901 PDF p.114 (printed 5-7) 5.2.4 WR3 D5; TM PDF p.73-74 (printed 6-8, 6-9) 6.8 and Fig 6-11; 1988 DB PDF p.235 (printed 228) | SPEC (Send Break: INFERRED) | TxD = RxD in the same record, receiver on RxD, transmitter unseen; Send Break never reaches TxD (inferred from WR5 D4 "regardless of any data being transmitted" against D3 "Transmitted data is never seen inside or outside the SCC"); /CTS never gates, /DCD gates unless D4 is set too. TestPins_AutoEchoAsync and TestPins_LoopbackAndEchoBoth (RxD carries 5A, C3, the transmitter 47, 4F). In TestPins_AutoEchoDCDGates, RR0 = 44 (Tx buffer empty with /CTS High under Auto Enables) shows /CTS is ignored; RR1 07 shows both characters left |
| 25 | Reset Tx Underrun/EOM with the transmitter disabled | TM PDF p.77 (printed 7-2) WR0 D7:D6: "If the transmitter is disabled, this command will not reset the latch"; same in UM010901 PDF p.110 (printed 5-3) | SPEC | the command acts only with WR5 D3 set. The sentence after it (an ext/status interrupt with D6 reset while disabled) is not built. /CTS under Auto Enables is not taken as disabling (INFERRED). TestPins_ResetEOMNeedsTxEnable, TestPins_ResetEOMNeedsTxEnableAsync, TestPins_ResetEOMWithTxEnable |
| 26 | Tx Underrun/EOM when the transmitter is disabled | TM PDF p.94 (printed 7-19) RR0 D6: "set by a channel or hardware reset and when the transmitter is disabled", "Only the 0-to-1 transition of this bit causes an interrupt"; TM PDF p.77 (printed 7-2), row 25 | INFERRED (held, and when it sets) | D6 is held set while WR5 D3 is clear: the WR5 write that clears D3 sets it, raising ext/status with WR15 D6 if it was 0, and row 25 keeps it set. TestPins_TxDisableSetsEOM, TestPins_TxDisableEOMAlreadySet; TestSDLCTxDisableInData and TestSDLCLoopTxDisable expectations edited |
| 27 | Send Abort outside SDLC | TM PDF p.78 (printed 7-3) WR0: "This command always empties the transmit buffer and sets Tx Underrun/EOM bit in Read Register 0"; TM PDF p.94 (printed 7-19) RR0 D6: in async "the Send Abort command can be used to set the bit to one and at the same time cause an External/Status interrupt"; UM010901 PDF p.51 (printed 2-32) 2.4.9.2 | SPEC (TxD and Tx IP: INFERRED) | every mode: TBE sets, D6 sets with ext/status (WR15 D6) on its 0-to-1. Only SDLC sends the 1s; elsewhere TxD and a character already in the shift register are untouched. Emptying the buffer raises no Tx IP, as in SDLC before. The vector keeps a character in the buffer with the transmitter disabled (row 26). TestPins_SendAbortAsync |
| 28 | Zero Count (RR0 D1, WR15 D1) | TM PDF p.42 (printed 4-7): "set when the counter ... reaches a count of 0 and is reset when the counter is reloaded"; UM010901 PDF p.311 (printed 7-6) Q&A: active "approximately two PCLK time periods"; against: TM PDF p.69 (printed 6-4): "for the clock cycle with a zero count, the zero count signal goes active"; same page: "While the baud rate generator is disabled the state of the zero count signal is held. This signal is forced active by a hardware reset"; TM PDF p.95 (printed 7-20) RR0 D1; TM PDF p.93 (printed 7-18) WR15 D1; UM010901 PDF p.51 (printed 2-32) 2.4.9.4: "While the Zero count IE bit in WR15 is reset, this bit is forced to 0" | INFERRED (the window) | Zero Count is set from the BRG clock that brings the count to 0 until the clock that reloads it: two BRG clocks here (with a time constant of 0, the clock after each load). Held while the BRG is off, set by a hardware reset. RR0 D1 reads it gated by WR15 D1, never latched; its setting with WR15 D1 closes the ext/status latches. A Zero Count still set at Reset Ext/Status closes the latch again (row 35). TestPins_ZeroCount, TestPins_ZeroCountIEOff; TestPins_ReadRegisterImages expectations edited |
| 29 | RR0 D4 in External Sync | TM PDF p.94 (printed 7-19) RR0 D4: "A High on the SYNC pin holds the Sync/Hunt bit in the reset condition"; UM010901 PDF p.129 (printed 5-22) the same | SPEC | D4 reads 1 while /SYNC is Low, 0 while High; both edges close the ext/status latch with WR15 D4. TestSyncRxExternal edited |
| 30 | /SYNC input in async | TM PDF p.94 (printed 7-19) RR0 D4: "In Asynchronous mode, the operation of this bit is identical to that of the CTS status bit, except that this bit reports the state of the SYNC pin"; TM PDF p.42 (printed 4-7): "latching on both input transitions. The same is true of External Sync mode. However, if the crystal oscillator is enabled while in Asynchronous mode this bit will be forced to 0 and the latches will not be closed. Selecting the crystal option in External Sync mode is illegal, but the result will be the same"; TM PDF p.14 (printed 1-5); UM010901 PDF p.129 (printed 5-22) | SPEC (External Sync with the crystal, sampler restart: INFERRED) | D4 reads 1 while /SYNC is Low; both edges close the ext/status latch with WR15 D4, which holds the value (a one-PCLK pulse is kept). WR11 D7 forces D4 to 0 and closes nothing, in External Sync too (p.4-7 over p.7-19's "had no effect"). A channel or hardware reset restarts the /SYNC sampler, so no edge is seen. A /SYNC and a /CTS edge in the same PCLK close the latch once over both new values (INFERRED). TestPins_SyncInputAsync; TestSyncRxExternal and ten async vectors edited |
| 31 | Parity in SDLC | TM PDF p.62 (printed 5-13) 5.3.2: "An additional bit, carrying parity information, may be automatically appended to every transmitted character ... This bit is sent in addition to the number of bits specified in WR4 or by the data format"; TM PDF p.59 (printed 5-10) 5.3.1: parity "selected by setting bit D6 [D0] of WR4 ... This also enables parity in the transmitter"; UM010901 PDF p.94, p.98 (printed 4-19, 4-23) the same, D0 for transmit | INFERRED (order, CRC, receive load) | the parity bit follows the character's bits, LSB first, through the zero inserter, and the CRC covers it on both sides. The receiver assembles the character and its parity bit; RR1 D4 and the special condition follow WR4 D1 and WR1 D2 as in async. A parity bit that fits sits above the data; with 8 bits it is dropped. The closing flag's character is not checked; the residue code counts the parity bit as a character bit. TestPins_SDLCParityRx, TestPins_SDLCParityTx |
| 32 | Loop Mode in monosync and bisync (X.21) | TM PDF p.57-58 (printed 5-8, 5-9) 5.2.3: the transmitter idles "all 1s or all 0s" (Send Break) while the receiver hunts; "When the receiver recognizes a sync character, it leaves Hunt mode and one character time later the transmitter is enabled and begins sending sync characters ... the character boundaries are now aligned"; "Once the receiver leaves Hunt mode the transmitter is activated on the following character boundary"; TM PDF p.88 (printed 7-13) WR10 D4: "must be set before the transmitter can go active in response to a received sync character"; WR10 D1: "The TxD pin is held marking when this mode is selected unless a break condition is programmed ... The break condition, if programmed, is removed"; TM PDF p.84 (printed 7-9) WR5 D4: reset when "character synchronization is achieved" in X21 mode; TM PDF p.97 (printed 7-22) RR10 D1: "set to 1 in the X.21 mode (Loop mode selected while in monosync) when the transmitter goes active" | INFERRED (bit placement, bisync, when it ends) | with WR10 D1, TxD marks (or breaks) until a sync match with WR10 D4 set; at the receiver's next character boundary the transmitter goes on and Send Break clears, the first sync bit leaving on the next transmit clock. It stays on while Loop Mode and Tx Enable hold. RR10 D1 reads it in monosync only. Bisync works the same; External Sync ignores Loop Mode. TestPins_SyncLoopX21 |
| 33 | /DTR//REQ request (WR14 D2) | TM PDF p.43 (printed 4-8) 4.3.5: "REQUEST goes Low if the transmit buffer is empty at the time, or will go High until the transmit buffer becomes empty ... will follow the state of the transmit buffer even though the transmitter is disabled"; "At the end of CRC transmission, when the closing flag or sync character is loaded into the Transmit Shift register, REQUEST is pulsed High for one PCLK cycle"; TM PDF p.45 (printed 4-10): "follows the state of the transmit buffer exactly", the registers "written ... delayed by some number of PCLK cycles"; UM0109 WR14 D2 (PDF p.179): High "three to four PCLK cycles after the falling edge of /DS"; DS PDF p.18 row 27 TdDSr(REQ) max 5TcPC+300 ns; WR1 text (TM PDF p.79) says the CRC-end pulse is Low, 4.3.4/4.3.5 say High: High taken; pin High after a channel or hardware reset | SPEC (High at the landing rise, TM p.92 WR14 D2, Fig 4-6); INFERRED (which rise in the 4-6 PCLK window shows the empty state) | with WR14 D2 /DTR//REQ follows the buffer state: High at the PCLK rise where a WR8 write lands (the fourth rise counted from the PCLK cycle holding its /DS rise), Low where the empty state shows (S+4 async, S+5 sync, one more on the BRG or DPLL), High for one PCLK where the end of a CRC shows; with D2 clear the complement of WR5 D7. TestPins_DTRReqAsync, TestPins_DTRReqSyncCRC, TestPins_DTRReqIdleWrite |
| 34 | /W//REQ: Wait and Request (WR1 D7:D5) | TM PDF p.42-43 (printed 4-7, 4-8) 4.3.1, 4.3.2: on the Z8030 WAIT goes active "in response to DS going active, but only if" WR8 is written with the buffer full or RR8 read with no character, open-drain, "released in response to the falling edge of PCLK"; 4.3.4 (PDF p.43): Request "driven High" while selected but not enabled, Low while the transmit buffer is empty, even with the transmitter disabled, pulsed High for one PCLK as the flag or sync after a CRC loads, High "in response to the falling edge of DS" of the WR8 write; 4.3.6 (PDF p.45): receive the same on a character in the buffer, held High from the read of a special-condition character until Error Reset; Fig 4-5 (PDF p.46): /W//REQ falls 1.5 PCLK after /DTR//REQ, on a PCLK fall; Figs 4-3, 4-4 (PDF p.44) and 4-8 (PDF p.47): the Wait release and the Request assert on the same PCLK fall; 4.3.4: "only one falling edge on REQUEST per character requested"; WR1 text (PDF p.79) says the CRC-end pulse is Low, 4.3.4 says High: High taken; DS PDF p.18 rows 25, 26 TdDS(W), TdDSf(REQ): the /DS-fall assert and release; WR1 (PDF p.79): "only when the SCC is not selected"; DS PDF p.20 (printed 650) TdPC(REQ), TdPC(W): both timed from the PCLK fall | INFERRED (Request held while /DS is Low; a held write serviced at the empty rise; a /DS rise drops a held access; WR1 D7 at the second PCLK fall) | Wait: the pin pulls Low at the /DS fall of a waiting access, the access is held and serviced at the first PCLK rise that sees the buffer ready (on transmit the buffer as /W//REQ sees it, one PCLK after the status), and the pin floats at the next PCLK fall. Request: the state after a PCLK rise reaches the pin at the following fall, not while /DS is Low; the WR8 write or RR8 read releases it at /DS, and a WR8 write keeps it released until a fall sees the buffer full, so /DS Low for one PCLK or less gives no second falling edge. A WR1 D7 change reaches the pin at the second PCLK fall. TestPins_WReqTxRequest, TestPins_WReqRxRequest, TestPins_WReqWaitTx, TestPins_WReqWaitRx, TestPins_WReqTxSyncCRC, TestPins_WReqTxShortDS, TestPins_WReqRxRequestLongDS, TestPins_WReqRxRequestDSHigh, TestPins_WReqWaitRxLoadAtDS |
| 35 | Reset Ext/Status with the latch closed | TM PDF p.42 (printed 4-7): "after the Reset External/Status Interrupt command is issued, if the latches are closed, they remain closed if there is any odd number of transitions on an input; they will be open if there is an even number"; TM PDF p.41 (printed 4-6) Break/Abort: "both transitions are guaranteed to cause the latches to close, even if another External/Status interrupt is pending"; TM PDF p.95 (printed 7-20) RR0 D1: "If the Zero Count condition does not persist beyond the end of the interrupt service routine, no interrupt will be generated"; UM010901 PDF p.51 (printed 2-32) the same | INFERRED (what the latch holds; Sync/Hunt, Tx Underrun/EOM) | with the latch closed, Reset Ext/Status closes it again, keeping the interrupt, if an enabled /DCD, /CTS or Sync/Hunt differs from its latched value, a Break/Abort edge came while it was closed, Zero Count is set with WR15 D1, or Tx Underrun/EOM was set since. It then holds the present values. Otherwise it opens. While closed, RR0 bits whose WR15 enable is 0 read live (TM PDF p.41: "a read of RR0 returns the current status for any bits whose individual enable is 0"). TestPins_ExtStatusReclose |
| 36 | /SYNC output in monosync and bisync | TM PDF p.52 (printed 5-3): input timing Fig 5-2, output Fig 5-3 (captions swapped); UM010901 PDF p.86-87 (printed 4-11, 4-12) Figs 4-6 input, 4-7 output: the change at the fourth PCLK rise after the first that finds /RTxC High, "State Changes in One /RTxC Clock Cycle"; UM010902 p.105-106 (PDF p.112-113) the same; DS PDF p.21 (printed 651) System Timing row 3 TdRXC(SY) 4-7 TcPC, note 2 (the receive clock pin); UM010901 PDF p.101 (printed 4-26): Low for one receive clock | INFERRED (the count of four; the same delay from a BRG or DPLL edge; a reset clears a pulse on its way, a receiver disable does not) | Low from the receive clock that takes the last sync bit, for one receive clock, at the pin four PCLK rises later. TestSyncPinOutput |
| 37 | /SYNC as an output in SDLC | UM010901 PDF p.18 (printed 1-7): "The /SYNC pins switch from input to output when monosync, bisync, or SDLC is programmed in WR4 and sync modes are enabled"; TM PDF p.14 (printed 1-5): outputs "with the crystal oscillator not selected"; TM PDF p.59 (printed 5-10): Low "to signal that a flag has been recognized"; UM010901 PDF p.98 (printed 4-23) Fig 4-12 | SPEC (the drive); INFERRED (every flag, Hunt or not; the row 36 delay; a BRG edge in its own PCLK step; the DPLL receive output's fall as the edge) | driven High from the WR4 write selecting a sync mode but External Sync, whatever Rx Enable says, not with WR11 D7; each flag pulls it Low as row 36. TestPins_SyncCrystalOption and the SDLC vectors |
| 38 | /TRxC direction, source 00; RR10 D7:D6 in NRZI | TM PDF p.90 (printed 7-15) WR11 D2: "if either the receive or the transmit clock is programmed to come from the TRxC pin, TRxC will be an input, regardless of the state of this bit"; D1:D0: "If the XTAL oscillator output is programmed to be echoed, and the Xtal oscillator has not been enabled, the TRxC pin goes High"; TM PDF p.66 (printed 6-1); TM PDF p.96-97 (printed 7-21, 7-22) RR10 D7, D6: "In the NRZI mode of operation and while the DPLL is disabled, this bit is always 0" | SPEC (INFERRED: the oscillator echoed as the /RTxC level; the latches kept under NRZI) | /TRxC is driven with WR11 D2 only while neither clock comes from it; source 00 drives High, or /RTxC with WR11 D7. RR10 D7:D6 read 0 in NRZI and show the latches again in FM. TestPins_TRxCDirection, TestPins_RR10MissNRZI |
| 39 | TBE and Tx IP around the CRC | UM010901 PDF p.44 (printed 2-25) 2.4.8.1: "When the last bit of the CRC has cleared the Transmit Shift Register and the flag or sync character is loaded into the Transmit Shift Register, the NMOS/CMOS version sets the TxIP and TBE bit"; PDF p.47 (printed 2-28) Fig 2-20: TBE falls as the CRC loads, rises with TxIP at the flag; the dashed trace "If TxIP Reset Command NOT Issued": TxIP falls as the CRC loads; TM PDF p.95 (printed 7-20) RR0 D2: "reset while CRC is sent"; TM PDF p.88 (printed 7-13) WR10 D2: "A transmit buffer Empty interrupt occurs at the end of this 16-bit transmission". Against: TM PDF p.41 (printed 4-6) 4.2.2: "the Transmit Buffer Empty bit in RR0 is not set; only the transmit IP is set" | SPEC (UM taken over TM 4.2.2); INFERRED (TBE and Tx IP over an abort and its flag; a disabled transmitter still setting Tx IP) | RR0 D2 reads 0 from the CRC load to the flag or sync load after it, which sets Tx IP; Tx IP clears at the CRC load; after an abort on underrun, to the load after the flag. A data load ends it; Send Abort and a channel reset clear it. Each change shows after the buffer-state delay (row 48). TestPins_SDLCTxTBEAroundCRC, TestPins_SyncTxTBEAroundCRC, TestPins_SDLCTxTBEAroundAbort, TestPins_SDLCTxIPNoResetAroundCRC; TestSyncLoopbackCRC.000 ends in the CRC with Tx IP 0 |
| 40 | Data written during the CRC | UM010901 PDF p.45 (printed 2-26): "On the NMOS/CMOS version, if the data is written while the CRC is sent, CRC byte(s) are replaced with the flag/sync pattern followed by the data"; PDF p.44 (printed 2-25) Note: "If the transmit interrupt occurs after the first CRC byte is loaded into the Transmit Shift Register, but before the last bit of the second CRC byte has cleared the Transmit Shift Register, then data was written while the CRC was being sent", "the CRC byte(s) overwritten by the data"; PDF p.47 (printed 2-28) 2.4.8.3: "the data has higher priority over CRC data ... the CRC byte(s) are replaced with a Flag or Sync pattern, followed by the data written"; TM PDF p.41 (printed 4-6) 4.2.2 | SPEC; INFERRED (the bit slots, and the first bit replaced) | from the CRC bit time at the PCLK step that services the write, bit j of the CRC carries bit j of the flag or sync pattern repeated over 16 bits, as with Tx Enable cleared (DECISIONS); the data loads at the end of that CRC byte once it has reached the transmitter (row 48): a write in byte 1 replaces byte 2. TestPins_SDLCTxWriteDuringCRC, TestPins_SyncTxWriteDuringCRC |
| 41 | Five or less bits per character (WR5 D6:D5 = 00) | TM PDF p.83 (printed 7-8) WR5 and Table 7-3: 1111000D sends one data bit, 111000DD two, 11000DDD three, 1000DDDD four, 000DDDDD five; UM010901 PDF p.80 (printed 4-5) Table 4-2 and parity "sent in addition to the number of bits specified"; PDF p.94 (printed 4-19), SDLC: "allows transmission of one to five bits per character" | SPEC; INFERRED (patterns outside the table; parity over the bits sent) | five less the leading 1s of D7:D4, decoded from the buffer as the character loads (async: from the shift register's character); parity follows the bits sent. Async, byte sync and SDLC; the SDLC CRC covers the bits sent. TestPins_TxFiveOrLessAsync, TestPins_TxFiveOrLessAsyncParity, TestPins_SDLCTxFiveOrLess |
| 42 | Transmit clock pin edge | DS PDF p.20 (printed 650) rows 10-12: TsTXC(PC) "TxC fall to PCLK rise", TdTXCf(TXD) "TxC fall to TxD Delay", TdTXCr(TXD) TxC rise in FM only (note 5); DS PDF p.19 (printed 649) General Timing; TM PDF p.67 (printed 6-2) Fig 6-1; TM PDF p.70 (printed 6-5): "one edge in all cases and uses the other edge in FM1 and FM0 to create the mid-bit transition". Against, for FM: TM PDF p.72 (printed 6-7) Fig 6-8 through Fig 6-1's pin inverter implies the pin rise | SPEC (NRZ/NRZI); INFERRED (FM: the fall as the cell boundary) | a transmitter clocked from /RTxC or /TRxC steps on the pin's fall, seen at the next PCLK rise; in FM the rise makes the centre transition. The receiver stays on the rise. TestG81_8_ClockMuxRouting.001 and the pin-clocked transmit vectors |
| 43 | /TRxC echo of the BRG and the DPLL outputs | TM PDF p.67 (printed 6-2) Fig 6-1; UM010901 PDF p.73 (printed 3-12) Fig 3-10: the ECHO buffer drawn inverting; UM010901 PDF p.62 (printed 3-1): the BRG output "set High" on start-up | INFERRED (figure-only: the echoes it reaches, the start level) | the echo of the BRG and of the DPLL outputs is the inverse of the source, starting Low; with the BRG off the flip-flop holds, so the echo and the DPLL's BRG clock hold. TestPins_TRxCOutBRG, TestPins_TRxCEchoBRGOff, TestPins_BRG*, TestTickPinsStartBitIsAFullBitWide, TestDPLL* |
| 44 | RR1 End of Frame and CRC error with the FIFO empty | TM PDF p.95 (printed 7-20) and UM010901 PDF p.130 (printed 5-23) RR1 D7, D6 | SPEC; INFERRED (the last character read out as the one shown; async framing error not held) | in sync and SDLC, D6 and (SDLC) D7 keep the last character's status with the FIFO empty until Error Reset or the next character; D7 reads 0 outside SDLC. TestPins_SDLCRR1HeldAfterCRCError, TestPins_BSyncRR1CRCHeld, TestPins_RR1EOFResetOutsideSDLC, TestPins_SDLCRR1NextFrameUpdates |
| 45 | Receiver clocked from the BRG | TM PDF p.67 (printed 6-2) Fig 6-1; TM PDF p.66 (printed 6-1): "the receiver samples data on the falling edge"; UM010901 PDF p.73 (printed 3-12) Fig 3-10; TM PDF p.72 (printed 6-7) Fig 6-8 | SPEC; INFERRED (FM decode edge) | the receiver takes the BRG output's fall as its clock (in FM the first half on the rise, the decode on the fall); a DPLL clocked from the BRG counts on its fall. TestPins_AsyncRxOnBRGFall (the BRG echoed on /TRxC) and the BRG-clocked receive vectors, re-derived from the reference receive model |
| 46 | Async start bit recheck | DS PDF p.4-5 (printed 634-635): "checks the signal one-half a bit time after a Low level is detected" | SPEC; INFERRED (the count from the clock after detection) | x16/x32/x64: the k/2-th receive clock after detection rechecks RxD; High is a glitch. Samples follow every k clocks on that centre. TestPins_AsyncStartGlitchHalfBit |
| 47 | Error Reset with an unheld character at the FIFO exit | TM PDF p.78 (printed 7-3) WR0 Error Reset; TM PDF p.95 (printed 7-20) RR1 D7, D6 | SPEC; INFERRED (still clear after the character is read out) | End of Frame, CRC/framing error, overrun and parity of the exit character read 0 after Error Reset, in the FIFO (also when a later character arrives) and after it is read. In First Char or Special and Special Only, an unread special character at the exit is lost. TestPins_SDLCErrorResetUnlockedHead, TestPins_AsyncErrorResetUnlockedParity, TestPins_SDLCErrorResetLosesSpecial |
| 48 | Write delay and buffer-state timing | DS PDF p.21 (printed 651) row 8 TdTXC(INT) 4-6 TcPC; DS PDF p.18 (printed 648) row 27 TdDSr(REQ) 5TcPC+300 ns; TM PDF p.26 (printed 3-1) recovery time; TM PDF p.28 (printed 3-3) reset stretch; TM PDF p.45 (printed 4-10): the registers "are not written during the actual access, but are de-layed by some number of PCLK cycles"; TM PDF p.92 (printed 7-17) WR14 D2: "four to five PCLK cycles after the rising edge of DS"; TM PDF p.46 Fig 4-5; TM PDF p.40 (printed 4-5) 4.2.2 (Tx IP only while enabled); TM PDF p.94 (printed 7-19) RR0 D6 in async | SPEC (WR8 write delay, Tx IP with WR1 D1); INFERRED (other writes at the end of the recovery time; the WR9 reset stretch count; the rise in the window; the async idle load at the next transmit clock; /W//REQ held full while a WR8 write is queued; async D6 read of p.94) | a WR8 write takes effect at the fifth PCLK rise after its /DS rise, any other write at the fourth after its /DS fall, in order, for the whole chip; a WR8 write fills RR0 D2, clears Tx IP and All Sent there. A load shows the buffer empty (RR0 D2, Tx IP with WR1 D1, /DTR//REQ) at S+4 async, S+5 sync (S the load's transmit clock, one PCLK later on the BRG or DPLL), /W//REQ one PCLK later; a landing write cancels a pending empty. An async idle transmitter loads at a transmit clock edge; an async underrun does not set RR0 D6. TestPins_TxInterrupt, TestPins_TX_7E2_x1_Underrun, TestPins_DTRReqAsync, TestPins_WReqWaitTx |
| 49 | Tx Underrun/EOM at the CRC or abort load | TM PDF p.62 (printed 5-13) SDLC: "When the CRC or abort is loaded into the Transmit Shift register for transmission, the SCC will set the Tx Underrun/EOM bit"; TM PDF p.57 (printed 5-8) byte sync, the same for the CRC; UM0109 PDF p.47 (printed 2-28) Fig 2-20: TBE falls and Tx Underrun/EOM rises together as the CRC loads; DS PDF p.21 (printed 651) row 8 TdTXC(INT) 4-6 TcPC | SPEC (set at the load); INFERRED (the rise in the window, shared with the TBE clear) | an underrun with the latch reset sets RR0 D6, and raises its External/Status interrupt, at the PCLK rise where RR0 D2 clears for the CRC, abort or no-CRC flag load (row 48's delay); Send Abort, disabling the transmitter and the resets set it at once. TestPins_SDLCTxIPNoResetAroundCRC, TestPins_SDLCTxTBEAroundAbort, TestPins_SyncTxTBEAroundCRC, TestSyncTxUnderrunNoCRC, TestPins_SDLCTxEOMNoCRC |
| 50 | Leaving SDLC Loop with Loop Mode cleared | TM PDF p.64 (printed 5-15), UM010901 PDF p.106 (printed 4-31): "as soon as an EOP is received, or immediately, if the receiver is already in Hunt mode because of the receipt of an EOP"; TM PDF p.88 (printed 7-13) WR10 D1: "waits for the next EOP to go off loop"; against: TM PDF p.23 (printed 2-8) "immediately disconnects" | SPEC | on loop, not sending, with WR10 D1 clear: off loop (RR10 D1 = 0, TxD the transmitter's) at the seventh 1 of an EOP, or at once while in the Hunt an EOP started (no flag since, receiver not disabled since); Hunt from WR3 Enter Hunt or a disabled receiver does not count, and a WR3 Enter Hunt leaves the EOP's Hunt standing. TestSDLCLoopExit, TestSDLCLoopExitInHunt |
| 51 | SDLC Loop take: the flags overlap | UM010901 PDF p.239 (printed 6-104) Fig. 6 note 7: "Note that the flags overlap"; TM PDF p.63 (printed 5-14): the parked flag "is shifted to the end of the zero inserter" | INFERRED (app note only) | at the take the parked flag goes out at the next transmit bit, its 0 standing for the EOP's last 1; data written early starts at bit 16 from the EOP's 0. TestSDLCLoopTakeOverlap, TestSDLCLoopSecondTake, TestSDLCLoopExitAfterFrame, TestSDLCLoopSendFrame, TestSDLCLoopNRZI |
| 52 | SDLC Loop take with the transmitter disabled | TM PDF p.84 (printed 7-9) WR5 D3: TxD sends 1s when disabled "unless ... SDLC Loop mode is selected"; TM PDF p.63 (printed 5-14): the transmitter sends the parked flag after the EOP is changed into a flag | INFERRED (ruling) | the take needs WR5 D3 set and, under Auto Enables, /CTS Low; an EOP that finds the transmitter disabled is repeated whole and still uses up the flag before it. TestSDLCLoopTakeTxDisabled |
| 53 | SDLC Loop in FM | DS PDF p.6 (printed 636): "NRZ, NRZI, and FM coding may all be used in SDLC Loop mode"; TM PDF p.70 (printed 6-5): FM samples on both edges, the transmitter makes the mid-bit transition on the other edge | INFERRED (no page gives the mechanism) | the delay takes RxD at the receiver's quarter and three-quarter samples and drives them at the next transmit cell edge and mid edge; TxD changes hands at transmit cell edges; FM0 entry drops one boundary; the SCC adds nothing at hand-back. TestSDLCLoopFM |
| 54 | Reset Tx Underrun/EOM with the latch closed | Observed: original software on real hardware (DECISIONS); TM PDF p.42 (printed 4-7) and UM010901 PDF p.52 (printed 2-33): "the Transmit Underrun/EOM bit in the copy of RR0 in memory should be reset because this transition does not cause an interrupt" | OBSERVED; interpretation (the mechanism) | with the transmitter enabled, the command also clears the latched copy: RR0 D6 reads 0 with the latch still closed and Ext IP still set. TestPins_ResetTxUnderrunClearsLatchedD6 |

## Known gaps

* Rows 5, 16 OPEN; rows 1, 9, 15, 20, 23, 25-28, 30-47 and 51-53 INFERRED in whole or part.
* OPEN: System Timing DS PDF p.21 (printed 651) rows 1-2, 4, 9 and 10
  are built (rows 1, 9, 15); the transmit rows 5-8 (TdTXC(REQ), TdTXC(W),
  TdTXC(DRQ), TdTXC(INT)) are not.
* Local Loopback and Auto Echo are vectored in async x16 only: no sync,
  SDLC or x1 coded case, no Send Break in either mode, no /DCD toggle.
* Not audited against the sources: SDLC, byte sync and the DPLL (the
  vectors exist and pass; no ledger rows yet).
* The RTL takes asynchronous inputs in-domain to keep lockstep; a system
  top must put 2-flop synchronisers on RxD, /RTxC, /TRxC, /SYNC, /DCD,
  /CTS and the bus strobes.
