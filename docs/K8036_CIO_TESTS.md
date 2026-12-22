# k8036_cio (Z8036 CIO) -- tests

## Scope

RTL `rtl/k8036_cio/z8036_cio.sv`; replay harness `tb/k8036_cio/tb_cio.cpp`;
vectors `vectors/k8036_cio/*.vec` (199 files from 187 tests, 53 partial,
61 hand-written);
make fragment `mk/k8036_cio.mk`.

Ports: `ad_in as_n ds_n r_w cs0_n cs1 intack_n iei pclk_fall pa_in pb_in
pc_in` in, `ad_out ad_drive int_n ieo pa_out pa_oe pb_out pb_oe pc_out
pc_oe` out, plus `clk` (board master clock). `pclk_fall` is the PCLK
falling edge as a one-master-clock pulse. There is no reset port: the chip
has no reset pin. The Z8036 has no WAIT input: WAIT/REQUEST is an output on
PC1 (Port A) / PC3 (Port B), Table 1 p.678, and every handshake line is a
Port C pin.

Sources: z8036_cio.pdf (1985 data book pp.673-698, book folios below),
cross-checked with the 1988 Z8000 Family Data Book pp.282-305 ("1988 DB").

## How to run

```
make lint-cio         # verilator -Wall on z8036_cio.sv (zero suppressions)
make build-cio        # obj_dir/tb_cio/tb_cio
make test-cio         # replay every vector, pass/fail + shortest failing
make cio ONLY=TestName [VCD=1] [CONTEXT=N] [FCLK=N]   # one vector, full context
make ladder-cio       # every vector, shortest first, with status
make test-cio-timing  # datasheet strobe bench (19 checks; docs/TIMING_TESTS.md)
make test-cio-iack    # two chips on one daisy chain, acknowledge (10 checks)
```

### Vector format (`K8000VEC 1 cio`)

```
K8000VEC 1 cio
test TestTickPinsRegisterRead 0        test name, chip instance index
T 27 00 00 00 0 0F 00 00 00 00 00 0 0  one pin sample
...
X partial <reason>                     optional: records stop here
F REGS 00 00 ... (48 bytes)            informational: registers at the end
F TICKS 20                             number of T records
F REAL 8                               ... of which pin samples the test drove
F MIRRORED 12                          ... of which bus cycles written for the test's register accesses
F COINCIDENT 0                         records with a strobe edge AND a PCLK fall (always 0)
END
```

`X unsupported <reason>` before any `T` means SKIP (no file has one).

```
T <in_bits:2hex> <AD_in:2hex> <PA_in:2hex> <PB_in:2hex> <PC_in:1hex>
  <out_bits:2hex> <AD_out:2hex> <PA_out:2hex> <PA_oe:2hex> <PB_out:2hex> <PB_oe:2hex> <PC_out:1hex> <PC_oe:1hex>
```

* `in_bits` (bit 7 = MSB): `PCLK AS_n DS_n R_W CS0_n CS1 INTACK_n IEI`
* `out_bits` (bit 4 = MSB): `ADDrive INT_n IEO PortAReq_n PortBReq_n`.
  The two Req_n bits mirror a Port C level; they are not pins and are not
  compared (the Port C pins are).

Where a test set the chip up through register accesses rather than pins,
each is written as Z-Bus cycles: an access is three records (/AS
fall with address and selects; /AS rise and /DS fall with data; /DS rise),
an acknowledge three (with IEI High), a PCLK step two (one falling edge,
port pins as the test set them). Every record is checked against a chip
driven only by the records; the first state difference the pins cannot
produce writes `X partial` and ends the file, so every record before it is
faithful.

### Two clock domains

Only the timer-mode counters and the deskew timers run on PCLK (p.695
Note 1); a PCLK fall also steps the handshakes while /WAIT stalls. The port
input register, 1's catchers, pattern match, handshakes (REQUEST updates at
the /AS rise) and the /INT latch run on **/AS** ("The AS functions as the
clock to the 8036. If AS strobe stops, then data does not get clocked
through the device", 1988 DB p.301 Note 7; AC rows 22-25 in /AS-cycle
units):

* register `as_n` with `clk`; `as_rise = ~as_q & as_n`;
* on `as_rise`: sample `pa_in`/`pb_in`/`pc_in`, update the 1's catchers,
  step the handshakes (not their deskew count), run the pattern compare and
  its two-stage synchroniser, load the /INT latch from the priority
  encoder; `int_n` is that latch inverted;
* on `pclk_fall`: the counter/timers (PCLK/2 prescaler), the deskew
  counters, and the handshake step while /WAIT stalls (/WAIT itself is
  combinational);
* the counter-mode count input is asynchronous; there the C/T gate and
  trigger are sampled on its falling edge, in Timer mode by PCLK from the
  live pins (rows 11/14/16 are pin-to-PCLK with no /AS term).

With /AS stopped the chip does nothing in the second bullet and keeps
counting in the third (TestASIsTheChipClock, TestPins_CountersRunWithASStopped).

### Replay

One record = one fabric clock: drive the inputs, fire `pclk_fall` for the
first master clock after a record that took PCLK 1 to 0, step N posedges
(N cycles through `--mclk P` / `K8000_MCLK`, default `1,2,1,3`; `--fclk` is
an alias), compare every output. Consequences:

* register reads and the acknowledge vector are registered at the `/DS`
  fall (`ad_q`, `ad_drive_q`), and `ad_drive` drops in the record
  `ds_n` rises;
* a two-flop strobe synchroniser needs three master clocks per record
  (`K8000_MCLK=3 make test-cio`); the chip has none;
* no record has both a strobe edge and a PCLK fall (`F COINCIDENT 0`), so
  their order is free; the datasheet leaves it undefined too (Current
  Count "is valid only if the counter is stopped", p.683; RCC exists for
  that).

Reset: before the first record the tb idles two clocks, holds /AS and /DS
Low for four, then idles four (`AS_n = DS_n = CS0_n = INTACK_n = 1, CS1 = 0,
IEI = 1, PCLK = 0`). Registers read 0 except MICR = 01; the PCLK/2
prescaler restarts Low (row 13).

### What is compared

| pin(s) | rule |
|---|---|
| ADDrive, INT_n, IEO | every record |
| AD | only while both drive it. AD is driven only during a selected read (/DS Low) and an acknowledge with MIE = 1, NV = 0: from the /DS fall, floating at the /DS rise (AC rows 13/16/17 p.692) |
| PortA/B/C OE | every record, exact |
| PortA/B/C data | bits under `exp_oe & got_oe`; `--strict-out` compares all bits |
| `F REGS` | informational; no test pokes state |

`INT_n` is active Low (open drain at the pad); REQUEST asserts High on its
Port C pin.

## What is covered

199 files from 187 tests, all PASS; 533,996 records, 524,309 of them in
TestG80_14_TCZeroIs65536 (the TC = 0, 65536-count wrap). 84 files are pin
samples (the TestPins_* set, 61 of them hand-written); the other 115
replay bus-level tests. 146 are complete; 53 are `X partial`, nearly all because the test changed port inputs or registers
with no /AS edge to clock the /AS domain (pattern match, Port C inputs,
handshake state, the /INT latch). The pin-driven TestPins_* vectors cover
that domain at full length.

### Ladder (shortest failing first, grouped by unit)

1. **Strobe capture, register file, reset gating**: TestResetState,
   TestAddressDecoding, TestStrobeServiceWriteNoPCLK,
   TestStrobeServiceReadNoPCLK, TestAsyncStrobeCaptured*,
   TestTickPinsCSGatesBus, TestTickPinsRegisterWrite/Read,
   TestTickPinsBackToBackCycles, TestExitReset, TestRegisterReadWrite,
   TestCommandStatusWrite, TestOverlappedCycleWriteSurvivesPriorCycleAsRise,
   TestHardwareResetASDSLow, TestCS1AndRWSampledAtDS,
   TestCS0LatchHeldUntilNextAS, TestPins_UnusedRegisterAddressesReadZero,
   TestTypicalBootInitSequence. The first divergence is usually the OE
   masks at the MCCR write (0xF4 enables the ports: OE = ~Dir at once, no
   PCLK) or ADDrive at the first read.
2. **Ports A/B/C**: TestPortData, TestPortPolarity, TestPortPolarityOnOutputs,
   TestPortOpenDrainOutputs, TestPortCOutputReadsPin,
   TestCSNibbleSiliconLayout, TestG80_3_MCCRGatesPortIPAndOE,
   TestG80_12_OnesCatcher, TestG80_12_DPPInPatternPath,
   TestInputRegisterFull, TestSetPortBInputLatch, TestPins_PortInputIsASClocked,
   TestPins_EOEFollowsPortOutputPath.
3. **Interrupts and acknowledge**: TestIntACK_NoInterrupt,
   TestIntACK_MIEDisabled, TestINTACKVectorFloatsAtDSRise,
   TestStrobeServiceINTACKNoPCLK, TestNVInhibitsVectorDriveOnPins,
   TestG80_13_IEOIntackAndDLC, TestBUG_CIO_6_NVSuppressesVectorNotIUS,
   TestIEILowBlocksINT, TestCTBeforeAckDSWaitsForAS,
   TestCTDuringAckDSKeepsIEO, TestPins_INTReleasesOnASAfterAcknowledge.
4. **Counter/timers**: TestG80_3_MCCRGatesCTTrigger,
   TestPCLKDomainClocksOnFallingEdge, TestCounterModeCountsWithPCLKHeldLow,
   TestPins_CounterMode*, TestPins_CountersRunWithASStopped,
   TestTickPinsINTAssertsOnPending, TestCounterInterruptPending,
   TestCounter_*, TestG80_5_CTWaveforms.* (PB4/PB0/PC0),
   TestG80_6_ExternalTrigger.* (PB6/PB2/PC2), TestG80_7_RCCFreezesCCR,
   TestG80_8_CTDeferredError, TestG80_3_LCTriggerLink, TestTimerRetrigger,
   TestTimerExternalCount, TestTimerExternalGate, TestCounterTriggerAndCount,
   TestCounterContinuousMode, TestG80_14_TCZeroIs65536 (last).
5. **Priority, daisy chain, VIS**: TestTickPinsIEOBlocksWhenIUS,
   TestTickPinsIEIBlocksINTACK, TestTickPinsDaisyChain.000/.001,
   TestIntACK_CounterTimer, TestIntACK_Priority, TestBUG_CIO_17_PriorityOrder,
   TestBUG_CIO_18_IUS_BlocksLowerPriority, TestG80_10_Fig17*,
   TestPAVISVectorModification, TestPBVISVectorModification,
   TestORPEVVectorFrozenUntilIPClears.
6. **Pattern match**: TestPatternMatchPMSDecode.*, TestPatternMatchLevel,
   TestPatternMatchORMode, TestPatternMatchTransition,
   TestPatternAnyTransition, TestPatternIPTransitionSemantics,
   TestPatternInterruptError.*, TestPatternORPEVLevelIP,
   TestG80_9_PatternWithIMO, TestG80_9_BitPortUnchanged,
   TestPins_PatternMatchOnASClock.
7. **Handshakes**: TestW2_12_RequestActiveHigh,
   TestW2_16_PortCPolarityOnHandshakeLines, TestW2_12_WaitAccessQualified,
   TestG80_9_*Input/Output, TestW2_9_*, TestW2_10_OutputITB, TestW2_11_*,
   TestW2_13_*, TestW2_14_DeskewDTE.*, TestW2_15_StrobedOverwrite,
   TestG80_9_DoubleBuffering, TestG80_9_ITB, TestHandshakeInputIgnoresCatchers,
   TestPins_HandshakeLineOpenDrain, TestPins_InputWaitReleasesOnACKIN,
   TestPins_OutputWaitHoldsWrite, TestPins_Pulsed*, TestPins_Strobed*,
   TestPins_ThreeWireDACFallsWithDAV, TestPins_InputRequestRWS111 (input
   REQUEST is 111), TestPins_UnlistedRWSIsDisabled (010 and 110 act as 000;
   1988 Z8000 Family Data Book p.319).

### Hand-written vectors

No generator in this repository makes the vectors below, an exception to
docs/VECTOR_FORMAT.md. Small scripts kept outside the repository wrote
them, with every expected pin worked out by hand from the pages cited in
its header, then run against the RTL. Every /AS the chip needs is a real record, so
none is partial: they check what the partial files stop short of. A vector
written for an RTL change fails on the RTL before it.

| behaviour | vectors | partial files covered |
|---|---|---|
| priority order, Current Vector, C/T status codes | TestPins_IntPriorityOrder | TestBUG_CIO_17_PriorityOrder, TestIntACK_Priority, TestG80_10_Fig17CTVector |
| IUS blocks lower sources, nesting, IP left set asks again | TestPins_IntIUSBlocksLower | TestBUG_CIO_18_IUS_BlocksLowerPriority |
| continuous C/T interrupts, end of count with IP set (ERR, code 11) | TestPins_IntCounterRepeats | TestCounter_ContinuousMode_RepeatedIRQs |
| a status write with GCB 0 stops the count | TestPins_IntCounterGCBClearStops | TestCounter_ClearIPIUSWithoutGCB_StopsCounter |
| DLC, IEO follows IEI, IEI Low blocks /INT, IEO in and after an acknowledge | TestPins_IntDLCAndIEO | TestG80_13_IEOIntackAndDLC |
| NV: no vector, IUS still set | TestPins_IntNVKeepsIUS | TestNVInhibitsVectorDriveOnPins |
| port vector registers read with status whenever MIE = 1 | TestPins_IntVectorReadStatus | TestPAVISVectorModification, TestPBVISVectorModification |
| port vector status ORE IRF PMF, 000 on error; bit port ORE 1, IRF 0 | TestPins_IntPortVectorStatus | TestPAVISVectorModification |
| AND level pattern, masked bits, no-match to match only, PMF | TestPins_PatternAndLevel | TestPatternMatchLevel, TestPatternMatchPMSDecode.000/.001, TestPatternIPTransitionSemantics, TestCSNibbleSiliconLayout (status layout), TestASIsTheChipClock |
| OR mode: a second match gives no second interrupt | TestPins_PatternOrLevel | TestPatternMatchORMode |
| 0-to-1 and 1-to-0 transitions, short match | TestPins_PatternTransition | TestPatternMatchTransition |
| any transition | TestPins_PatternAnyTransition | TestPatternAnyTransition |
| IOE 0: a second match is ignored | TestPins_PatternIOEClear | TestPatternInterruptError.000/.001 (IOE 1 in TestPins_IntPortVectorStatus) |
| LPM: inputs latched at the match until IP clears | TestPins_PatternLatched | -- |
| OR-PEV: IP while matched, clear refused, highest bit vector, bit 0 with no match | TestPins_PatternORPEV | TestPatternORPEVLevelIP, TestG80_10_Fig17ORPEVVector |
| inverting input detects the opposite pattern | TestPins_PatternPolarity | TestG80_12_DPPInPatternPath |
| 1's catcher output feeds the pattern | TestPins_PatternOnesCatcher | -- |
| a disabled port sets no IP | TestPins_PatternMCCRGatesIP | TestG80_3_MCCRGatesPortIPAndOE |
| an output bit compares the value output, not the pin (open drain held Low) | TestPins_PatternOutputBit | -- |
| interlocked input, double buffering, RFD waits for ACKIN | TestPins_HsInterlockedInput | TestG80_9_InterlockedInput, TestG80_9_DoubleBuffering, TestG80_9_InputRequest |
| strobed input, RFD independent of ACKIN | TestPins_HsStrobedInput | TestG80_9_StrobedInput, TestW2_15_StrobedOverwrite (no overrun: undefined, DB p.680) |
| 3-wire input: RFD, DAV, DAC | TestPins_HsThreeWireInput | TestG80_9_ThreeWireInput, TestW2_11_ThreeWireInputPhases |
| single-buffered input | TestPins_HsSingleBufferedInput | TestW2_9_SBInput |
| ITB input and input REQUEST | TestPins_HsITBInputRequest | TestG80_9_ITB, TestW2_12_RequestActiveHigh |
| input pattern freeze: reads neither take the byte nor clear IP while PMF and IP | TestPins_HsInputPatternFreeze | TestW2_13_InputPatternFreeze |
| Port B lines, Port C polarity on them, no catchers on handshake data | TestPins_HsPortBInputPolarity | TestHandshakeInputIgnoresCatchers, TestW2_16_PortCPolarityOnHandshakeLines (input side) |
| interlocked output, double buffering, /DAV waits for ACKIN to rise, ORE | TestPins_HsInterlockedOutput | TestG80_9_InterlockedOutput |
| strobed output | TestPins_HsStrobedOutput | -- |
| 3-wire output: /DAV on RFD High and DAC Low, DAC takes the byte | TestPins_HsThreeWireOutput | TestW2_11_ThreeWireOutput |
| deskew: DTS 001 holds /DAV for 4 PCLK | TestPins_HsDeskewOutput | TestW2_14_DeskewDTE.000/.001 |
| single-buffered output: ORE and IP wait for the take | TestPins_HsSingleBufferedOutput | TestW2_9_SBOutput |
| ITB output and output REQUEST | TestPins_HsITBOutputRequest | TestW2_10_OutputITB |
| IMO, output pattern freeze, refused write | TestPins_HsOutputIMOFreeze | TestG80_9_PatternWithIMO, TestW2_13_OutputPatternFreeze |
| mixed-direction read: inputs from the pins, outputs as written | TestPins_PortDataMixedDirection | TestPortInputWithDirection |
| Port C write protect, pin read | TestPins_PortCDataWriteProtect | TestPortCData |
| Port C input polarity and 1's catcher | TestPins_PortCInputPolarityCatcher | TestPortCInput |
| timer-mode external gate, single cycle end | TestPins_TimerExternalGate | TestTimerExternalGate |
| counter-mode count, RCC freeze, end at the TC-th edge | TestPins_CounterExternalCountRCC | TestTimerExternalCount |
| clearing CT1E: CIP and RCC 0, output Low, no IP, TCB ignored, set IP kept | TestPins_CTEnableClearInitializes | -- |
| clearing PAE, PCE: 1's catchers transparent | TestPins_PortEnableClearCatchers | -- |
| PCE 0 idles the handshakes: lines float, ACKIN not seen, starts at PCE | TestPins_HsPCEIdle | -- |
| clearing PCE holds the handshake; setting it resumes | TestPins_HsPCEClearHolds | -- |
| an ACKIN rise during idle is not lost: the forced-High ACKIN ends the interlock | TestPins_HsPCEAckRiseInput, TestPins_HsPCEAckRiseOutput | -- |
| PCE 0: no /WAIT, a write to a full output port replaces the Output register | TestPins_HsPCEWaitInhibit | -- |
| ACKIN Low when PCE is set reads as a fall (INFERRED) | TestPins_HsPCEAckLowAtEnable | -- |
| bidirectional input: IP and the Input register cleared by command and read, either order | TestPins_HsBidirInput | -- |
| bidirectional input pattern: bytes compared, not pins | TestPins_HsBidirInputPattern | -- |
| bidirectional output: IP at the turn to output, Output register filled by write and IP clear, either order | TestPins_HsBidirOutput | -- |
| bidirectional Special REQUEST, Port B lines | TestPins_HsBidirSpecialRequest | -- |
| bidirectional Special REQUEST with IN//OUT Low: Input full | TestPins_HsBidirSpecialRequestLow | -- |
| bidirectional strobed handshake, input and output | TestPins_HsBidirStrobed | -- |
| a re-enabled bidirectional port starts as input (INFERRED) | TestPins_HsBidirReenable | -- |
| bidirectional input to output: held while buffered or IP, RFD//DAV forced High, then IP | TestPins_HsBidirTurnToOutput | -- |
| bidirectional output to input: drivers float, Buffer lost, input IP after the output IP | TestPins_HsBidirTurnToInput | -- |
| bidirectional turn to output: /DAV starts High (single-buffered Input full; ACKIN Low) | TestPins_HsBidirTurnSingleBuffered, TestPins_HsBidirTurnAckinLow | -- |
| bidirectional master: PC0 an output, the CPU turns the port | TestPins_HsBidirMaster | -- |
| bidirectional input /WAIT holds reads, not writes | TestPins_HsBidirWait | -- |
| bidirectional output /WAIT holds writes, not reads | TestPins_HsBidirOutputWait | -- |
| an output port reads IRF 0, a byte left from input mode included | TestPins_HsOutputIRFReadsZero | -- |

TestPins_CTEnableClearInitializes fails on the RTL before a cleared
enable put the counter/timer in its initialized state (TM 2-5), and
TestPins_PortEnableClearCatchers on the RTL before a cleared port enable
held the catchers transparent (TM 2-5). TestPins_HsPCEIdle and
TestPins_HsPCEClearHolds fail on the RTL before PCE gated the handshakes
(TM 2-5); TestPins_HsPCEAckRiseInput and HsPCEAckRiseOutput fail on the
RTL before the forced-High ACKIN cleared the interlock wait (deadlock).
The seven TestPins_HsBidir* vectors fail on the RTL before mode 11 ran a
handshake (TM 3-18 to 3-21): it was a bit port, so the data lines
followed the direction register and the pattern compared the pins.
The change also corrected TestRegisterReadWrite: after PBMOD is written
11 with PBE set, PB_oe reads 00, not FF, in records 17-21 (DB p.679: the
direction register is ignored; TM 3-18/3-19: IN//OUT sets the direction;
the port starts as input, INFERRED).
TestPins_HsBidirTurnToOutput, TurnToInput, TurnSingleBuffered,
TurnAckinLow and Master fail on the RTL before the turnaround rules
(TM 3-19, 3-20): the port turned at once, with /DAV left at the RFD
level. TestPins_HsBidirWait and HsBidirOutputWait fail on the RTL before
a bidirectional port's /WAIT followed the access direction (TM 3-21).
TestPins_HsOutputIRFReadsZero fails on the RTL before an output port
read IRF 0 (TM 2-9): it read the stored flag.

Fourteen older handshake vectors ran handshakes with PCE 0 and Port C
direction 0, against TM 2-5 (the handshakes idle until PCE is set).
Their setup now writes PCDIR = 0F and sets PCE with the port enables;
their headers cite the pages for the behaviour they check:
TestPins_HandshakeLineOpenDrain, InputRequestRWS111,
InputWaitReleasesOnACKIN, OutputWaitHoldsWrite,
PulsedInputHoldsRFDForPulse, PulsedInputShortOneShot,
PulsedOutputDAVWidthFromTimeConstant (.000, .001),
StrobedACKINBetweenASRises, StrobedDataLatchedAtACKINFall,
ThreeWireDACFallsWithDAV and UnlistedRWSIsDisabled (.000-.002).

The handshake vectors move each line at the first /AS step after its
cause: this design's step rule (ledger row 10, ack-edge hold). The AC
rows give only bounds (p.694 rows 3, 13, 16, 19 min 0; p.692 row 23 /INT
within 4 /AS cycles + 600 ns of ACKIN), so the exact step is this design's
step rule, not a datasheet figure.

TestPins_PatternOutputBit fails on the RTL before output bits entered the
pattern logic from the output register (DB p.681). The change also
corrected TestPatternAnyTransition: its input on an output pin of Port A
no longer raises IP (PACS reads 08, not 28).

TestPins_IntNVKeepsIUS and TestPins_IntPortVectorStatus fail on the RTL
before a bit port read ORE 1 (TM 2-9). That change also corrected the
expected PACS/PBCS byte (ORE, D3) in seven generated vectors:
TestExitReset, TestG80_9_BitPortUnchanged, TestInputRegisterFull,
TestPatternAnyTransition, TestPatternMatchPMSDecode.002,
TestPins_PatternMatchOnASClock, TestSetPortBInputLatch.
TestPins_IntVectorReadStatus fails on the RTL before a port vector
register read with status whenever MIE is set (TM 5-3).

### Spec conformance ledger

Verdicts: SPEC = the source settles it and the vectors follow it;
INFERRED = read from the sources, unverified on silicon; OPEN = the
source is silent; the reading taken is stated.

**The SCC's width-qualified reset does not apply here.** The Z8030 AC
table has "Delay for No Reset" rows and TwRES (K8030_SCC_TESTS.md row 17).
The Z8036 AC table (p.692, 36 rows) has no reset parameter; p.684 says only
"reset by forcing AS and DS Low simultaneously" and the p.674 footnote
"detected Low at the same time". The CIO keeps level detection
(`tb_cio_timing` [5]); rows 7 TdAS(DS) and 20 TdDS(AS) forbid a legal
driver from overlapping the strobes.

| # | item | source | verdict | behaviour / vectors |
|---|---|---|---|---|
| 1 | NV = 1 in an acknowledge | p.684 "The vector output is inhibited by setting the No Vector (NV) control bit to 1"; p.689 | SPEC | AD not driven; IUS still latches. TestNVInhibitsVectorDriveOnPins |
| 2 | AD, /CS0, /INTACK latch | p.674 "Addresses, INTACK, and CS0 are sampled while AS is Low"; 1988 DB p.283 "CS0 is latched by AS"; AC rows 5-6 to the /AS rise | SPEC | transparent while /AS is Low, held until the next /AS; the /DS rise only floats AD. TestCS0LatchHeldUntilNextAS |
| 3 | CS1 and R/W | AC rows 8-10/18/19 p.692 TsCS1(DS), TsRWR/TsRWW(DS), ThRW(DS), ThCS1(DS): no /AS-referenced parameter | SPEC | the levels at the /DS fall; an access needs CS1 High there. TestCS1AndRWSampledAtDS |
| 4 | one access per /AS | the data book does not decide a repeated /DS | INFERRED | the first /DS rise after an /AS spends the select; a further /DS without a new /AS does nothing (no access, no acknowledge). tb_cio_timing |
| 5 | IEO and /INTACK | p.674 "INTACK is sampled while AS is Low"; row 32 TdAS(IEO), Note 5 | SPEC | IEO uses the /AS-sampled /INTACK. TestG80_13_IEOIntackAndDLC |
| 6 | acknowledge takes only the /AS-latched request | rows 32-33: IEO in an acknowledge timed from the /AS rise and from IEI only; row 26 TdAS(INT); UM0109: "no additional interrupt requests during an Interrupt Acknowledge cycle" | SPEC | IEO in an acknowledge falls on the latched request, not a live IP; a source asking later reaches /INT at the next /AS. TestCTBeforeAckDSWaitsForAS, TestCTDuringAckDSKeepsIEO, `make test-cio-iack` |
| 7 | strobe edge and PCLK edge together | p.683 Current Count "valid only if the counter is stopped"; no AC parameter relates /DS to PCLK | OPEN | no vector has both (`F COINCIDENT 0`) |
| 8 | PCLK-domain edge | p.695 Counter/Timer Timing (PCLK/2 toggles after the PCLK fall); rows 11/14/16/18 p.695; p.696 rows 3/4 TdPC(REQ)/TdPC(WAIT); p.692 row 25 TdPC(INT): all "PCLK falling" | SPEC | counters and deskew on the PCLK fall; REQUEST updates at the handshake step (the /AS rise, or a PCLK fall only while /WAIT stalls) and /WAIT is combinational. TestPCLKDomainClocksOnFallingEdge. Trigger and gate act on the step they are seen; silicon samples them half a count cycle earlier (rows 11/14 Note 2) |
| 9 | counter-mode count input | p.683 "decremented on the rising edge of the counter/timer's counter input"; row 19 TdCI(CO); p.695 Note 1 "PCLK ... can be held low" | SPEC | PB5/PB1/PC1 rising edges are seen on every record. TestCounterModeCountsWithPCLKHeldLow |
| 10 | port sampling, pattern match, handshake, /INT clock | p.695 Note 1 (PCLK used only by timer-mode counters, deskew timers and REQUEST/WAIT); p.692 rows 22-25 in /AS-cycle units, Note 6; handshake rows 9/10/21/22 = one /AS cycle; 1988 DB p.301 Note 7 | SPEC | clocked by /AS (see Two clock domains). /INT asserts one /AS cycle after a terminal count (row 25) and releases one /AS cycle after the acknowledge sets IUS (row 23). A board idling the chip must supply /AS pulses, as a running CPU does. TestASIsTheChipClock, TestPins_* |
| 11 | hardware reset = /AS+/DS Low | p.674 footnote, p.684, Reset Timing p.696 (TwRES 250/170 ns) | SPEC | any record with both Low resets, including /DS held Low while /AS pulses. TestHardwareResetASDSLow |
| 12 | register state in reset | p.684: "all control bits are forced to 0 ... only ... read and write the Reset bit" | SPEC | registers 0, MICR reads 01, other writes ignored while in reset (including the other MICR bits of the exit-reset write). The state before the first reset is undefined; the RTL has no initial reset: registers power up 0 and it is out of reset until /AS and /DS are Low together |
| 13 | PCLK/2 prescaler phase after reset | datasheet silent | OPEN | restarts Low; an RTL free to differ diverges at the first count |
| 14 | daisy chain, IUS/IE/IP | p.683-684 Interrupt Logic Operation; p.689 | SPEC | INT_n = priority level (IP & IE, own IUS clear, no higher IUS); IEI sampled and IUS latched at the acknowledge /DS fall; IEO = !DLC & IEI & !anyIUS & !(request during the /AS-sampled INTACK) |
| 15 | counter-mode trigger and gate | rows 12/15/17 p.695: sampled by the counter input's falling edge | SPEC | sampled on the count input's falling edge in Counter mode (DECISIONS) |
| 16 | register datapath | rows 13/14/30 (from /DS, no PCLK); rows 16/17 float at the /DS rise | SPEC | see What is compared |
| 17 | cycle teardown vs the next /AS fall | Product Spec Fig 19 (1988 DB p.157) back-to-back cycles: /DS rises after the T3 fall, the next /AS falls at the following T1, so both can land in one sample; p.674 the cycle latch is set by /AS | SPEC | end-of-cycle clears run before the /AS-fall latch, so a back-to-back access is kept. TestTickPinsBackToBackCycles |
| 18 | OR-PEV vector freeze | DB p.681-682: "the vector is frozen until the corresponding IP is cleared"; TM 3-3 (PS0112): "frozen until the corresponding Interrupt Under Service (IUS) is cleared" | OPEN | the sources disagree; the RTL follows the data book (held until IP clears). Needs silicon |
| 19 | bit port ORE and IRF; output port IRF | TM 2-9 (PS0112): "As a bit port, ORE is forced to 1 unless OR-PEV pattern match mode is specified--in which case ORE is forced to 0"; IRF "If the port is an output port or a bit port, this bit is always forced to 0" | SPEC; a port in handshake mode with its enable 0 reads its stored handshake ORE and IRF | PACS/PBCS read and the port vector status. TestPins_IntPortVectorStatus, TestPins_HsOutputIRFReadsZero |
| 20 | base vector read with MIE = 1 | TM 5-3/5-4: "When MIE = 1, reading the base vector register always includes status, independent of the state of the VIS bit"; MIE = 0 reads the unmodified base | SPEC for the port vectors; INFERRED for the C/T vector | a port vector always reads with its status. The C/T vector reads with the status of the highest C/T requesting (IE and IP), and unmodified when none does, against TM 5-3 "always includes status": the sources give no status code for that case. TestPins_IntVectorReadStatus |
| 21 | pattern input of an output bit | DB p.681: "Output bits used in the pattern-match logic are internally sampled before the invert/noninvert logic"; TM 3-2 the same | SPEC; INFERRED: sampled on the /AS clock like the inputs, and with EOE the C/T output is the value output | TestPins_PatternOutputBit |
| 22 | C/T enable clear | TM 2-5: cleared, the C/T "is put into an initialized state: its IP cannot be set (however, if IP was already set, clearing CT1E does not clear IP), the Count In Progress (CIP) flag is cleared, Read Counter Control (RCC) is forced to 0, and all trigger inputs are ignored"; TM 6-2: the enables "terminate any countdown sequence in progress, inhibit the counter/timer from being triggered, and force the counter output to 0" | SPEC; INFERRED: the count is kept, a held end-of-count error is dropped, a Set IP command still sets IP (the less literal reading of "its IP cannot be set"), the forced Low output is an edge to a linked C/T 2; TCB loads the time constant at once (DB p.682 Fig 10 leaves it open), also assumed by TestPins_CounterExternalCountRCC | TestPins_CTEnableClearInitializes |
| 23 | port enable clear, catchers | TM 2-5 (PBE): "holds all 1's catchers in a transparent condition", PAE and PCE the same; TM 6-2: "hold the 1's catchers in a reset condition" | SPEC: caught 1s cleared and none caught while the enable is 0 | TestPins_PortEnableClearCatchers |
| 24 | PCE and the A/B handshakes | TM 2-5 (PCE): "while this bit is cleared to 0, the handshake logic for Ports A and B is forced into an idle state and the internal Acknowledge Input (ACKIN) signal is forced High"; TM 6-2 the same; TM 2-5 / DB p.684: a disabled Port C floats its lines | SPEC: no step, ACKIN High inside (an interlock wait ends as on a rise), Port C lines and /WAIT off, so a write to a full output port completes and replaces the Output register (DB p.684: "REQUEST and WAIT cannot be asserted"); INFERRED: the handshake keeps its bytes and state and resumes when PCE is set; an ACKIN pin Low then reads as a fall for interlocked and strobed ports, not for a pulsed one (C/T 3 sees no trigger edge); clearing PCE during a pulsed output's C/T 3 pulse also stops C/T 3, so the held handshake can stall. CONFLICT, for the bidirectional batch: the idle handshake still moves the Buffer up on a CPU read and can raise IP, and the deskew count keeps running, against TM 6-2 ("IPs cannot be set" before the enable) | TestPins_HsPCEIdle, TestPins_HsPCEClearHolds, TestPins_HsPCEAckRiseInput, TestPins_HsPCEAckRiseOutput, TestPins_HsPCEWaitInhibit, TestPins_HsPCEAckLowAtEnable |
| 25 | bidirectional port, static direction | TM 3-18 to 3-21 (PDF 46-49): IN//OUT on PC0 sets the direction; read gives the Input register and write fills the Output register in either direction; IP cleared only by command, the registers held until accessed and IP clear "in any order"; Special REQUEST by IN//OUT; DB p.679 | SPEC; INFERRED: IN//OUT taken at the step through Port C polarity; the port starts as input, so IN//OUT Low at the first step sets IP for the empty Output register; the held access completes at the first step after IP clears; a write waits for any IP, a read while running as output acts at once; a disabled port starts again as input | TestPins_HsBidirInput, TestPins_HsBidirInputPattern, TestPins_HsBidirOutput, TestPins_HsBidirSpecialRequest, TestPins_HsBidirSpecialRequestLow, TestPins_HsBidirStrobed, TestPins_HsBidirReenable |
| 26 | bidirectional direction changes, master mode | TM 3-19 3.4.4.2: input to output waits for the Buffer and input IPs, RFD//DAV forced High, then IP if the Output register is empty; TM 3-20 3.4.4.4: output to input floats the drivers and loses the Buffer byte; a full Input register interrupts once the output IP is cleared; TM 3-18: PC0 an output makes a master | SPEC; INFERRED: the wait is on any IP; the owed input IP is dropped if the Input register is read first; IMO blocks both automatic IPs; /DAV starts High and an interlock wait survives the turn; a master reads its direction from the PC0 pin | TestPins_HsBidirTurnToOutput, TestPins_HsBidirTurnToInput, TestPins_HsBidirTurnSingleBuffered, TestPins_HsBidirTurnAckinLow, TestPins_HsBidirMaster |
| 27 | bidirectional /WAIT | TM 3-21 3.4.5.2: /WAIT on reading an empty Input register or writing a full Output register | SPEC; INFERRED: input /WAIT acts on reads only, output /WAIT on writes only | TestPins_HsBidirWait, TestPins_HsBidirOutputWait |

## Known gaps

* Rows 7, 13, 15, 18 OPEN; rows 4, 20 (C/T vector), 21 (clock, EOE), 22 (count, error, Set IP), 24 (held state), 25 (step, start, held access), 26 (any IP holds the turn, master direction), 27 (/WAIT access) INFERRED; row 8's sub-count trigger residual.
* A port vector read in the sample of an /AS rise shows status one step older than the command/status register read in that sample.
* 53 partial vectors are compared only up to their `X partial` line; the
  hand-written vectors check the behaviour they stop short of.
* No final-register check (`F REGS` is informational): no test pokes state,
  and a register check would bind the harness to RTL names.
