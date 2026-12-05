package midas
package models

import chisel3._
import chisel3.util._

import org.chipsalliance.cde.config.Parameters

import junctions.NastiKey
import midas.widgets._

import firesim.lib.nasti._

/** =============================================================================
  * HBM2 (JESD235) memory timing model for FASED
  * =============================================================================
  *
  * Models `maxChannels` (default 1) fully independent HBM2 channels, each
  * operating in pseudo-channel (PC) mode with its own first-ready FCFS memory
  * access scheduler. Structurally this borrows from FirstReadyFCFSModel, with
  * the DDR3 rank/bank hierarchy replaced by the JESD235 hierarchy:
  *
  *   - Channels are the top of the JESD235 hierarchy and share *nothing*
  *     electrically: each channel has its own command buses, bank state,
  *     bank-group/PC timing trackers, refresh state, reference window,
  *     scheduler, and completion pipes (one HBMChannelScheduler instance per
  *     channel). The only shared structures are the AXI4 front-end
  *     transaction queue that dispatches decoded requests to their target
  *     channel (one request per cycle -- the input-bandwidth limit of the
  *     single AXI4 port) and the response arbiters that merge per-channel
  *     completions back onto the AXI4 R/B channels. Which address bits
  *     select the channel is runtime-programmable (chAddr); the default is
  *     a contiguous partition of the physical address space, with the
  *     channel index in the bits directly above one channel's capacity.
  *
  *   - Pseudo-channels take the structural place of ranks. Each PC has
  *     independent bank state and an independent data bus, so there is no
  *     rank-to-rank data-bus switching penalty (tRTRS) between PCs.
  *
  *   - The channel has *two* command buses, mirroring JESD235's split
  *     row (R[6:0]) and column (C[8:0]) buses: one row command (ACT / PRE /
  *     REF / REFSB) and one column command (RD / WR) may issue in the same
  *     cycle. An ACT occupies the row bus for two cycles (JESD235 ACTs are
  *     two-frame commands).
  *
  *   - Bank groups add the JESD235 short/long timing split. Same-bank-group
  *     accesses are constrained by the *long* parameters (tCCDL, tRRDL,
  *     tWTRL), different-bank-group accesses by the *short* ones (tCCDS,
  *     tRRDS, tWTRS).
  *
  *   - Row-to-column delay is asymmetric: tRCDRD for reads, tRCDWR for
  *     writes.
  *
  *   - The read-to-write turnaround is enforced at pseudo-channel scope as
  *     nCL + nBL + 2 - nCWL, per JESD235.
  *
  *   - Refresh is runtime-selectable between all-bank refresh (REFab,
  *     default) and per-bank refresh (REFSB). In REFSB mode one bank is
  *     refreshed per tREFI/16 interval in round-robin order; only the
  *     refreshed bank is blocked (for tRFCSB) while the other banks keep
  *     serving traffic. REFSB commands count toward the tFAW window and are
  *     spaced by tRREFD, per JESD235.
  *
  *   - Optionally (refsbIdleFirst), each owed REFSB goes to a bank of the
  *     current set that is idle instead of to the next bank in round-robin
  *     order, and up to refsbMaxPostponed owed REFSBs may wait for such a
  *     bank. JESD270-4A 6.3.2.5: REFpb may address the banks of a set in any
  *     order, a bank may not be refreshed again until its set completes, no
  *     REFpb may follow the last one of a set within tRFCpb, at most 9 x
  *     tREFI may pass between refreshes of one bank, and at most 9 REFpb may
  *     go to one bank within tREFI. refsbMaxPostponed is capped at six sets:
  *     a bank then waits at most (2 x banks - 1 + 6 x banks + 1) x tREFI /
  *     banks = 8 x tREFI, and a catch-up refreshes it at most 7 times within
  *     tREFI. refsbIdleAge additionally lets an open bank with no pending
  *     reference and no command for that many cycles take an owed REFSB
  *     (it is precharged first); the choice is dropped if a reference for
  *     the bank arrives before the REFSB issues. refsbYield ranks REFSBs
  *     that are not yet overdue, and their precharges, below demand ACT and
  *     PRE. refsbLRU picks, among the candidate banks, the one with the
  *     longest time since its last command instead of the lowest index.
  *     refsbAgeScale halves the refsbIdleAge threshold for each full set of
  *     owed REFSBs. refsbLRU picks the bank with the longest time since its last
  *     command, instead of the lowest index, whenever an open bank is chosen
  *     for refresh. refsbAgeScale halves the refsbIdleAge threshold for each
  *     full set of owed REFSBs.
  *
  *   - Optionally (bankXorHash), the bank index is XORed with the row
  *     address folded to the bank-index width (permutation-based page
  *     interleaving). For any one row this permutes the banks, so the
  *     address map stays one-to-one; streams whose bases differ only in row
  *     bits stop landing in the same bank.
  *
  * All timing parameters are runtime-programmable registers (in units of the
  * memory controller clock, like all FASED timings), so alternate timing
  * tables -- e.g. the PARE table -- can be loaded from a runtime config
  * without regenerating the FPGA image.
  */

/** Organization of the modeled HBM2 stack in pseudo-channel mode.
  *
  * @param maxPseudoChannels
  *   pseudo channels per channel (2 in HBM2 PC mode)
  * @param maxBankGroups
  *   bank groups per pseudo channel (4 in HBM2)
  * @param banksPerGroup
  *   banks per bank group (4 in HBM2)
  * @param channelSize
  *   bytes of addressable storage modeled *per channel*. Like
  *   DramOrganizationParams.dramSize this is an upper bound used to size
  *   address registers; the actual decode is runtime-programmable.
  * @param maxChannels
  *   independent HBM channels modeled by one HBMModel instance. Each channel
  *   gets its own scheduler and complete timing state (see HBMModel header).
  *   The total modeled capacity is maxChannels * channelSize.
  * @param sidBits
  *   stack-ID (SID) bits among the bank-group bits: the top sidBits of the
  *   model's bank-group index (JESD235D Table 5: 1 for 8-High stacks, whose
  *   32 banks are SID, BA[3:0] in groups A-D / E-H). Reads to a different SID
  *   are spaced by tCCDR. 0 = no SID.
  */
case class HBMOrganizationParams(
  maxPseudoChannels: Int,
  maxBankGroups:     Int,
  banksPerGroup:     Int,
  channelSize:       BigInt,
  maxChannels:       Int = 1,
  lineBits:          Int = 8,
  sidBits:           Int = 0,
  // JESD238B.01 (HBM3) protocol differences, see HBM3Timings and the hbm3 branches below. false = JESD235 (HBM2) behaviour.
  hbm3:              Boolean = false,
) {
  require(isPow2(maxPseudoChannels) && maxPseudoChannels >= 2)
  require(isPow2(maxBankGroups))
  require(isPow2(banksPerGroup))
  require(isPow2(channelSize))
  require(isPow2(maxChannels) && maxChannels >= 1)
  require(sidBits >= 0 && sidBits < log2Up(maxBankGroups))
  def maxBanks   = maxBankGroups * banksPerGroup // banks per pseudo channel
  def bankBits   = log2Up(maxBanks)
  def bankGroupBits = log2Up(maxBankGroups)
  def pcBits     = log2Up(maxPseudoChannels)
  def rowBits    = log2Ceil(channelSize) - lineBits
  def maxRows    = 1 << rowBits
  def chBits     = log2Ceil(maxChannels) // 0 when single-channel
  def sidOfGroup(group: Int): Int = group >> (bankGroupBits - sidBits)
}

/** Width of HBM timing registers and of every state element that stores or
  * compares against them (DownCounters, the tFAW window queue, the truncated
  * tCycle used for tFAW bookkeeping, and the backend latency path).
  *
  * The stock DDR3 model uses maxDRAMTimingBits = 7, which is too narrow for
  * HBM: tRFCab @ tCK = 833 ps is already 421 CK, and alternate tables (e.g.
  * PARE) may program larger values into *any* field. 16 bits accommodates
  * every JESD235 timing at HBM2 clocks with ample headroom, and keeps all
  * modular-arithmetic comparisons (tCycle + t === tCycle') consistent as
  * long as every programmed timing fits in 16 bits.
  */
trait HasHBMTimingConstants {
  val hbmTimingBits = 16
}

/** Limits of the idle-first REFSB policy (see the HBMModel header). */
object HBMRefreshPolicy {
  def maxPostponed(key: HBMOrganizationParams): Int = 6 * key.maxBanks
  def maxPostponedBits(key: HBMOrganizationParams): Int = log2Ceil(maxPostponed(key) + 1)
  val idleAgeBits = 12
}

/** Named HBM2 timing tables, in units of the controller clock (CK).
  *
  * The HBM2 speed grades follow JESD235B/D; secondary parameters (tRRD, tFAW,
  * tRFC, tRFCSB, tRREFD, tREFI) are resolved from their ns specs at the
  * corresponding tCK (1250 ps / 1000 ps / 833 ps).
  *
  * PARE is a placeholder that currently aliases HBM2-2400: the real PARE
  * timing table should be dropped in here once it is provided.
  */
object HBMTimingTables {
  val hbm2_2400: Map[String, BigInt] = Map(
    "tCAS"   -> 17, // nCL
    "tCWD"   -> 6,  // nCWL
    "tBL"    -> 2,  // nBL (BL4 over DDR)
    "tCMD"   -> 1,
    "tCCDS"  -> 2,
    "tCCDL"  -> 4,
    "tRRDS"  -> 5,  // 4 ns @ 833 ps
    "tRRDL"  -> 5,
    "tFAW"   -> 19, // 15 ns
    "tWTRS"  -> 8,
    "tWTRL"  -> 10,
    "tRCDRD" -> 17,
    "tRCDWR" -> 14,
    "tRP"    -> 17,
    "tRAS"   -> 40,
    "tRC"    -> 57,
    "tRTP"   -> 6,  // nRTPL
    "tWR"    -> 19,
    "tREFI"  -> 4682, // 3.9 us
    "tRFC"   -> 421,  // 350 ns (8Gb per-PC density)
    "tRFCSB" -> 193,  // 160 ns (8Gb, per-bank refresh); ceil(160000/833)
    "tRREFD" -> 10,   // 8 ns
  ).map { case (k, v) => k -> BigInt(v) }

  val hbm2_2000: Map[String, BigInt] = Map(
    "tCAS"   -> 14,
    "tCWD"   -> 5,
    "tBL"    -> 2,
    "tCMD"   -> 1,
    "tCCDS"  -> 2,
    "tCCDL"  -> 4,
    "tRRDS"  -> 4,
    "tRRDL"  -> 4,
    "tFAW"   -> 15,
    "tWTRS"  -> 6,
    "tWTRL"  -> 8,
    "tRCDRD" -> 14,
    "tRCDWR" -> 12,
    "tRP"    -> 14,
    "tRAS"   -> 34,
    "tRC"    -> 48,
    "tRTP"   -> 5,
    "tWR"    -> 16,
    "tREFI"  -> 3900,
    "tRFC"   -> 350,
    "tRFCSB" -> 160,
    "tRREFD" -> 8,
  ).map { case (k, v) => k -> BigInt(v) }

  val hbm2_1600: Map[String, BigInt] = Map(
    "tCAS"   -> 10,
    "tCWD"   -> 4,
    "tBL"    -> 2,
    "tCMD"   -> 1,
    "tCCDS"  -> 2,
    "tCCDL"  -> 4,
    "tRRDS"  -> 4,
    "tRRDL"  -> 4,
    "tFAW"   -> 12,
    "tWTRS"  -> 5,
    "tWTRL"  -> 6,
    "tRCDRD" -> 10,
    "tRCDWR" -> 8,
    "tRP"    -> 10,
    "tRAS"   -> 24,
    "tRC"    -> 34,
    "tRTP"   -> 4,
    "tWR"    -> 12,
    "tREFI"  -> 3120,
    "tRFC"   -> 280,
    "tRFCSB" -> 128,
    "tRREFD" -> 7,
  ).map { case (k, v) => k -> BigInt(v) }

  // TODO(PARE): replace with the real PARE timing table when it is provided.
  val pare: Map[String, BigInt] = hbm2_2400

  /** HBM4 at 8.0 Gbps/pin, tCK = 0.5 ns (JESD270-4A Table 107).
    *
    * Printed by the standard: tCCDS = 2, tCCDL = max(4, 2.5 ns/tCK) = 5,
    * tRREFD = max(3 CK, 8 ns) = 16, tRFCSB = 280 ns = 560, tRFC = 450 ns = 900
    * (32 Gb 8-high), tREFI = 3.9 us = 7800.
    *
    * Table 99 IDD example, explicitly not a minimum: tRAS = 33 ns = 66,
    * tRP = 15 ns = 30, tRC = 48 ns = 96.
    *
    * Not printed (Table 108 minimum is "-"). Held at the HBM2-2000
    * nanosecond value and converted at 0.5 ns: tCAS 14 ns = 28, tCWD 5 ns = 10,
    * tRCDRD 14 ns = 28, tRCDWR 12 ns = 24, tRRDS/tRRDL 4 ns = 8, tFAW 15 ns = 30,
    * tWTRS 6 ns = 12, tWTRL 8 ns = 16, tRTP 5 ns = 10, tWR 16 ns = 32.
    * tBL and tCMD are the model's burst and command slots, not a new HBM4 bus.
    */
  val hbm4_8000: Map[String, BigInt] = Map(
    "tCAS"   -> 28,
    "tCWD"   -> 10,
    "tBL"    -> 2,
    "tCMD"   -> 1,
    "tCCDS"  -> 2,
    "tCCDL"  -> 5,
    "tRRDS"  -> 8,
    "tRRDL"  -> 8,
    "tFAW"   -> 30,
    "tWTRS"  -> 12,
    "tWTRL"  -> 16,
    "tRCDRD" -> 28,
    "tRCDWR" -> 24,
    "tRP"    -> 30,
    "tRAS"   -> 66,
    "tRC"    -> 96,
    "tRTP"   -> 10,
    "tWR"    -> 32,
    "tREFI"  -> 7800,
    "tRFC"   -> 900,
    "tRFCSB" -> 560,
    "tRREFD" -> 16,
  ).map { case (k, v) => k -> BigInt(v) }

  /** HBM3-6400 (JESD238B.01), values in nCK at tCK = 0.625 ns: one model cycle = one HBM3 CK.
    * Printed by the standard: tCCDS 2, tCCDL Max(4, 2.5 ns/tCK) = 4, tRREFD MAX(3 tCK, 8 ns) = 13, tREFI 3.9 us = 6240,
    * tRFCab 350 ns = 560 (16 Gb/die 8-High), tRFCpb 200 ns = 320 (Table 93, p.178-180). JEDEC prints no minimum for the
    * core array timings (Table 93 '-' cells): those are the Ramulator2 HBM3_6400Mbps preset (labelled there as estimates),
    * so that both simulators run the same device. tBL / tCMD are the model's burst and command slots.
    * Generated from paper/DATA/hbm3_20261203/timing/hbm3_timing_sets.json (native6400_8h). tRTW and tPPD: HBM3Timings.
    */
  val hbm3_6400: Map[String, BigInt] = Map(
    "tCAS" -> 20, "tCWD" -> 10, "tBL" -> 2, "tCMD" -> 1, "tCCDS" -> 2, "tCCDL" -> 4, "tRRDS" -> 4, "tRRDL" -> 5,
    "tFAW" -> 24, "tWTRS" -> 7, "tWTRL" -> 10, "tRCDRD" -> 31, "tRCDWR" -> 15, "tRP" -> 26, "tRAS" -> 45, "tRC" -> 71,
    "tRTP" -> 9, "tWR" -> 33, "tREFI" -> 6240, "tRFC" -> 560, "tRFCSB" -> 320, "tRREFD" -> 13,
  ).map { case (k, v) => k -> BigInt(v) }

  /** The same HBM3 device run with a 1 GHz CK (4.0 Gbps; fCK min is 50 MHz, Table 92 p.174): nCK parameters stay in nCK,
    * ns parameters are ceil(ns) of the hbm3_6400 values (ck1000_8h in hbm3_timing_sets.json).
    */
  val hbm3_ck1000: Map[String, BigInt] = Map(
    "tCAS" -> 13, "tCWD" -> 7, "tBL" -> 2, "tCMD" -> 1, "tCCDS" -> 2, "tCCDL" -> 4, "tRRDS" -> 3, "tRRDL" -> 4,
    "tFAW" -> 15, "tWTRS" -> 5, "tWTRL" -> 7, "tRCDRD" -> 20, "tRCDWR" -> 10, "tRP" -> 17, "tRAS" -> 29, "tRC" -> 46,
    "tRTP" -> 6, "tWR" -> 21, "tREFI" -> 3900, "tRFC" -> 350, "tRFCSB" -> 200, "tRREFD" -> 8,
  ).map { case (k, v) => k -> BigInt(v) }

  // _1 = table, _2 = long name shown in interactive selection (positional: append only)
  val grades = Seq(
    (hbm2_2400 -> "HBM2-2400 (JESD235, tCK = 833 ps)"),
    (hbm2_2000 -> "HBM2-2000 (JESD235, tCK = 1000 ps)"),
    (hbm2_1600 -> "HBM2-1600 (JESD235, tCK = 1250 ps)"),
    (pare      -> "PARE (PLACEHOLDER -- currently aliases HBM2-2400)"),
    (hbm4_8000 -> "HBM4-8000 (JESD270-4A printed values; blank core timings filled from HBM2-2000 ns and Table 99)"),
    (hbm3_6400 -> "HBM3-6400 (JESD238B.01; tCK = 625 ps; core timings = Ramulator2 HBM3_6400Mbps preset)"),
    (hbm3_ck1000 -> "HBM3 at a 1 GHz CK (4.0 Gbps; ns timings of HBM3-6400 rounded up to 1 ns)"),
  )
}

/** Runtime-programmable HBM2 timing registers, in controller-clock units.
  * Defaults correspond to HBM2-2400 (the project reference table).
  */
class HBMProgrammableTimings
    extends Bundle
    with HasDRAMMASConstants
    with HasHBMTimingConstants
    with HasProgrammableRegisters
    with HasConsoleUtils {
  val tCAS   = UInt(hbmTimingBits.W)
  val tCWD   = UInt(hbmTimingBits.W)
  val tBL    = UInt(hbmTimingBits.W)
  val tCMD   = UInt(hbmTimingBits.W)
  val tCCDS  = UInt(hbmTimingBits.W)
  val tCCDL  = UInt(hbmTimingBits.W)
  val tRRDS  = UInt(hbmTimingBits.W)
  val tRRDL  = UInt(hbmTimingBits.W)
  val tFAW   = UInt(hbmTimingBits.W)
  val tWTRS  = UInt(hbmTimingBits.W)
  val tWTRL  = UInt(hbmTimingBits.W)
  val tRCDRD = UInt(hbmTimingBits.W)
  val tRCDWR = UInt(hbmTimingBits.W)
  val tRP    = UInt(hbmTimingBits.W)
  val tRAS   = UInt(hbmTimingBits.W)
  val tRC    = UInt(hbmTimingBits.W)
  val tRTP   = UInt(hbmTimingBits.W)
  val tWR    = UInt(hbmTimingBits.W)
  val tREFI  = UInt(hbmTimingBits.W)
  val tRFC   = UInt(hbmTimingBits.W)
  val tRFCSB = UInt(hbmTimingBits.W)
  val tRREFD = UInt(hbmTimingBits.W)

  val registers = Seq(
    tCAS   -> RuntimeSetting(17, "CAS (read) latency, nCL"),
    tCWD   -> RuntimeSetting(6, "Write latency, nCWL"),
    tBL    -> RuntimeSetting(2, "Burst duration in CK, nBL"),
    tCMD   -> RuntimeSetting(1, "Command transport time"),
    tCCDS  -> RuntimeSetting(2, "CAS-to-CAS delay, different bank group (tCCDS)"),
    tCCDL  -> RuntimeSetting(4, "CAS-to-CAS delay, same bank group (tCCDL)"),
    tRRDS  -> RuntimeSetting(5, "ACT-to-ACT delay, different bank group (tRRDS)"),
    tRRDL  -> RuntimeSetting(5, "ACT-to-ACT delay, same bank group (tRRDL)"),
    tFAW   -> RuntimeSetting(19, "Four-activate window (tFAW)"),
    tWTRS  -> RuntimeSetting(8, "Write-to-read turnaround, different bank group (tWTRS)"),
    tWTRL  -> RuntimeSetting(10, "Write-to-read turnaround, same bank group (tWTRL)"),
    tRCDRD -> RuntimeSetting(17, "ACT-to-read delay (tRCDRD)"),
    tRCDWR -> RuntimeSetting(14, "ACT-to-write delay (tRCDWR)"),
    tRP    -> RuntimeSetting(17, "Row precharge delay (tRP)"),
    tRAS   -> RuntimeSetting(40, "Row access strobe delay (tRAS)"),
    tRC    -> RuntimeSetting(57, "Row cycle time (tRC)"),
    tRTP   -> RuntimeSetting(6, "Read-to-precharge delay (tRTPL)"),
    tWR    -> RuntimeSetting(19, "Write recovery time (tWR)"),
    tREFI  -> RuntimeSetting(4682, "Refresh interval (tREFI); 0 disables refresh"),
    tRFC   -> RuntimeSetting(421, "Refresh cycle time, all-bank (tRFCab)"),
    tRFCSB -> RuntimeSetting(193, "Refresh cycle time, single-bank (tRFCSB)"),
    tRREFD -> RuntimeSetting(10, "REFSB-to-REFSB / ACT-to-REFSB delay (tRREFD)"),
  )

  def setTimingTable(table: Map[String, BigInt]): Unit = {
    registers.foreach { case (elem, reg) => reg.set(table(getName(elem))) }
  }
}

/** Registers that exist only with HBMOrganizationParams.hbm3 (JESD238B.01), in controller-clock units like every FASED timing.
  * tRTW: READ to WRITE, same pseudo channel. JESD235 fixes it at RL + BL/4 + 2 - WL; JESD238B.01 Table 93 Note 18 (p.181) defines
  * tRTW(min) = RU[(RL + BL/4 - WL + 0.5) tCK + tWDQS2DQ_O(max) - tWDQS2DQ_I(min)], a system turnaround that depends on the bin.
  * tPPD: PRECHARGE to PRECHARGE (PREpb / PREab), same pseudo channel, 2 nCK (Table 93 p.178; p.55).
  */
class HBM3Timings extends Bundle with HasHBMTimingConstants with HasProgrammableRegisters with HasConsoleUtils {
  val tRTW = UInt(hbmTimingBits.W)
  val tPPD = UInt(hbmTimingBits.W)
  val registers = Seq(
    tRTW -> RuntimeSetting(17, "READ to WRITE turnaround, same PC (tRTW, JESD238B.01 Table 93 Note 18)", min = 1),
    tPPD -> RuntimeSetting(2, "PRECHARGE to PRECHARGE, same PC (tPPD)", min = 1),
  )
}

abstract class HBMBaseConfig extends BaseConfig with HasDRAMMASConstants {
  def hbmKey:     HBMOrganizationParams
  def backendKey: DRAMBackendKey
}

case class HBMSplitQueueParams(readDepth: Int, writeDepth: Int)

/** Runtime knobs of the split read / write queues. Counts are per pseudo channel unless noted. */
class HBMSplitRegs(val key: HBMSplitQueueParams) extends Bundle with HasProgrammableRegisters with HasConsoleUtils {
  val readDepth   = UInt(log2Ceil(key.readDepth + 1).W)  // whole channel
  val writeDepth  = UInt(log2Ceil(key.writeDepth + 1).W) // whole channel
  val wrHigh      = UInt(log2Ceil(key.writeDepth + 1).W)
  val wrLow       = UInt(log2Ceil(key.writeDepth + 1).W)
  val batchMax    = UInt(16.W)
  val batchMin    = UInt(16.W)
  val timeout     = UInt(16.W)
  val idleWait    = UInt(16.W)
  val idleDrain   = Bool()
  val channelScope = Bool()
  val posted      = Bool()
  val preOpen     = Bool()

  val registers = Seq(
    readDepth    -> RuntimeSetting(key.readDepth, "Read queue depth", min = 1),
    writeDepth   -> RuntimeSetting(key.writeDepth, "Write queue depth", min = 1),
    wrHigh       -> RuntimeSetting(key.writeDepth * 3 / 8, "Drain at this many writes", min = 1),
    wrLow        -> RuntimeSetting(key.writeDepth / 8, "Stop draining at this many writes"),
    batchMax     -> RuntimeSetting(0, "Maximum writes per drain while reads wait (0 = no limit)"),
    batchMin     -> RuntimeSetting(1, "Minimum writes per drain while reads wait", min = 1),
    timeout      -> RuntimeSetting(0, "Drain when writes have waited this long without a write CAS (0 = off)"),
    idleWait     -> RuntimeSetting(0, "Cycles without reads before an idle drain"),
    idleDrain    -> RuntimeSetting(1, "Drain when no reads are pending"),
    channelScope -> RuntimeSetting(0, "1 = counts and mode per channel, 0 = per pseudo channel"),
    posted       -> RuntimeSetting(0, "1 = acknowledge a write when it enters the write queue"),
    preOpen      -> RuntimeSetting(0, "1 = the waiting direction may open banks the active one does not need"),
  )
}

case class HBMModelConfig(
  hbmKey:                HBMOrganizationParams,
  schedulerWindowSize:   Int,
  transactionQueueDepth: Int,
  // hbmTimingBits-wide backend so (tCAS + backendLatency) cannot truncate in
  // the DynamicLatencyPipe when large timing tables are programmed at runtime.
  // Eight completion entries prevent the default four-entry backend from
  // limiting a 32-byte-CAS / 8-byte-per-cycle AXI port below its own bandwidth:
  // four reads / (tCAS 17 + backend 2) = 6.74 bytes/cycle. The backend is an
  // emulator completion resource, not an HBM2 device queue-depth parameter.
  backendKey:            DRAMBackendKey = DRAMBackendKey(8, 8, 16),
  // When true, print one machine-parseable "HBMREQ,..." line per memory
  // transaction accepted by the scheduler (metasim only; adds no state and
  // no backpressure). See HBMModel.requestTrace below for the format.
  requestTrace:          Boolean = false,
  // Metasim only: per-CAS "HBMCAS" and periodic "HBMSTAT" lines (no state that affects scheduling).
  schedTrace:            Boolean = false,
  // Experiment (2026-11-30): separate read / write scheduling queues with per-PC write draining. None = the shared
  // window. The two depths are the elaborated maxima; schedulerWindowSize must be their sum.
  splitRW:               Option[HBMSplitQueueParams] = None,
  params:                BaseParams,
) extends HBMBaseConfig {
  splitRW.foreach(s => require(schedulerWindowSize == s.readDepth + s.writeDepth))
  def elaborate()(implicit p: Parameters): HBMModel = Module(new HBMModel(this))
}

class HBMMMRegIO(val cfg: HBMModelConfig) extends MMRegIO(cfg) with HasConsoleUtils {
  // Default address layout, LSB to MSB:
  //   [ line offset (6b) | lines-per-row (4b) | bank (4b, group in low bits)
  //     | pseudo channel (1b) | row ]
  // This gives a 1 KiB page per (PC, bank) and interleaves sequential rows
  // across bank groups.
  val bankAddr = Input(
    new ProgrammableSubAddr(
      maskBits      = cfg.hbmKey.bankBits,
      longName      = "Bank Address",
      defaultOffset = 10,
      defaultMask   = cfg.hbmKey.maxBanks - 1,
    )
  )

  val pcAddr = Input(
    new ProgrammableSubAddr(
      maskBits      = cfg.hbmKey.pcBits,
      longName      = "Pseudo Channel Address",
      defaultOffset = 10 + cfg.hbmKey.bankBits,
      defaultMask   = cfg.hbmKey.maxPseudoChannels - 1,
    )
  )

  val defaultRowOffset = 10 + cfg.hbmKey.bankBits + cfg.hbmKey.pcBits
  val rowAddr = Input(
    new ProgrammableSubAddr(
      maskBits      = cfg.hbmKey.rowBits,
      longName      = "Row Address",
      defaultOffset = defaultRowOffset,
      defaultMask   = (cfg.hbmKey.channelSize >> defaultRowOffset) - 1,
    )
  )

  // Channel select for multi-channel configurations. Only materialized when
  // maxChannels > 1 so single-channel runtime configs remain valid with no
  // new registers to program. The default is a contiguous partition of the
  // address space: the channel index lives in the bits directly above one
  // channel's capacity; both fields are runtime-programmable, so any other
  // contiguous-bit-slice mapping (e.g. finer-grained partitions for small
  // test footprints) can be selected without regenerating the design.
  val chAddr = if (cfg.hbmKey.maxChannels > 1) {
    Some(
      Input(
        new ProgrammableSubAddr(
          maskBits      = cfg.hbmKey.chBits,
          longName      = "Channel Address",
          defaultOffset = log2Ceil(cfg.hbmKey.channelSize),
          defaultMask   = cfg.hbmKey.maxChannels - 1,
        )
      )
    )
  } else {
    None
  }

  // Page policy 1 = open, 0 = closed
  val openPagePolicy = Input(Bool())
  // Refresh mode 1 = per-bank (REFSB), 0 = all-bank (REFab)
  val perBankRefresh = Input(Bool())
  // REFSB bank order 1 = an idle bank of the current set first, 0 = round-robin
  val refsbIdleFirst = Input(Bool())
  // Owed REFSBs that may wait for an idle bank (refsbIdleFirst only)
  val refsbMaxPostponed = Input(UInt(HBMRefreshPolicy.maxPostponedBits(cfg.hbmKey).W))
  // Cycles without a command after which an open bank counts as idle for
  // REFSB (refsbIdleFirst only); 0 = only precharged banks are idle
  val refsbIdleAge = Input(UInt(HBMRefreshPolicy.idleAgeBits.W))
  // 1 = REFSBs that are not overdue yield the row bus to demand ACT / PRE
  val refsbYield = Input(Bool())
  // REFSB bank choice 1 = least recently used candidate, 0 = lowest index
  val refsbLRU = Input(Bool())
  // 1 = refsbIdleAge is halved for each full set of owed REFSBs
  val refsbAgeScale = Input(Bool())
  // Bank index 1 = XOR-hashed with the folded row address, 0 = plain bit slice
  val bankXorHash = Input(Bool())
  // Additional latency added to read data beats after they leave the devices
  val backendLatency = Input(UInt(cfg.backendKey.latencyBits.W))

  val hbmTimings = Input(new HBMProgrammableTimings())
  // Seamless RD-to-RD delay between stack IDs (JESD235D tCCDR: vendor specific,
  // 2 to 4 nCK). Only materialized when the organization has SID bits, so the
  // register set of every other configuration is unchanged.
  val tCCDR = if (cfg.hbmKey.sidBits > 0) Some(Input(UInt(16.W))) else None
  // HBM3-only timing registers (JESD238B.01). Absent for HBM2, so its register set is unchanged.
  val hbm3Timings = if (cfg.hbmKey.hbm3) Some(Input(new HBM3Timings)) else None

  val schedulerWindowSize   = Input(UInt(log2Ceil(cfg.schedulerWindowSize).W))
  val transactionQueueDepth = Input(UInt(log2Ceil(cfg.transactionQueueDepth).W))

  // Command scheduling policy, see HBMSchedPolicy
  val schedPolicy = Input(UInt(HBMSchedPolicy.bits.W))
  // frfcfsCap: younger entries that may CAS ahead of the oldest entry
  val rowHitCap   = Input(UInt(HBMSchedPolicy.capBits.W))

  // Split read / write queue knobs (only materialized with cfg.splitRW)
  val split = cfg.splitRW.map(k => Input(new HBMSplitRegs(k)))

  // Read-only statistics (auto-profiled into memory_stats<N>.csv)
  val chStats    = Output(Vec(cfg.hbmKey.maxChannels, new HBMChannelStats(cfg.schedulerWindowSize)))
  val frontStats = Output(new HBMFrontEndStats(cfg.hbmKey.maxChannels))

  val registers = Seq(
    schedPolicy           -> RuntimeSetting(
      HBMSchedPolicy.frfcfs,
      "Scheduling policy (0 = FR-FCFS, 1 = FCFS, 2 = bank round-robin, 3 = FR-FCFS-Cap, 4 = strict FCFS)",
      max = Some(HBMSchedPolicy.strict),
    ),
    rowHitCap             -> RuntimeSetting(
      4,
      "FR-FCFS-Cap: row hits that may bypass the oldest request",
      max = Some((1 << HBMSchedPolicy.capBits) - 1),
    ),
    openPagePolicy        -> RuntimeSetting(1, "Open-Page Policy"),
    perBankRefresh        -> RuntimeSetting(0, "Per-bank refresh (1 = REFSB, 0 = all-bank REFab)"),
    backendLatency        -> RuntimeSetting(
      2,
      "Backend Latency",
      min = 1,
      max = Some(1 << (cfg.backendKey.latencyBits - 1)),
    ),
    schedulerWindowSize   -> RuntimeSetting(
      default = cfg.schedulerWindowSize,
      query   = "Reference queue depth",
      min     = 1,
      max     = Some(cfg.schedulerWindowSize),
    ),
    transactionQueueDepth -> RuntimeSetting(
      default = cfg.transactionQueueDepth,
      query   = "Transaction queue depth",
      min     = 1,
      max     = Some(cfg.transactionQueueDepth),
    ),
    refsbIdleFirst        -> RuntimeSetting(0, "REFSB to an idle bank first (1) or round-robin (0)"),
    refsbMaxPostponed     -> RuntimeSetting(
      0,
      "REFSBs that may be postponed for an idle bank",
      max = Some(HBMRefreshPolicy.maxPostponed(cfg.hbmKey)),
    ),
    refsbIdleAge          -> RuntimeSetting(
      0,
      "Idle cycles before an open bank may take an owed REFSB (0 = precharged banks only)",
      max = Some((1 << HBMRefreshPolicy.idleAgeBits) - 1),
    ),
    refsbYield            -> RuntimeSetting(0, "REFSBs that are not overdue yield to demand ACT / PRE"),
    refsbLRU              -> RuntimeSetting(0, "REFSB to the least recently used candidate bank (1) or the lowest index (0)"),
    refsbAgeScale         -> RuntimeSetting(0, "Halve the REFSB idle age for each full set owed"),
    bankXorHash           -> RuntimeSetting(0, "XOR the folded row address into the bank index"),
  ) ++ tCCDR.map(_ -> RuntimeSetting(2, "RD-to-RD delay between stack IDs (tCCDR)", min = 1))

  def requestSettings(): Unit = {
    Console.println(if (cfg.hbmKey.hbm3) "Configuring an HBM3 (JESD238B.01) First-Ready FCFS model" else "Configuring an HBM2 (JESD235) First-Ready FCFS model")
    val gradeIdx = requestSeqSelection(
      "Select an HBM timing table:",
      HBMTimingTables.grades.map(_._2),
    )
    hbmTimings.setTimingTable(HBMTimingTables.grades(gradeIdx)._1)
  }
}

// Scheduler entry: a decoded memory reference with HBM coordinates
class HBMEntry(nastiParams: NastiParameters, cfg: HBMBaseConfig)(implicit p: Parameters) extends Bundle {
  val xaction   = new TransactionMetaData(nastiParams)
  val rowAddr   = UInt(cfg.hbmKey.rowBits.W)
  // Bank address within a pseudo channel; the bank group lives in the low
  // bankGroupBits so that sequential row buffers interleave across groups.
  val bankAddr   = UInt(cfg.hbmKey.bankBits.W)
  val bankAddrOH = UInt(cfg.hbmKey.maxBanks.W)
  val pcAddr     = UInt(cfg.hbmKey.pcBits.W)
  val pcAddrOH   = UInt(cfg.hbmKey.maxPseudoChannels.W)

  val isReady = Bool() // Set when this entry hits in an open row buffer
  val mayPRE  = Bool() // Set when no other entries hit the same open row

  def bankGroupAddr:   UInt = bankAddr(cfg.hbmKey.bankGroupBits - 1, 0)
  def bankGroupAddrOH: UInt = UIntToOH(bankGroupAddr)

  def decode(from: XactionSchedulerEntry, mmReg: HBMMMRegIO): Unit = {
    val row  = WireInit(UInt(cfg.hbmKey.rowBits.W), mmReg.rowAddr.getSubAddr(from.addr))
    val bank = WireInit(UInt(cfg.hbmKey.bankBits.W), mmReg.bankAddr.getSubAddr(from.addr))
    xaction    := from.xaction
    bankAddr   := Mux(mmReg.bankXorHash, bank ^ RowFold(row, cfg.hbmKey.bankBits), bank)
    bankAddrOH := UIntToOH(bankAddr)
    rowAddr    := row
    pcAddr     := mmReg.pcAddr.getSubAddr(from.addr)
    pcAddrOH   := UIntToOH(pcAddr)
  }

  def addrMatch(pc: UInt, bank: UInt, row: Option[UInt] = None): Bool = {
    val rowHit = row.foldLeft(true.B)({ case (p, addr) => p && addr === rowAddr })
    pc === pcAddr && bank === bankAddr && rowHit
  }

  def wantPRE(): Bool = !isReady && mayPRE
  def wantACT(): Bool = !isReady
}

/** Runtime-selectable command scheduling policies (register schedPolicy). The window is age ordered (entry 0 oldest).
  *   - frfcfs (0): First-Ready FCFS. The oldest row hit takes the column bus; row commands go to the oldest entry that
  *     needs one. A row stays open while any queued entry hits it.
  *   - fcfs (1): column commands strictly in arrival order (only the oldest entry may CAS). Younger entries may still
  *     precharge / activate other banks ahead of time; the oldest may close a row younger entries hit.
  *   - bankRR (2): bank round-robin. Only the oldest entry of each (pseudo channel, bank) is eligible, with no row-hit
  *     preference: if it misses, the bank is precharged even when younger entries hit. The column and row buses each
  *     rotate over the eligible banks, starting after the bank they last served.
  *   - frfcfsCap (3): FR-FCFS, but once rowHitCap younger entries have taken the column bus ahead of the oldest entry,
  *     only the oldest may CAS (and it may close the row the younger hits need) until it issues.
  *   - strict (4): strict FCFS, the row bus also serves only the oldest entry.
  * 0-3 are Nicolas Rakela Herrera's policies (Rakanic/firesim hbm-radiance); 4 was 2/3 in the 2026-11 paper builds.
  */
object HBMSchedPolicy {
  val bits      = 3
  val capBits   = 8
  val frfcfs    = 0
  val fcfs      = 1
  val bankRR    = 2
  val frfcfsCap = 3
  val strict    = 4
}

// ============================================================================
// Bank state tracker
// ============================================================================
// Differences from the DDR3 BankStateTracker:
//   - split read/write column-access legality (tRCDRD vs tRCDWR)
//   - write recovery uses the explicit burst duration tBL
//   - REFSB support: a per-bank refresh occupies (only) this bank for tRFCSB

class HBMBankStateTrackerO(val key: HBMOrganizationParams) extends Bundle {
  import DRAMMasEnums._
  val canCASR = Output(Bool())
  val canCASW = Output(Bool())
  val canPRE  = Output(Bool())
  val canACT  = Output(Bool())
  val openRow = Output(UInt(key.rowBits.W))
  val state   = Output(Bool())
  // HBM3: a READ issued now may carry auto precharge (write recovery ends within tRTP)
  val canAutoPreRead = Output(Bool())

  def isRowHit(ref: HBMEntry): Bool = ref.rowAddr === openRow && state === bank_active
}

class HBMBankStateTrackerIO(val key: HBMOrganizationParams) extends Bundle {
  import DRAMMasEnums._
  val timings         = Input(new HBMProgrammableTimings)
  // HBM3: this cycle's PRE sits on the falling CK edge (after an ACT's second frame)
  val preLate         = Input(Bool())
  val selectedCmd     = Input(cmd_nop.cloneType)
  val autoPRE         = Input(Bool())
  val cmdRow          = Input(UInt(key.rowBits.W))
  val out             = new HBMBankStateTrackerO(key)
  val cmdUsesThisBank = Input(Bool())
}

class HBMBankStateTracker(key: HBMOrganizationParams)
    extends Module
    with HasDRAMMASConstants
    with HasHBMTimingConstants {
  import DRAMMasEnums._
  val io = IO(new HBMBankStateTrackerIO(key))

  val state       = RegInit(bank_idle)
  val openRowAddr = Reg(UInt(key.rowBits.W))

  val nextLegalPRE  = Module(new DownCounter(hbmTimingBits))
  val nextLegalACT  = Module(new DownCounter(hbmTimingBits))
  val nextLegalCASR = Module(new DownCounter(hbmTimingBits))
  val nextLegalCASW = Module(new DownCounter(hbmTimingBits))

  Seq(nextLegalPRE, nextLegalACT, nextLegalCASR, nextLegalCASW).foreach { mod =>
    mod.io.decr      := true.B
    mod.io.set.valid := false.B
    mod.io.set.bits  := DontCare
  }

  when(io.cmdUsesThisBank) {
    switch(io.selectedCmd) {
      is(cmd_act) {
        assert(io.out.canACT, "HBM Bank Timing Violation: Controller issued ACT command illegally")
        // JESD235 ACT is a two-frame command; the model issues (and stamps)
        // it on its first frame, but the DRAM registers it on the second.
        // ACT-relative bank timings therefore get +1 relative to the issue
        // cycle: RD at +(tRCDRD+1), WR at +(tRCDWR+1), PRE at +(tRAS+1).
        // ACT-to-ACT spacings (tRC here, tRRD/tFAW in the PC tracker) are
        // measured second-frame to second-frame, so the offsets cancel;
        // tRC is nonetheless programmed un-decremented so that the
        // REF/REFSB gate (canACT) also observes ACT-to-REF = tRC + 1,
        // making same-bank ACT-to-ACT conservative by one cycle.
        state                      := bank_active
        openRowAddr                := io.cmdRow
        nextLegalCASR.io.set.valid := true.B
        nextLegalCASR.io.set.bits  := io.timings.tRCDRD
        nextLegalCASW.io.set.valid := true.B
        nextLegalCASW.io.set.bits  := io.timings.tRCDWR
        nextLegalPRE.io.set.valid  := true.B
        nextLegalPRE.io.set.bits   := io.timings.tRAS
        nextLegalACT.io.set.valid  := true.B
        nextLegalACT.io.set.bits   := io.timings.tRC
      }
      is(cmd_casr) {
        assert(io.out.canCASR, "HBM Bank Timing Violation: Controller issued CASR command illegally")
        when(io.autoPRE) {
          state                     := bank_idle
          nextLegalACT.io.set.valid := true.B
          nextLegalACT.io.set.bits  := io.timings.tRTP + io.timings.tRP - 1.U
          if (key.hbm3) {
            // JESD238B.01 p.57 / Table 33: the auto precharge starts at the later of tRTP after the READ and the earliest legal
            // PRECHARGE of the bank (tRAS(min) after ACT, write recovery after an earlier WRITE): WR -> RDA needs WL + BL/4 + tWR.
            val autoPre = Mux(nextLegalPRE.io.current > io.timings.tRTP, nextLegalPRE.io.current, io.timings.tRTP)
            nextLegalACT.io.set.bits := autoPre + io.timings.tRP - 1.U
          }
        }.otherwise {
          nextLegalPRE.io.set.valid := true.B
          nextLegalPRE.io.set.bits  := io.timings.tRTP - 1.U
        }
      }
      is(cmd_casw) {
        assert(io.out.canCASW, "HBM Bank Timing Violation: Controller issued CASW command illegally")
        when(io.autoPRE) {
          state                     := bank_idle
          nextLegalACT.io.set.valid := true.B
          nextLegalACT.io.set.bits  := io.timings.tCWD + io.timings.tBL + io.timings.tWR +
            io.timings.tRP - 1.U
          if (key.hbm3) {
            // The auto precharge is also held until tRAS(min) after the ACT (JESD238B.01 p.57)
            val recov   = io.timings.tCWD + io.timings.tBL + io.timings.tWR
            val autoPre = Mux(nextLegalPRE.io.current > recov, nextLegalPRE.io.current, recov)
            nextLegalACT.io.set.bits := autoPre + io.timings.tRP - 1.U
          }
        }.otherwise {
          nextLegalPRE.io.set.valid := true.B
          nextLegalPRE.io.set.bits  := io.timings.tCWD + io.timings.tBL + io.timings.tWR - 1.U
        }
      }
      is(cmd_pre) {
        assert(io.out.canPRE, "HBM Bank Timing Violation: Controller issued PRE command illegally")
        state                     := bank_idle
        nextLegalACT.io.set.valid := true.B
        nextLegalACT.io.set.bits  := io.timings.tRP - 1.U
        if (key.hbm3) { when(io.preLate) { nextLegalACT.io.set.bits := io.timings.tRP } }
      }
      is(cmd_refsb) {
        assert(io.out.canACT, "HBM Bank Timing Violation: Controller issued REFSB to a non-idle bank")
        // Bank stays idle; it is simply unavailable for tRFCSB
        nextLegalACT.io.set.valid := true.B
        nextLegalACT.io.set.bits  := io.timings.tRFCSB - 1.U
      }
    }
  }

  // HBM3: cycles until this bank's write recovery (WL + BL + tWR after the last WRITE) has elapsed
  if (key.hbm3) {
    val wrRecov = Module(new DownCounter(hbmTimingBits))
    wrRecov.io.decr      := true.B
    wrRecov.io.set.valid := io.cmdUsesThisBank && io.selectedCmd === cmd_casw
    wrRecov.io.set.bits  := io.timings.tCWD + io.timings.tBL + io.timings.tWR - 1.U
    io.out.canAutoPreRead := wrRecov.io.current <= io.timings.tRTP
  } else {
    io.out.canAutoPreRead := true.B
  }
  io.out.canCASR := (state === bank_active) && nextLegalCASR.io.idle // Controller must check rowAddr
  io.out.canCASW := (state === bank_active) && nextLegalCASW.io.idle // Controller must check rowAddr
  io.out.canPRE  := (state === bank_active) && nextLegalPRE.io.idle
  io.out.canACT  := (state === bank_idle) && nextLegalACT.io.idle
  io.out.state   := state
  io.out.openRow := openRowAddr
}

// ============================================================================
// Pseudo-channel state tracker
// ============================================================================
// Owns:
//   - per-bank state (HBMBankStateTracker instances)
//   - per-bank-group CAS/ACT legality (long timings: tCCDL, tRRDL, tWTRL)
//   - pseudo-channel-scope CAS/ACT legality (short timings: tCCDS, tRRDS,
//     tWTRS; read-write turnarounds; tFAW)
//   - refresh state: all-bank (tREFI/tRFCab) or per-bank (tREFI/16, tRFCSB,
//     tRREFD, round-robin bank pointer)
//
// The tracker sees both command buses: one row command (ACT/PRE/REF/REFSB)
// and one column command (CASR/CASW) may target this PC in the same cycle,
// as long as they target different banks (the model's scheduler guarantees
// this). There are no cross-PC timing constraints: pseudo channels have
// separate data buses and (in this model) separate row/column bus slots.

class HBMPseudoChannelStateTrackerO(val key: HBMOrganizationParams) extends Bundle {
  import DRAMMasEnums._
  val canCASR   = Output(Bool())
  val canCASW   = Output(Bool())
  val canACT    = Output(Bool())
  val canPRE    = Output(Bool())
  val canREF    = Output(Bool())
  val canREFSB  = Output(Bool())
  val wantREF   = Output(Bool())
  val refsbBank = Output(UInt(key.bankBits.W))
  // The wanted REFSB is not overdue and may wait behind demand ACT / PRE
  val refYields = Output(Bool())
  // HBM3: an owed, non-yielding REFpb waits only for ACT spacing; the scheduler holds new ACTs in this PC
  val refsbHoldACT = if (key.hbm3) Some(Output(Bool())) else None
  val state     = Output(rank_active.cloneType)
  val bgCanCASR = Vec(key.maxBankGroups, Output(Bool()))
  val bgCanCASW = Vec(key.maxBankGroups, Output(Bool()))
  val bgCanACT  = Vec(key.maxBankGroups, Output(Bool()))
  val banks     = Vec(key.maxBanks, Output(new HBMBankStateTrackerO(key)))
}

class HBMPseudoChannelStateTrackerIO(val key: HBMOrganizationParams)
    extends Bundle
    with HasDRAMMASConstants
    with HasHBMTimingConstants {
  import DRAMMasEnums._
  val timings          = Input(new HBMProgrammableTimings)
  val tCCDR            = if (key.sidBits > 0) Some(Input(UInt(hbmTimingBits.W))) else None
  val hbm3Timings      = if (key.hbm3) Some(Input(new HBM3Timings)) else None
  val perBankRefresh   = Input(Bool())
  val refsbIdleFirst   = Input(Bool())
  val refsbMaxPostponed = Input(UInt(HBMRefreshPolicy.maxPostponedBits(key).W))
  val refsbIdleAge     = Input(UInt(HBMRefreshPolicy.idleAgeBits.W))
  val refsbYield       = Input(Bool())
  val refsbLRU         = Input(Bool())
  val refsbAgeScale    = Input(Bool())
  // Banks of this PC with a pending reference in the scheduler window
  val bankBusy         = Input(UInt(key.maxBanks.W))
  // Split command buses: row commands (ACT/PRE/REF/REFSB) and column
  // commands (CASR/CASW) may arrive in the same cycle.
  val rowCmd           = Input(cmd_nop.cloneType)
  val colCmd           = Input(cmd_nop.cloneType)
  val rowCmdUsesThisPC = Input(Bool())
  val colCmdUsesThisPC = Input(Bool())
  val rowBankOH        = Input(UInt(key.maxBanks.W))
  val colBankOH        = Input(UInt(key.maxBanks.W))
  val rowBankGroupOH   = Input(UInt(key.maxBankGroups.W))
  val colBankGroupOH   = Input(UInt(key.maxBankGroups.W))
  val cmdRow           = Input(UInt(key.rowBits.W))
  val autoPRE          = Input(Bool())
  val preLate          = Input(Bool())
  val pc               = new HBMPseudoChannelStateTrackerO(key)
  // Truncated view of the model's 64-bit cycle counter, used only for
  // modular tFAW bookkeeping (tCycle + tFAW === tCycle', valid because
  // every timing fits in hbmTimingBits).
  val tCycle           = Input(UInt(hbmTimingBits.W))
}

class HBMPseudoChannelStateTracker(key: HBMOrganizationParams)
    extends Module
    with HasDRAMMASConstants
    with HasHBMTimingConstants {
  import DRAMMasEnums._

  val io = IO(new HBMPseudoChannelStateTrackerIO(key))
  val t  = io.timings

  // Pseudo-channel-scope legality (short / cross-bank-group constraints)
  val nextLegalPRE   = Module(new DownCounter(hbmTimingBits))
  val nextLegalACT   = Module(new DownCounter(hbmTimingBits))
  val nextLegalCASR  = Module(new DownCounter(hbmTimingBits))
  val nextLegalCASW  = Module(new DownCounter(hbmTimingBits))
  val nextLegalREFSB = Module(new DownCounter(hbmTimingBits))

  // Bank-group-scope legality (long / same-bank-group constraints)
  val bgNextLegalCASR = Seq.fill(key.maxBankGroups)(Module(new DownCounter(hbmTimingBits)))
  val bgNextLegalCASW = Seq.fill(key.maxBankGroups)(Module(new DownCounter(hbmTimingBits)))
  val bgNextLegalACT  = Seq.fill(key.maxBankGroups)(Module(new DownCounter(hbmTimingBits)))

  val refCounter = RegInit(0.U(hbmTimingBits.W))
  val state      = RegInit(rank_active)
  val wantREF    = RegInit(false.B)
  // HBM3, round-robin REFSB: count owed per-bank refreshes instead of a 1-bit request (none may be lost)
  val rrOwed     = if (key.hbm3) Some(RegInit(0.U((HBMRefreshPolicy.maxPostponedBits(key) + 1).W))) else None
  val refsbBank  = RegInit(0.U(key.bankBits.W))

  (Seq(nextLegalPRE, nextLegalACT, nextLegalCASR, nextLegalCASW, nextLegalREFSB) ++
    bgNextLegalCASR ++ bgNextLegalCASW ++ bgNextLegalACT).foreach { mod =>
    mod.io.decr      := true.B
    mod.io.set.valid := false.B
    mod.io.set.bits  := DontCare
  }

  // tFAW: at most 4 activates per PC in any tFAW window. REFSB commands
  // count toward the window (JESD235).
  val actLike   = io.rowCmdUsesThisPC && (io.rowCmd === cmd_act || io.rowCmd === cmd_refsb)
  val tFAWcheck = Module(new Queue(io.tCycle.cloneType, entries = 4))
  tFAWcheck.io.enq.valid := actLike
  tFAWcheck.io.enq.bits  := io.tCycle + t.tFAW
  tFAWcheck.io.deq.ready := io.tCycle === tFAWcheck.io.deq.bits

  // ------------------------------------------------------------------
  // Column-bus command effects (CASR / CASW)
  // ------------------------------------------------------------------
  when(io.colCmdUsesThisPC && io.colCmd === cmd_casr) {
    assert(io.pc.canCASR, "HBM PC Timing Violation: Controller issued CASR command illegally")
    // RD-to-RD: tCCDS across groups, tCCDL within the group
    nextLegalCASR.io.set.valid := true.B
    nextLegalCASR.io.set.bits  := t.tCCDS - 1.U
    // RD-to-WR turnaround, PC scope (JESD235): nCL + nBL + 2 - nCWL
    nextLegalCASW.io.set.valid := true.B
    nextLegalCASW.io.set.bits  := t.tCAS + t.tBL + 2.U - t.tCWD - 1.U
    // HBM3: tRTW is a programmed system turnaround (JESD238B.01 Table 93 Note 18)
    io.hbm3Timings.foreach { h => nextLegalCASW.io.set.bits := h.tRTW - 1.U }
    bgNextLegalCASR.zip(io.colBankGroupOH.asBools).foreach { case (bg, sel) =>
      when(sel) {
        bg.io.set.valid := true.B
        bg.io.set.bits  := t.tCCDL - 1.U
      }
    }
    bgNextLegalCASW.zip(io.colBankGroupOH.asBools).foreach { case (bg, sel) =>
      when(sel) {
        bg.io.set.valid := true.B
        bg.io.set.bits  := t.tCCDL - 1.U
      }
    }
    // RD-to-RD between stack IDs: tCCDR (JESD235D Table 68 note 22; writes keep tCCDS)
    io.tCCDR.foreach { tCCDR =>
      val colGroups = io.colBankGroupOH.asBools
      bgNextLegalCASR.zipWithIndex.foreach { case (bg, g) =>
        val otherSID = colGroups.zipWithIndex
          .collect { case (sel, h) if key.sidOfGroup(h) != key.sidOfGroup(g) => sel }
          .reduce(_ || _)
        when(otherSID) {
          bg.io.set.valid := true.B
          bg.io.set.bits  := tCCDR - 1.U
        }
      }
    }
  }.elsewhen(io.colCmdUsesThisPC && io.colCmd === cmd_casw) {
    assert(io.pc.canCASW, "HBM PC Timing Violation: Controller issued CASW command illegally")
    // WR-to-WR: tCCDS across groups, tCCDL within the group
    nextLegalCASW.io.set.valid := true.B
    nextLegalCASW.io.set.bits  := t.tCCDS - 1.U
    // WR-to-RD turnaround: tWTRS across groups, tWTRL within the group
    nextLegalCASR.io.set.valid := true.B
    nextLegalCASR.io.set.bits  := t.tCWD + t.tBL + t.tWTRS - 1.U
    bgNextLegalCASR.zip(io.colBankGroupOH.asBools).foreach { case (bg, sel) =>
      when(sel) {
        bg.io.set.valid := true.B
        bg.io.set.bits  := t.tCWD + t.tBL + t.tWTRL - 1.U
      }
    }
    bgNextLegalCASW.zip(io.colBankGroupOH.asBools).foreach { case (bg, sel) =>
      when(sel) {
        bg.io.set.valid := true.B
        bg.io.set.bits  := t.tCCDL - 1.U
      }
    }
  }

  // ------------------------------------------------------------------
  // Row-bus command effects (ACT / PRE / REF / REFSB)
  // ------------------------------------------------------------------
  when(io.rowCmdUsesThisPC) {
    switch(io.rowCmd) {
      is(cmd_act) {
        assert(io.pc.canACT, "HBM PC Timing Violation: Controller issued ACT command illegally")
        // Different bank group: tRRDS; same bank group: tRRDL
        nextLegalACT.io.set.valid := true.B
        nextLegalACT.io.set.bits  := t.tRRDS - 1.U
        // ACT-to-REFSB spacing (tRREFD). HBM3: ACT -> REFpb to another bank is tRRDS / tRRDL (JESD238B.01 p.62), checked in
        // canREFSB through nextLegalACT and bgNextLegalACT
        if (!key.hbm3) {
          nextLegalREFSB.io.set.valid := true.B
          nextLegalREFSB.io.set.bits  := t.tRREFD - 1.U
        }
        bgNextLegalACT.zip(io.rowBankGroupOH.asBools).foreach { case (bg, sel) =>
          when(sel) {
            bg.io.set.valid := true.B
            bg.io.set.bits  := t.tRRDL - 1.U
          }
        }
      }
      is(cmd_pre) {
        assert(io.pc.canPRE, "HBM PC Timing Violation: Controller issued PRE command illegally")
        // HBM3: PRECHARGE to PRECHARGE in the same pseudo channel >= tPPD (JESD238B.01 Table 93 p.178)
        io.hbm3Timings.foreach { h =>
          nextLegalPRE.io.set.valid := true.B
          nextLegalPRE.io.set.bits  := Mux(io.preLate, h.tPPD, h.tPPD - 1.U)
        }
      }
      is(cmd_ref) {
        assert(io.pc.canREF, "HBM PC Timing Violation: Controller issued REF command illegally")
        wantREF                   := false.B
        state                     := rank_refresh
        nextLegalACT.io.set.valid := true.B
        nextLegalACT.io.set.bits  := t.tRFC - 1.U
      }
      is(cmd_refsb) {
        assert(io.pc.canREFSB, "HBM PC Timing Violation: Controller issued REFSB command illegally")
        wantREF   := false.B
        refsbBank := refsbBank + 1.U
        // REFSB-to-REFSB and REFSB-to-ACT spacing (tRREFD)
        nextLegalREFSB.io.set.valid := true.B
        nextLegalREFSB.io.set.bits  := t.tRREFD - 1.U
        nextLegalACT.io.set.valid   := true.B
        nextLegalACT.io.set.bits    := t.tRREFD - 1.U
      }
    }
  }

  // Refresh scheduling. In REFab mode one refresh is owed per tREFI; in
  // REFSB mode one (single-bank) refresh is owed per tREFI / maxBanks.
  // Disable refresh by setting tREFI = 0.
  val refInterval = Mux(io.perBankRefresh, t.tREFI >> key.bankBits, t.tREFI)
  val refDue      = refCounter >= refInterval && t.tREFI =/= 0.U
  when(refDue) {
    refCounter := 0.U
    wantREF    := true.B
  }.otherwise {
    refCounter := refCounter + 1.U
  }
  rrOwed.foreach { owed =>
    val issued = io.rowCmdUsesThisPC && io.rowCmd === cmd_refsb
    owed := owed + (refDue && io.perBankRefresh && !owed.andR).asUInt - issued.asUInt
  }

  when(state === rank_refresh && nextLegalACT.io.current === 1.U) {
    state := rank_active
  }

  val bankTrackers = Seq.fill(key.maxBanks)(Module(new HBMBankStateTracker(key)).io)
  io.pc.banks.zip(bankTrackers).foreach { case (out, bank) => out := bank.out }

  bankTrackers.zipWithIndex.foreach { case (bank, i) =>
    val colHit = io.colCmdUsesThisPC && io.colBankOH(i)
    val rowHit = io.rowCmdUsesThisPC && io.rowBankOH(i)
    assert(
      !(colHit && rowHit && io.colCmd =/= cmd_nop && io.rowCmd =/= cmd_nop),
      "HBM PC Tracker: row and column commands targeted the same bank in the same cycle",
    )
    bank.timings         := t
    bank.selectedCmd     := Mux(colHit, io.colCmd, Mux(rowHit, io.rowCmd, cmd_nop))
    bank.cmdUsesThisBank := colHit || rowHit
    bank.cmdRow          := io.cmdRow
    bank.autoPRE         := io.autoPRE
    bank.preLate         := io.preLate
  }

  // Idle-bank-first REFSB. Owed refreshes accrue at the round-robin rate;
  // each goes to a bank of the current set that is precharged, ACT-legal,
  // and has no pending reference. Failing that, an open bank without pending
  // references and without a command for refsbIdleAge cycles (if nonzero) is
  // latched and precharged for refresh; the latch is dropped if a reference
  // for that bank arrives while the refresh is not yet overdue. Once more
  // than refsbMaxPostponed are owed and no precharged idle bank exists, one
  // unrefreshed bank (preferably an aged one, then one without pending
  // references) is latched and precharged for refresh, as in round-robin mode.
  // refsbLRU replaces the lowest-index choice among candidates with the least
  // recently used one; refsbAgeScale halves the idle age per full set owed.
  val idleFirst   = io.perBankRefresh && io.refsbIdleFirst
  val refsbIssued = io.rowCmdUsesThisPC && io.rowCmd === cmd_refsb
  val refsbOwed   = RegInit(0.U((HBMRefreshPolicy.maxPostponedBits(key) + 1).W))
  val refsbDone   = RegInit(0.U(key.maxBanks.W)) // banks refreshed in the current set
  val forcing     = RegInit(false.B)
  val forcedAged  = RegInit(false.B) // latched for being idle, not for being overdue
  val forcedBank  = RegInit(0.U(key.bankBits.W))

  // Cycles since the last command to each bank (saturating)
  val bankAge = Seq.tabulate(key.maxBanks) { i =>
    val age     = RegInit(0.U(HBMRefreshPolicy.idleAgeBits.W))
    val touched = (io.colCmdUsesThisPC && io.colBankOH(i)) || (io.rowCmdUsesThisPC && io.rowBankOH(i))
    when(touched) {
      age := 0.U
    }.elsewhen(!age.andR) {
      age := age + 1.U
    }
    age
  }

  // Index of the candidate with the largest age, the lowest index on ties
  def oldestOf(mask: UInt): UInt = {
    def pick(xs: Seq[(Bool, UInt, UInt)]): (Bool, UInt, UInt) =
      if (xs.size == 1) xs.head
      else {
        val (lv, la, li) = pick(xs.take(xs.size / 2))
        val (rv, ra, ri) = pick(xs.drop(xs.size / 2))
        val takeR        = rv && (!lv || ra > la)
        (lv || rv, Mux(takeR, ra, la), Mux(takeR, ri, li))
      }
    pick(bankAge.zipWithIndex.map { case (a, i) => (mask(i), a, i.U(key.bankBits.W)) })._3
  }
  def chooseBank(mask: UInt): UInt = Mux(io.refsbLRU, oldestOf(mask), PriorityEncoder(mask))

  val bankCanACT  = VecInit(bankTrackers.map { _.out.canACT }).asUInt
  val unrefreshed = ~refsbDone
  val idleBanks   = unrefreshed & bankCanACT & ~io.bankBusy
  val quietBanks  = unrefreshed & ~io.bankBusy
  val setsOwed    = refsbOwed >> key.bankBits
  val ageShift    = Mux(
    io.refsbAgeScale,
    Mux(setsOwed >= HBMRefreshPolicy.idleAgeBits.U, HBMRefreshPolicy.idleAgeBits.U, setsOwed),
    0.U,
  )
  val ageLimit    = io.refsbIdleAge >> ageShift
  val agedBanks   = Mux(
    io.refsbIdleAge === 0.U,
    0.U,
    quietBanks & VecInit(bankAge.map { _ >= ageLimit }).asUInt,
  )
  val urgent      = refsbOwed > io.refsbMaxPostponed
  val idleBank    = chooseBank(idleBanks)
  val flexBank    = Mux(idleBanks.orR, idleBank, forcedBank)
  val flexWant    = refsbOwed =/= 0.U && idleBanks.orR && nextLegalREFSB.io.idle || forcing
  val forcedBusy  = (io.bankBusy & UIntToOH(forcedBank, key.maxBanks)).orR

  when(idleFirst) {
    refsbOwed := refsbOwed + (refDue && !refsbOwed.andR).asUInt - refsbIssued.asUInt
    when(refsbIssued) {
      forcing := false.B
      val done = refsbDone | io.rowBankOH
      refsbDone := Mux(done.andR, 0.U, done)
      // No REFpb within tRFCpb after the last REFpb of a set
      when(done.andR) {
        nextLegalREFSB.io.set.valid := true.B
        nextLegalREFSB.io.set.bits  := t.tRFCSB - 1.U
      }
    }.elsewhen(forcing) {
      when(forcedAged && forcedBusy) {
        when(urgent) {
          forcedAged := false.B
        }.otherwise {
          forcing := false.B
        }
      }
    }.elsewhen(!idleBanks.orR) {
      when(urgent) {
        forcing    := true.B
        forcedAged := false.B
        forcedBank := chooseBank(
          Mux(agedBanks.orR, agedBanks, Mux(quietBanks.orR, quietBanks, unrefreshed))
        )
      }.elsewhen(refsbOwed =/= 0.U && agedBanks.orR) {
        forcing    := true.B
        forcedAged := true.B
        forcedBank := chooseBank(agedBanks)
      }
    }
  }

  val selRefsbBank    = Mux(idleFirst, flexBank, refsbBank)
  val refsbBankCanACT = Mux1H(UIntToOH(selRefsbBank), bankTrackers.map { _.out.canACT })

  io.pc.canREF    := bankTrackers.map { _.out.canACT }.reduce { _ && _ }
  io.pc.canREFSB  := nextLegalREFSB.io.idle && refsbBankCanACT && tFAWcheck.io.enq.ready
  if (key.hbm3) {
    // ACT -> REFpb to a different bank >= tRRDS / tRRDL (same bank group), JESD238B.01 p.62 and Table 35 p.65; the PC and
    // bank-group ACT counters hold exactly those spacings (they also hold REFpb->REFpb / REFpb->ACT = tRREFD and REFab tRFC).
    val refsbGroupCanACT = Mux1H(UIntToOH(selRefsbBank(key.bankGroupBits - 1, 0)), bgNextLegalACT.map(_.io.idle))
    val actIdleLastCycle   = RegNext(nextLegalACT.io.idle, true.B)
    // Register every group's counter and index it with this cycle's REFpb bank: idle-first refresh can move the chosen bank
    // to another bank group from one cycle to the next, and a registered refsbGroupCanACT would then hold the old group's bit.
    val groupsIdleLastCycle = RegNext(VecInit(bgNextLegalACT.map(_.io.idle)), VecInit(Seq.fill(bgNextLegalACT.size)(true.B)))
    val groupIdleLastCycle  = Mux1H(UIntToOH(selRefsbBank(key.bankGroupBits - 1, 0)), groupsIdleLastCycle)
    io.pc.canREFSB := nextLegalREFSB.io.idle && refsbBankCanACT && tFAWcheck.io.enq.ready && nextLegalACT.io.idle && refsbGroupCanACT &&
      actIdleLastCycle && groupIdleLastCycle
    // Round-robin sets: no REFpb within tRFCpb after the last REFpb of a set (p.63, Table 35 Note 3). idle-first already does this.
    when(!idleFirst && refsbIssued && refsbBank === (key.maxBanks - 1).U) {
      nextLegalREFSB.io.set.valid := true.B
      nextLegalREFSB.io.set.bits  := t.tRFCSB - 1.U
    }
  }
  io.pc.refsbBank := selRefsbBank
  io.pc.refYields := idleFirst && io.refsbYield && !urgent && !(forcing && !forcedAged)
  io.pc.refsbHoldACT.foreach { h =>
    h := io.perBankRefresh && io.pc.wantREF && !io.pc.refYields && nextLegalREFSB.io.idle && refsbBankCanACT && !io.pc.canREFSB
  }
  io.pc.canCASR   := nextLegalCASR.io.idle
  io.pc.canCASW   := nextLegalCASW.io.idle
  io.pc.canPRE    := nextLegalPRE.io.idle
  io.pc.canACT    := nextLegalACT.io.idle && tFAWcheck.io.enq.ready
  io.pc.wantREF   := Mux(idleFirst, flexWant, rrOwed.map(o => Mux(io.perBankRefresh, o =/= 0.U, wantREF)).getOrElse(wantREF))
  io.pc.state     := state

  io.pc.bgCanCASR.zip(bgNextLegalCASR).foreach { case (out, ctr) => out := ctr.io.idle }
  io.pc.bgCanCASW.zip(bgNextLegalCASW).foreach { case (out, ctr) => out := ctr.io.idle }
  io.pc.bgCanACT.zip(bgNextLegalACT).foreach { case (out, ctr) => out := ctr.io.idle }
}

/** If this FASED instance's AXI slave is address-striped, the fixed low bits
  * of that address set are the memory-port index. A contiguous slave (the
  * historical one-channel edge) has no such hole and returns None, so command
  * traces stay byte-identical.
  *
  * Four independent FASED instances of a 1-channel HBMModel, each tagged this
  * way, are four channels of one logical HBM: FireSim groups them by
  * memoryRegionName onto one functional DRAM. They are not four separate
  * devices.
  */
object FasedStripePort {
  def apply()(implicit p: Parameters): Option[Int] =
    p(FasedAXI4Edge).flatMap(_.address.headOption).flatMap { as =>
      val width = as.mask.bitLength
      if (width <= 0 || as.mask < 0) None
      else {
        val hole = (~as.mask) & ((BigInt(1) << width) - 1)
        if (hole == 0) None
        else Some(((as.base & hole) >> hole.lowestSetBit).toInt)
      }
    }
}

/** Base address of this FASED instance's AXI slave, which tells apart bridges that share a console. */
object FasedEdgeBase {
  def apply()(implicit p: Parameters): Option[BigInt] =
    p(FasedAXI4Edge).flatMap(_.address.headOption).map(_.base)
}

// ============================================================================
// Per-channel scheduler
// ============================================================================
// One fully independent HBM channel: its own reference window, FR-FCFS
// column/row command scheduling, pseudo-channel / bank-group / bank timing
// state, refresh state, command buses, command-bus monitors, and completion
// latency pipes (DRAMBackend).
//
// Future PARE seam (not implemented): PARE will sit in front of this module
// and issue row/column DRAM commands itself. The transaction queue, FR-FCFS
// reference window, ACT/PRE/RD/WR selection, and refresh command arbitration
// in this scheduler are the pieces that move out. Bank/BG/PC timing counters,
// the tFAW window, and the command-legality checks stay as the HBM device
// model. Until that exists, this scheduler is the memory controller.
//
// The aggregate multi-channel HBMModel still shares one AXI frontend. The
// Radiance 4-path integration does not use that frontend: each L2/MC port
// gets its own 1-channel FASED instance so the paths are not serialized.

// Per-channel read-only counters, exported as RO MMIO registers (one memory_stats CSV column each).
// All are cumulative 32-bit target-cycle / event counts; take deltas between profile rows.
class HBMChannelStats(val windowSize: Int) extends Bundle {
  // Commands
  val nRD         = UInt(32.W)
  val nWR         = UInt(32.W)
  val nCASAP      = UInt(32.W) // CAS with auto-precharge (closed page)
  val nACT        = UInt(32.W)
  val nPREdemand  = UInt(32.W) // PRE for a conflicting demand reference
  val nPRErefresh = UInt(32.W) // PRE that prepares a REF / REFSB
  val nREF        = UInt(32.W)
  val nREFSB      = UInt(32.W)
  // Row-buffer state of the target bank when a reference enters the window
  val arrHit      = UInt(32.W)
  val arrEmpty    = UInt(32.W)
  val arrConflict = UInt(32.W)
  // Policy divergence
  val casReordered        = UInt(32.W) // CAS issued to an entry that is not the oldest (FR-FCFS bypass)
  val hitBehindMissCycles = UInt(32.W) // oldest entry is a row miss while a younger entry is a row hit
  val bypassableCycles    = UInt(32.W) // oldest entry has no legal CAS while a younger entry has one
  // Scheduler-window occupancy, cycles at 0..windowSize valid entries
  val winOcc = Vec(windowSize + 1, UInt(32.W))
}

// Per-bridge front-end counters
class HBMFrontEndStats(val nChannels: Int) extends Bundle {
  val holBlockedCycles = UInt(32.W)                // head of the shared FIFO waits on a full channel window
  val dispatched       = Vec(nChannels, UInt(32.W)) // references sent to each internal channel
}

object HBMStatCounter {
  // Event is registered once so the counters stay off the scheduler's critical path.
  def apply(event: Bool): UInt = {
    val r = RegInit(0.U(32.W))
    when(RegNext(event, false.B)) { r := r + 1.U }
    r
  }
}

class HBMChannelSchedulerIO(val cfg: HBMModelConfig)(implicit val p: Parameters) extends Bundle {
  // Decoded reference dispatched by the shared front-end; only asserted
  // valid when this channel is the reference's decode target.
  val newReference        = Flipped(Decoupled(new HBMEntry(p(NastiKey), cfg)))
  // Runtime-programmable settings, shared across channels (one register
  // file programs all channels identically, like ranks in the DDR3 model).
  val timings             = Input(new HBMProgrammableTimings)
  val tCCDR               = if (cfg.hbmKey.sidBits > 0) Some(Input(UInt(16.W))) else None
  val hbm3Timings         = if (cfg.hbmKey.hbm3) Some(Input(new HBM3Timings)) else None
  val openPagePolicy      = Input(Bool())
  val perBankRefresh      = Input(Bool())
  val refsbIdleFirst      = Input(Bool())
  val refsbMaxPostponed   = Input(UInt(HBMRefreshPolicy.maxPostponedBits(cfg.hbmKey).W))
  val refsbIdleAge        = Input(UInt(HBMRefreshPolicy.idleAgeBits.W))
  val refsbYield          = Input(Bool())
  val refsbLRU            = Input(Bool())
  val refsbAgeScale       = Input(Bool())
  val schedulerWindowSize = Input(UInt(log2Ceil(cfg.schedulerWindowSize).W))
  val pcsInUse            = Input(UInt(cfg.hbmKey.maxPseudoChannels.W))
  val backendLatency      = Input(UInt(cfg.backendKey.latencyBits.W))
  val tCycle              = Input(UInt(64.W))
  val schedPolicy         = Input(UInt(HBMSchedPolicy.bits.W))
  val rowHitCap           = Input(UInt(HBMSchedPolicy.capBits.W))
  val stats               = Output(new HBMChannelStats(cfg.schedulerWindowSize))
  val newWriteReference   = cfg.splitRW.map(_ => Flipped(Decoupled(new HBMEntry(p(NastiKey), cfg))))
  val split               = cfg.splitRW.map(k => Input(new HBMSplitRegs(k)))
  // Completed transactions, to be merged onto the AXI4 response channels
  val completedRead       = Decoupled(new ReadResponseMetaData(p(NastiKey)))
  val completedWrite      = Decoupled(new WriteResponseMetaData(p(NastiKey)))
}

class HBMChannelScheduler(cfg: HBMModelConfig, chIdx: Int)(implicit p: Parameters)
    extends Module
    with HasDRAMMASConstants {

  import DRAMMasEnums._
  val io = IO(new HBMChannelSchedulerIO(cfg))

  val hbmKey  = cfg.hbmKey
  val timings = io.timings
  val tCycle  = io.tCycle

  // Completion latency pipes are per-channel: a CAS in one channel can never
  // be delayed by another channel's completions.
  val backend = Module(new DRAMBackend(p(NastiKey), cfg.backendKey))

  // Two command buses per channel, per JESD235: one row command (ACT / PRE /
  // REF / REFSB) and one column command (CASR / CASW) may issue each cycle.
  val selectedRowCmd = WireInit(cmd_nop)
  val selectedColCmd = WireInit(cmd_nop)

  val pcStateTrackers = Seq.fill(hbmKey.maxPseudoChannels)(Module(new HBMPseudoChannelStateTracker(hbmKey)))

  // Presence bit per (PC, bank): prevents closing a row that still has ready entries
  val bankHasReadyEntries = RegInit(
    VecInit(Seq.fill(hbmKey.maxPseudoChannels * hbmKey.maxBanks)(false.B))
  )

  // isReady / mayPRE depend on this channel's scheduler state at acceptance
  // time, so they are recomputed here (below) rather than taken from the
  // dispatched entry.
  def localRef(in: DecoupledIO[HBMEntry]) = {
    val r = Wire(Decoupled(new HBMEntry(p(NastiKey), cfg)))
    r.valid  := in.valid
    r.bits   := in.bits
    in.ready := r.ready
    r
  }
  val newReference      = localRef(io.newReference)
  val newWriteReference = io.newWriteReference.map(localRef)
  val arrivals          = newReference +: newWriteReference.toSeq

  def rowHitsInPCFor(ref: HBMEntry) = VecInit(pcStateTrackers.map { tracker =>
    VecInit(tracker.io.pc.banks.map { _.isRowHit(ref) }).asUInt
  })

  val buffers = cfg.splitRW match {
    case None    =>
      Seq(
        CollapsingBuffer(
          enq               = newReference,
          depth             = cfg.schedulerWindowSize,
          programmableDepth = Some(io.schedulerWindowSize),
        )
      )
    case Some(k) =>
      Seq(
        CollapsingBuffer(newReference, k.readDepth, Some(io.split.get.readDepth)),
        CollapsingBuffer(newWriteReference.get, k.writeDepth, Some(io.split.get.writeDepth)),
      )
  }
  // With split queues: reads first, then writes, each oldest first.
  val refList    = buffers.flatMap(_.io.entries)
  val refUpdates = buffers.flatMap(_.io.updates)

  val columnArbiter = Module(new Arbiter(refList.head.bits.cloneType, refList.size))

  // Legality of a command for an entry = bank legal && bank-group legal && PC legal
  def checkLegality(
    getBankField: HBMBankStateTrackerO => Bool,
    getBGField:   HBMPseudoChannelStateTrackerO => Vec[Bool],
    getPCField:   HBMPseudoChannelStateTrackerO => Bool,
  )(entry: HBMEntry): Bool = {
    val bankFields = pcStateTrackers.map { pc => VecInit(pc.io.pc.banks.map(getBankField)).asUInt }
    val bankLegal  = (Mux1H(entry.pcAddrOH, bankFields) & entry.bankAddrOH).orR
    val bgFields   = pcStateTrackers.map { pc => getBGField(pc.io.pc).asUInt }
    val bgLegal    = (Mux1H(entry.pcAddrOH, bgFields) & entry.bankGroupAddrOH).orR
    val pcFields   = VecInit(pcStateTrackers.map { pc => getPCField(pc.io.pc) }).asUInt
    val pcLegal    = (entry.pcAddrOH & pcFields).orR
    bankLegal && bgLegal && pcLegal
  }

  def pcWantsRef(pcAddrOH: UInt): Bool =
    (pcAddrOH & (VecInit(pcStateTrackers.map { _.io.pc.wantREF }).asUInt)).orR

  // A pending REFab must quiesce the entire pseudo-channel. A pending REFSB
  // only needs to quiesce its selected bank; other banks may continue to
  // receive ACT and CAS while that bank is precharged/refreshed. The bank
  // tracker itself enforces tRFCSB after the REFSB command is issued.
  def pendingRefreshBlocks(entry: HBMEntry): Bool = {
    val pending = pcWantsRef(entry.pcAddrOH)
    val selectedBank = Mux1H(entry.pcAddrOH, pcStateTrackers.map(_.io.pc.refsbBank))
    pending && (!io.perBankRefresh || entry.bankAddr === selectedBank)
  }

  val canLegallyCASR = checkLegality(_.canCASR, _.bgCanCASR, _.canCASR) _
  val canLegallyCASW = checkLegality(_.canCASW, _.bgCanCASW, _.canCASW) _
  val canLegallyACT  = checkLegality(_.canACT, _.bgCanACT, _.canACT) _
  // PRE has no bank-group-scope constraint
  val canLegallyPRE  = checkLegality(_.canPRE, o => VecInit(Seq.fill(hbmKey.maxBankGroups)(true.B)), _.canPRE) _

  // ------------------------------------------------------------------
  // Column bus: issue a legal CAS whenever the arbiter offers one
  // ------------------------------------------------------------------
  // Scheduling policy (see HBMSchedPolicy). Lower window index = older entry, so the oldest valid entry is the first
  // valid one. With schedPolicy = 0 every term below reduces to the FR-FCFS expression.
  val olderValid   = refList.map(_.valid).scanLeft(false.B)(_ || _).init
  val isOldest     = refList.zip(olderValid).map { case (e, o) => e.valid && !o }
  val headIdx      = PriorityEncoder(refList.map(_.valid))
  val policyFCFS   = io.schedPolicy === HBMSchedPolicy.fcfs.U
  val policyBankRR = io.schedPolicy === HBMSchedPolicy.bankRR.U
  val policyCap    = io.schedPolicy === HBMSchedPolicy.frfcfsCap.U
  // strict FCFS: the row bus also serves only the oldest entry
  val inOrderRow   = io.schedPolicy === HBMSchedPolicy.strict.U
  // frfcfsCap: younger CASes since the oldest entry last issued
  val bypassCount  = RegInit(0.U(HBMSchedPolicy.capBits.W))
  // Only the oldest entry may CAS (and it may PRE a row younger entries hit, else a younger hit that may not CAS would
  // block the oldest miss forever)
  val headOnly     = policyFCFS || inOrderRow || (policyCap && bypassCount >= io.rowHitCap)

  // bankRR: banks flattened across pseudo channels, (pc, bank) -> one index
  val nFlatBanks   = hbmKey.maxPseudoChannels * hbmKey.maxBanks
  def flatBank(e: HBMEntry): UInt = Cat(e.pcAddr, e.bankAddr)
  val oldestInBank = refList.zipWithIndex.map { case (e, i) =>
    e.valid && !refList
      .take(i)
      .map(o => o.valid && o.bits.pcAddr === e.bits.pcAddr && o.bits.bankAddr === e.bits.bankAddr)
      .foldLeft(false.B)(_ || _)
  }
  // Round-robin pick among requesting entries that sit in distinct banks: the first requesting bank at or after ptr,
  // wrapping around
  def rotatingSelect(req: Seq[Bool], banks: Seq[UInt], ptr: UInt): Seq[Bool] = {
    val bankReq   = req.zip(banks).map { case (r, b) => Mux(r, UIntToOH(b, nFlatBanks), 0.U) }.reduce(_ | _)
    val atOrAfter = VecInit((0 until nFlatBanks).map(b => b.U >= ptr)).asUInt
    val upper     = bankReq & atOrAfter
    val winner    = Mux(upper.orR, PriorityEncoder(upper), PriorityEncoder(bankReq))
    req.zip(banks).map { case (r, b) => r && b === winner }
  }
  val colPtr = RegInit(0.U(log2Ceil(nFlatBanks).W))
  val rowPtr = RegInit(0.U(log2Ceil(nFlatBanks).W))

  // Split queues: one drain mode per PC (true = only writes may CAS).
  // Driven below, once the column command is known.
  val drainMode = cfg.splitRW.map(_ => RegInit(VecInit(Seq.fill(hbmKey.maxPseudoChannels)(false.B))))
  val isDrain   = drainMode.map(_.asUInt)
  def inActiveDirection(entry: HBMEntry): Bool =
    isDrain.map(d => (entry.pcAddrOH & d).orR === entry.xaction.isWrite).getOrElse(true.B)

  val casLegal     = refList.map { entry =>
    val canCASR = canLegallyCASR(entry.bits) && backend.io.newRead.ready
    val canCASW = canLegallyCASW(entry.bits) && io.split.map(_.posted || backend.io.newWrite.ready).getOrElse(backend.io.newWrite.ready)
    entry.valid && entry.bits.isReady &&
    Mux(entry.bits.xaction.isWrite, canCASW, canCASR) &&
    !pendingRefreshBlocks(entry.bits)
  }
  val casCandidate = refList.zip(casLegal).map { case (entry, legal) => legal && inActiveDirection(entry.bits) }

  val colRRPick = rotatingSelect(casCandidate.zip(oldestInBank).map { case (c, o) => c && o }, refList.map(e => flatBank(e.bits)), colPtr)
  columnArbiter.io.in <> refList.zipWithIndex.map({ case (entry, i) =>
    val candidate = V2D(entry)
    candidate.valid := casCandidate(i) && Mux(policyBankRR, colRRPick(i), !headOnly || isOldest(i))
    candidate
  })

  val colValid = columnArbiter.io.out.valid
  val colPC    = columnArbiter.io.out.bits.pcAddr
  val colBank  = columnArbiter.io.out.bits.bankAddr
  when(colValid) {
    selectedColCmd := Mux(columnArbiter.io.out.bits.xaction.isWrite, cmd_casw, cmd_casr)
  }
  columnArbiter.io.out.ready := true.B

  val memReqDone = (selectedColCmd === cmd_casr || selectedColCmd === cmd_casw)
  when(memReqDone) {
    colPtr := Cat(colPC, colBank) + 1.U
    when(columnArbiter.io.chosen === headIdx) {
      bypassCount := 0.U
    }.elsewhen(bypassCount =/= ((1 << HBMSchedPolicy.capBits) - 1).U) {
      bypassCount := bypassCount + 1.U
    }
  }

  // A row command may not target the bank the column bus is using this cycle
  def conflictsWithCol(pc: UInt, bank: UInt): Bool = colValid && pc === colPC && bank === colBank

  // ------------------------------------------------------------------
  // Row bus: REF/REFSB > refresh-prep PRE > ACT > PRE > yielding REFSB >
  // yielding refresh-prep PRE. An ACT occupies the row bus for two cycles
  // (JESD235 two-frame ACT encoding).
  // ------------------------------------------------------------------
  val rowBusBusy = RegNext(selectedRowCmd === cmd_act, false.B)

  // Split queues: which (PC, bank)s have a ready entry of the PC's active direction, a ready entry of any direction,
  // and a pending entry of the active direction.
  def banksWhere(sel: (Valid[HBMEntry]) => Bool): Seq[UInt] = Seq.tabulate(hbmKey.maxPseudoChannels) { pc =>
    refList.map(r => Mux(r.valid && r.bits.pcAddrOH(pc) && sel(r), r.bits.bankAddrOH, 0.U)).reduce(_ | _)
  }
  def bankIn(banks: Seq[UInt], e: HBMEntry): Bool = (Mux1H(e.pcAddrOH, banks) & e.bankAddrOH).orR
  lazy val activeReadyBanks   = banksWhere(r => r.bits.isReady && inActiveDirection(r.bits))
  lazy val anyReadyBanks      = banksWhere(r => r.bits.isReady)
  lazy val activePendingBanks = banksWhere(r => inActiveDirection(r.bits))

  // (wants PRE, wants ACT, entry) in row-bus priority order. Shared window: oldest first. Split queues: the active
  // direction first; the other direction may only touch banks the active direction does not need (preOpen).
  // Under fcfs / frfcfsCap (when capped) / strict the oldest entry, and under bankRR the oldest entry of each bank, may
  // precharge a row that younger entries still hit: those younger hits cannot issue ahead of it.
  val forcePRE   = refList.indices.map(i => Mux(policyBankRR, oldestInBank(i), headOnly && isOldest(i)))
  val rowAllowed = refList.indices.map(i => !policyBankRR || oldestInBank(i))
  val sharedPRE = refList.zipWithIndex.map { case (ref, i) =>
    ref.valid && !ref.bits.isReady && (ref.bits.mayPRE || forcePRE(i)) && rowAllowed(i) &&
    (!inOrderRow || isOldest(i)) && canLegallyPRE(ref.bits) &&
    !conflictsWithCol(ref.bits.pcAddr, ref.bits.bankAddr)
  }
  val sharedACT = refList.zipWithIndex.map { case (ref, i) =>
    val act = ref.valid && ref.bits.wantACT() && rowAllowed(i) && (!inOrderRow || isOldest(i)) && canLegallyACT(ref.bits) &&
      !pendingRefreshBlocks(ref.bits)
    if (hbmKey.hbm3) act && !(ref.bits.pcAddrOH & VecInit(pcStateTrackers.map(_.io.pc.refsbHoldACT.get)).asUInt).orR
    else act
  }
  val (rowList, entryWantsPRE, entryWantsACT) = io.split match {
    case None     => (refList, sharedPRE, sharedACT)
    case Some(sp) =>
      def wantPRE(ref: Valid[HBMEntry]): Bool =
        ref.valid && !ref.bits.isReady && canLegallyPRE(ref.bits) && !conflictsWithCol(ref.bits.pcAddr, ref.bits.bankAddr)
      val actPRE = refList.map(r => wantPRE(r) && inActiveDirection(r.bits) && !bankIn(activeReadyBanks, r.bits))
      val actACT = refList.zip(sharedACT).map { case (r, a) => a && inActiveDirection(r.bits) }
      val othPRE = refList.map(r =>
        wantPRE(r) && sp.preOpen && !inActiveDirection(r.bits) && !bankIn(anyReadyBanks, r.bits) &&
          !bankIn(activePendingBanks, r.bits)
      )
      val othACT = refList.zip(sharedACT).map { case (r, a) =>
        a && sp.preOpen && !inActiveDirection(r.bits) && !bankIn(activePendingBanks, r.bits)
      }
      (refList ++ refList, actPRE ++ othPRE, actACT ++ othACT)
  }

  // bankRR: one row command per turn, rotating over the eligible banks
  val rowRRPick  = rotatingSelect(entryWantsACT.zip(entryWantsPRE).map { case (a, p) => a || p }, rowList.map(e => flatBank(e.bits)), rowPtr)
  val rrWantsAct = rowRRPick.zip(entryWantsACT).map { case (s, a) => s && a }.reduce(_ || _)
  val rrWantsPre = rowRRPick.zip(entryWantsPRE).map { case (s, p) => s && p }.reduce(_ || _)
  val rrBank     = Mux1H(rowRRPick, rowList.map(_.bits.bankAddr))
  val rrPC       = Mux1H(rowRRPick, rowList.map(_.bits.pcAddr))
  val rrRow      = Mux1H(rowRRPick, rowList.map(_.bits.rowAddr))

  val preBank    = Mux(policyBankRR, rrBank, PriorityMux(entryWantsPRE, rowList.map(_.bits.bankAddr)))
  val prePC      = Mux(policyBankRR, rrPC, PriorityMux(entryWantsPRE, rowList.map(_.bits.pcAddr)))
  val suggestPre = Mux(policyBankRR, rrWantsPre, entryWantsPRE.reduce { _ || _ })

  val actPC   = Mux(policyBankRR, rrPC, PriorityMux(entryWantsACT, rowList.map(_.bits.pcAddr)))
  val actBank = Mux(policyBankRR, rrBank, PriorityMux(entryWantsACT, rowList.map(_.bits.bankAddr)))
  val actRow  = Mux(policyBankRR, rrRow, PriorityMux(entryWantsACT, rowList.map(_.bits.rowAddr)))

  val suggestAct = Mux(
    policyBankRR,
    rrWantsAct,
    (entryWantsACT
      .zip(entryWantsPRE))
      .foldRight(false.B)({ case ((act, pre), current) =>
        Mux(act, true.B, !pre && current)
      }),
  )

  val rowPC   = WireInit(UInt(hbmKey.pcBits.W), init = prePC)
  val rowBank = WireInit(UInt(hbmKey.bankBits.W), init = preBank)
  val cmdRow  = actRow

  val perBankRefresh    = io.perBankRefresh
  val pcsInUse          = io.pcsInUse
  val pcsWantingRefresh = VecInit(pcStateTrackers.map { _.io.pc.wantREF }).asUInt

  // --- All-bank refresh (REFab) arbitration ---
  val refreshablePCs = VecInit(pcStateTrackers.map { _.io.pc.canREF }).asUInt & pcsInUse
  val refRefPC       = PriorityEncoder(pcsWantingRefresh & refreshablePCs)
  val suggestREF     = !perBankRefresh && (pcsWantingRefresh & refreshablePCs).orR
  // Precharge banks in preparation of an all-bank refresh
  val preRefBanks      = pcStateTrackers.map { pc => PriorityEncoder(pc.io.pc.banks.map { _.canPRE }) }
  val prechargeablePCs = VecInit(pcStateTrackers.map { pc =>
    pc.io.pc.canPRE && (pc.io.pc.banks.map { _.canPRE }.reduce { _ || _ })
  }).asUInt & pcsInUse
  val refPrePC         = PriorityEncoder(pcsWantingRefresh & prechargeablePCs)
  val refPreBank       = PriorityMux(pcsWantingRefresh & prechargeablePCs, preRefBanks)
  val suggestRefPRE    = !perBankRefresh && (pcsWantingRefresh & prechargeablePCs).orR &&
    !conflictsWithCol(refPrePC, refPreBank)

  // --- Per-bank refresh (REFSB) arbitration ---
  // REFSBs that are not overdue (refYields), and the precharges preparing
  // them, rank below demand ACT / PRE.
  val refsbYieldPCs   = VecInit(pcStateTrackers.map(_.io.pc.refYields)).asUInt
  val refsbReadyPCs   = VecInit(pcStateTrackers.map { pc =>
    pc.io.pc.wantREF && pc.io.pc.canREFSB
  }).asUInt & pcsInUse
  // Precharge the refresh-pending bank if it is currently active
  val refsbPrePCs     = VecInit(pcStateTrackers.map { pc =>
    pc.io.pc.wantREF && pc.io.pc.canPRE &&
    Mux1H(UIntToOH(pc.io.pc.refsbBank), pc.io.pc.banks.map(_.canPRE))
  }).asUInt & pcsInUse
  def refsbBankOf(pcs: UInt): UInt = PriorityMux(pcs, pcStateTrackers.map(_.io.pc.refsbBank))

  val refsbNowPCs     = refsbReadyPCs & ~refsbYieldPCs
  val refsbPC         = PriorityEncoder(refsbNowPCs)
  val refsbBankSel    = refsbBankOf(refsbNowPCs)
  val suggestREFSB    = perBankRefresh && refsbNowPCs.orR
  val refsbPreNowPCs  = refsbPrePCs & ~refsbYieldPCs
  val refsbPrePC      = PriorityEncoder(refsbPreNowPCs)
  val refsbPreBank    = refsbBankOf(refsbPreNowPCs)
  val suggestRefsbPRE = perBankRefresh && refsbPreNowPCs.orR &&
    !conflictsWithCol(refsbPrePC, refsbPreBank)

  val refsbLatePCs        = refsbReadyPCs & refsbYieldPCs
  val lateRefsbPC         = PriorityEncoder(refsbLatePCs)
  val lateRefsbBank       = refsbBankOf(refsbLatePCs)
  val suggestLateREFSB    = perBankRefresh && refsbLatePCs.orR
  val refsbPreLatePCs     = refsbPrePCs & refsbYieldPCs
  val lateRefsbPrePC      = PriorityEncoder(refsbPreLatePCs)
  val lateRefsbPreBank    = refsbBankOf(refsbPreLatePCs)
  val suggestLateRefsbPRE = perBankRefresh && refsbPreLatePCs.orR &&
    !conflictsWithCol(lateRefsbPrePC, lateRefsbPreBank)

  val rowIsDemandPre = WireInit(false.B) // statistics only
  when(!rowBusBusy) {
    when(suggestREF) {
      selectedRowCmd := cmd_ref
      rowPC          := refRefPC
    }.elsewhen(suggestREFSB) {
      selectedRowCmd := cmd_refsb
      rowPC          := refsbPC
      rowBank        := refsbBankSel
    }.elsewhen(suggestRefPRE) {
      selectedRowCmd := cmd_pre
      rowPC          := refPrePC
      rowBank        := refPreBank
    }.elsewhen(suggestRefsbPRE) {
      selectedRowCmd := cmd_pre
      rowPC          := refsbPrePC
      rowBank        := refsbPreBank
    }.elsewhen(suggestAct) {
      selectedRowCmd := cmd_act
      rowPC          := actPC
      rowBank        := actBank
      rowPtr         := Cat(actPC, actBank) + 1.U
    }.elsewhen(suggestPre) {
      selectedRowCmd := cmd_pre
      rowPC          := prePC
      rowBank        := preBank
      rowIsDemandPre := true.B
      rowPtr         := Cat(prePC, preBank) + 1.U
    }.elsewhen(suggestLateREFSB) {
      selectedRowCmd := cmd_refsb
      rowPC          := lateRefsbPC
      rowBank        := lateRefsbBank
    }.elsewhen(suggestLateRefsbPRE) {
      selectedRowCmd := cmd_pre
      rowPC          := lateRefsbPrePC
      rowBank        := lateRefsbPreBank
    }
  }
  if (hbmKey.hbm3) {
    // JESD238B.01 Table 30 Note 9 (p.49): ACT is a 1.5-cycle command (R, F, R). On the falling edge of its second cycle only
    // RNOP, a PREpb to a different bank or a PREab to the other PC may issue; REF / REFpb / ACT start on a rising edge.
    // A PRE to the just-activated bank is impossible anyway (tRAS), so any legal PRE may use that slot.
    when(rowBusBusy) {
      when(suggestRefPRE) {
        selectedRowCmd := cmd_pre
        rowPC          := refPrePC
        rowBank        := refPreBank
      }.elsewhen(suggestRefsbPRE) {
        selectedRowCmd := cmd_pre
        rowPC          := refsbPrePC
        rowBank        := refsbPreBank
      }.elsewhen(suggestPre) {
        selectedRowCmd := cmd_pre
        rowPC          := prePC
        rowBank        := preBank
        rowIsDemandPre := true.B
        rowPtr         := Cat(prePC, preBank) + 1.U
      }.elsewhen(suggestLateRefsbPRE) {
        selectedRowCmd := cmd_pre
        rowPC          := lateRefsbPrePC
        rowBank        := lateRefsbPreBank
      }
    }
  }

  if (hbmKey.hbm3) {
    // HBM3 closed page: a READ that may not carry auto precharge (write recovery, Table 33 Note 7) leaves its row open with
    // no entry left to close it, and closed-page entries never PRE on their own (mayPRE = false). Precharge any open bank
    // with no ready entry once legal, in a row-bus slot nothing else uses (Ramulator2's ClosedCAP policy likewise injects
    // an explicit PREpb when RDA/WRA timing is not met). Counted as a demand PRE. Open page: never.
    val closeCands = Seq.tabulate(hbmKey.maxPseudoChannels, hbmKey.maxBanks) { (pc, b) =>
      val t = pcStateTrackers(pc).io.pc
      !io.openPagePolicy && t.banks(b).canPRE && t.canPRE && !anyReadyBanks(pc)(b) && !conflictsWithCol(pc.U, b.U)
    }.flatten
    val closePCs   = Seq.tabulate(hbmKey.maxPseudoChannels, hbmKey.maxBanks)((pc, _) => pc.U(hbmKey.pcBits.W)).flatten
    val closeBanks = Seq.tabulate(hbmKey.maxPseudoChannels, hbmKey.maxBanks)((_, b) => b.U(hbmKey.bankBits.W)).flatten
    // Nothing above takes the row bus this cycle (same terms as the two priority chains; reading selectedRowCmd here
    // would be a combinational loop)
    val rowFree = Mux(rowBusBusy,
      !(suggestRefPRE || suggestRefsbPRE || suggestPre || suggestLateRefsbPRE),
      !(suggestREF || suggestREFSB || suggestRefPRE || suggestRefsbPRE || suggestAct || suggestPre || suggestLateREFSB ||
        suggestLateRefsbPRE))
    when(closeCands.reduce(_ || _) && rowFree) {
      selectedRowCmd := cmd_pre
      rowPC          := PriorityMux(closeCands, closePCs)
      rowBank        := PriorityMux(closeCands, closeBanks)
      rowIsDemandPre := true.B
    }
  }

  // ------------------------------------------------------------------
  // Scheduler-window bookkeeping
  // ------------------------------------------------------------------
  val entriesStillReady = refUpdates.zip(columnArbiter.io.in).map { case (ref, sel) =>
    when(sel.fire) { ref.valid := false.B }
    !sel.fire && ref.valid && ref.bits.isReady &&
    colBank === ref.bits.bankAddr && colPC === ref.bits.pcAddr
  }

  val otherReadyEntries = entriesStillReady.reduce { _ || _ }
  // HBM3: a READ only carries auto precharge when the bank's write recovery ends within tRTP (Table 33 Note 7)
  def apReadOK: Bool = Mux1H(UIntToOH(colPC), pcStateTrackers.map { pc =>
    Mux1H(UIntToOH(colBank), pc.io.pc.banks.map(_.canAutoPreRead))
  })
  val casAutoPRE        =
    if (hbmKey.hbm3) Mux(io.openPagePolicy, false.B,
      memReqDone && !otherReadyEntries && (columnArbiter.io.out.bits.xaction.isWrite || apReadOK))
    else Mux(io.openPagePolicy, false.B, memReqDone && !otherReadyEntries)

  refUpdates.foreach({ ref =>
    // Row-bus effects on pending references
    when(rowPC === ref.bits.pcAddr && rowBank === ref.bits.bankAddr) {
      when(selectedRowCmd === cmd_act) {
        ref.bits.isReady := ref.bits.rowAddr === cmdRow
        ref.bits.mayPRE  := false.B
      }.elsewhen(selectedRowCmd === cmd_pre) {
        ref.bits.isReady := false.B
        ref.bits.mayPRE  := false.B
      }
    }
    // Column-bus effects on pending references
    when(colPC === ref.bits.pcAddr && colBank === ref.bits.bankAddr) {
      when(memReqDone && !otherReadyEntries) {
        ref.bits.mayPRE := true.B
      }
    }
  })

  arrivals.foreach { newReference =>
    val rowHitsInPC        = rowHitsInPCFor(newReference.bits)
    val newRefColBankMatch = newReference.bits.addrMatch(colPC, colBank)
    val newRefRowActMatch  = newReference.bits.addrMatch(rowPC, rowBank, Some(cmdRow))
    val newRefRowBankMatch = newReference.bits.addrMatch(rowPC, rowBank)
    newReference.bits.isReady :=
      selectedRowCmd === cmd_act && newRefRowActMatch ||
        (rowHitsInPC(newReference.bits.pcAddr) & newReference.bits.bankAddrOH).orR &&
        !(memReqDone && casAutoPRE && newRefColBankMatch) &&
        !(selectedRowCmd === cmd_pre && newRefRowBankMatch)

    newReference.bits.mayPRE :=
      Mux(
        io.openPagePolicy,
        newRefColBankMatch && memReqDone && !otherReadyEntries ||
          !bankHasReadyEntries(Cat(newReference.bits.pcAddr, newReference.bits.bankAddr)) &&
          !(selectedRowCmd === cmd_pre && newRefRowBankMatch),
        false.B,
      )
  }

  when(memReqDone) {
    bankHasReadyEntries(Cat(colPC, colBank)) := otherReadyEntries
  }
  when(selectedRowCmd === cmd_act) {
    bankHasReadyEntries(Cat(rowPC, rowBank)) := true.B
  }

  arrivals.foreach { newReference =>
    when(newReference.bits.isReady & newReference.fire) {
      bankHasReadyEntries(Cat(newReference.bits.pcAddr, newReference.bits.bankAddr)) := true.B
    }
  }

  val rowPCOH        = UIntToOH(rowPC)
  val colPCOH        = UIntToOH(colPC)
  val rowBankOH      = UIntToOH(rowBank)
  val colBankOH      = UIntToOH(colBank)
  val rowBankGroupOH = UIntToOH(rowBank(hbmKey.bankGroupBits - 1, 0))
  val colBankGroupOH = UIntToOH(colBank(hbmKey.bankGroupBits - 1, 0))

  pcStateTrackers.zipWithIndex.foreach { case (tracker, i) =>
    tracker.io.rowCmd           := selectedRowCmd
    tracker.io.colCmd           := selectedColCmd
    tracker.io.rowCmdUsesThisPC := rowPCOH(i) && selectedRowCmd =/= cmd_nop
    tracker.io.colCmdUsesThisPC := colPCOH(i) && selectedColCmd =/= cmd_nop
    tracker.io.rowBankOH        := rowBankOH
    tracker.io.colBankOH        := colBankOH
    tracker.io.rowBankGroupOH   := rowBankGroupOH
    tracker.io.colBankGroupOH   := colBankGroupOH
    tracker.io.cmdRow           := cmdRow
    tracker.io.autoPRE          := casAutoPRE
    tracker.io.preLate          := (if (hbmKey.hbm3) rowBusBusy && selectedRowCmd === cmd_pre else false.B)
    tracker.io.perBankRefresh   := perBankRefresh
    tracker.io.refsbIdleFirst   := io.refsbIdleFirst
    tracker.io.refsbMaxPostponed := io.refsbMaxPostponed
    tracker.io.refsbIdleAge     := io.refsbIdleAge
    tracker.io.refsbYield       := io.refsbYield
    tracker.io.refsbLRU         := io.refsbLRU
    tracker.io.refsbAgeScale    := io.refsbAgeScale
    tracker.io.bankBusy         := refList
      .map { ref => Mux(ref.valid && ref.bits.pcAddrOH(i), ref.bits.bankAddrOH, 0.U) }
      .reduce(_ | _)

    tracker.io.timings := timings
    tracker.io.tCCDR.zip(io.tCCDR).foreach { case (t, r) => t := r }
    tracker.io.hbm3Timings.zip(io.hbm3Timings).foreach { case (t, r) => t := r }
    tracker.io.tCycle  := tCycle
  }

  backend.io.tCycle        := tCycle
  backend.io.newRead.bits  := ReadResponseMetaData(p(NastiKey), columnArbiter.io.out.bits.xaction)
  backend.io.newRead.valid := memReqDone && !columnArbiter.io.out.bits.xaction.isWrite
  backend.io.readLatency   := timings.tCAS + io.backendLatency

  // Writes are acknowledged immediately once issued
  backend.io.newWrite.bits  := WriteResponseMetaData(p(NastiKey), columnArbiter.io.out.bits.xaction)
  backend.io.newWrite.valid := memReqDone && columnArbiter.io.out.bits.xaction.isWrite
  backend.io.writeLatency   := 1.U
  io.split.foreach { sp =>
    // Posted writes: acknowledge on entry to the write queue
    val wr = newWriteReference.get
    when(sp.posted) {
      backend.io.newWrite.valid := io.newWriteReference.get.valid && buffers(1).io.enq.ready
      backend.io.newWrite.bits  := WriteResponseMetaData(p(NastiKey), wr.bits.xaction)
      wr.valid                      := io.newWriteReference.get.valid && backend.io.newWrite.ready
      io.newWriteReference.get.ready := wr.ready && backend.io.newWrite.ready
    }

    // Per-PC write-drain state
    val nPC   = hbmKey.maxPseudoChannels
    val rds   = Seq.tabulate(nPC)(pc => PopCount(buffers(0).io.entries.map(e => e.valid && e.bits.pcAddrOH(pc))))
    val wrs   = Seq.tabulate(nPC)(pc => PopCount(buffers(1).io.entries.map(e => e.valid && e.bits.pcAddrOH(pc))))
    val rdAll = rds.reduce(_ +& _)
    val wrAll = wrs.reduce(_ +& _)
    val full  = io.newWriteReference.get.valid && !buffers(1).io.enq.ready
    Seq.tabulate(nPC) { pc =>
      val rd        = Mux(sp.channelScope, rdAll, rds(pc))
      val wr        = Mux(sp.channelScope, wrAll, wrs(pc))
      val drain     = drainMode.get(pc)
      val casW      = colValid && columnArbiter.io.out.bits.xaction.isWrite && (sp.channelScope || colPC === pc.U)
      val issued    = RegInit(0.U(16.W))
      val sinceWr   = RegInit(0.U(16.W)) // cycles the pending writes have waited without a write CAS
      val sinceRd   = RegInit(0.U(16.W)) // cycles without a pending read
      when(casW || wr === 0.U) { sinceWr := 0.U }.elsewhen(!sinceWr.andR) { sinceWr := sinceWr + 1.U }
      when(rd =/= 0.U) { sinceRd := 0.U }.elsewhen(!sinceRd.andR) { sinceRd := sinceRd + 1.U }
      val enter = wr =/= 0.U && (wr >= sp.wrHigh || full || sp.timeout =/= 0.U && sinceWr >= sp.timeout ||
        sp.idleDrain && rd === 0.U && sinceRd >= sp.idleWait)
      val exit  = wr === 0.U || rd =/= 0.U && issued >= sp.batchMin &&
        (wr <= sp.wrLow || sp.batchMax =/= 0.U && issued >= sp.batchMax)
      when(!drain) {
        issued := 0.U
        when(enter) { drain := true.B }
      }.otherwise {
        when(casW && !issued.andR) { issued := issued + 1.U }
        when(exit) { drain := false.B }
      }
    }
  }

  io.completedWrite <> backend.io.completedWrite
  io.completedRead  <> backend.io.completedRead

  // ------------------------------------------------------------------
  // Statistics (observation only; no effect on scheduling)
  // ------------------------------------------------------------------
  val rowCmdIssued = (if (hbmKey.hbm3) true.B else !rowBusBusy) && selectedRowCmd =/= cmd_nop
  io.stats.nRD         := HBMStatCounter(selectedColCmd === cmd_casr)
  io.stats.nWR         := HBMStatCounter(selectedColCmd === cmd_casw)
  io.stats.nCASAP      := HBMStatCounter(memReqDone && casAutoPRE)
  io.stats.nACT        := HBMStatCounter(rowCmdIssued && selectedRowCmd === cmd_act)
  io.stats.nPREdemand  := HBMStatCounter(rowCmdIssued && selectedRowCmd === cmd_pre && rowIsDemandPre)
  io.stats.nPRErefresh := HBMStatCounter(rowCmdIssued && selectedRowCmd === cmd_pre && !rowIsDemandPre)
  io.stats.nREF        := HBMStatCounter(rowCmdIssued && selectedRowCmd === cmd_ref)
  io.stats.nREFSB      := HBMStatCounter(rowCmdIssued && selectedRowCmd === cmd_refsb)

  val bankActiveBits = pcStateTrackers.map { pc => VecInit(pc.io.pc.banks.map(_.state === bank_active)).asUInt }
  def arrOpen(r: HBMEntry) = (Mux1H(r.pcAddrOH, bankActiveBits) & r.bankAddrOH).orR
  def arrCount(f: HBMEntry => Bool): UInt =
    if (arrivals.size == 1) HBMStatCounter(newReference.fire && f(newReference.bits))
    else {
      val c = RegInit(0.U(32.W))
      c := c + RegNext(PopCount(arrivals.map(a => a.fire && f(a.bits))), 0.U)
      c
    }
  io.stats.arrHit      := arrCount(r => r.isReady)
  io.stats.arrEmpty    := arrCount(r => !r.isReady && !arrOpen(r))
  io.stats.arrConflict := arrCount(r => !r.isReady && arrOpen(r))

  val youngerHit       = refList.zip(isOldest).map { case (e, o) => e.valid && e.bits.isReady && !o }.reduce(_ || _)
  val oldestMiss       = refList.zip(isOldest).map { case (e, o) => o && !e.bits.isReady }.reduce(_ || _)
  val oldestCanCAS     = casCandidate.zip(isOldest).map { case (c, o) => c && o }.reduce(_ || _)
  val youngerCanCAS    = casCandidate.zip(isOldest).map { case (c, o) => c && !o }.reduce(_ || _)
  val chosenWasOldest  = VecInit(isOldest)(columnArbiter.io.chosen)
  io.stats.casReordered        := HBMStatCounter(colValid && !chosenWasOldest)
  io.stats.hitBehindMissCycles := HBMStatCounter(oldestMiss && youngerHit)
  io.stats.bypassableCycles    := HBMStatCounter(!oldestCanCAS && youngerCanCAS)

  val windowOcc = PopCount(refList.map(_.valid))
  io.stats.winOcc.zipWithIndex.foreach { case (c, k) => c := HBMStatCounter(windowOcc === k.U) }

  if (cfg.schedTrace) {
    val nReady = PopCount(refList.map(r => r.valid && r.bits.isReady))
    val nLegal = PopCount(casLegal)
    val chosen = columnArbiter.io.chosen
    // Valid entries older than the chosen one (same queue only, with split queues)
    val older  = PopCount(refList.zipWithIndex.map { case (r, i) =>
      r.valid && i.U < chosen && r.bits.xaction.isWrite === columnArbiter.io.out.bits.xaction.isWrite
    })
    val olderAll = PopCount(refList.zipWithIndex.map { case (r, i) => r.valid && i.U < chosen })
    val olderMiss = PopCount(refList.zipWithIndex.map { case (r, i) => r.valid && i.U < chosen && !r.bits.isReady })
    val count = PopCount(refList.map(_.valid))
    when(colValid) {
      printf(
        "HBMCAS,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d\n",
        tCycle, columnArbiter.io.out.bits.xaction.id, columnArbiter.io.out.bits.xaction.isWrite, colPC, colBank,
        olderAll, older, olderMiss, count, nReady, nLegal,
      )
    }
    def acc(inc: UInt): UInt = { val r = RegInit(0.U(48.W)); r := r + inc; r }
    val sumOcc   = acc(count)
    val sumReady = acc(nReady)
    val sumLegal = acc(nLegal)
    val sumHitCand = acc(PopCount(refList.zip(isOldest).map { case (r, o) => r.valid && r.bits.isReady && !o }))
    val rowBusUsed = acc((rowBusBusy || selectedRowCmd =/= cmd_nop).asUInt)
    val colBusUsed = acc(colValid.asUInt)
    // Why each PC's data bus has no line this cycle (one line holds the bus tCCDS cycles)
    val perPC = Seq.tabulate(hbmKey.maxPseudoChannels) { pc =>
      val tr    = pcStateTrackers(pc).io.pc
      val here  = refList.map(r => r.valid && r.bits.pcAddrOH(pc))
      val busy  = RegInit(0.U(16.W))
      val cas   = colValid && colPC === pc.U
      when(cas) { busy := timings.tCCDS - 1.U }.elsewhen(busy =/= 0.U) { busy := busy - 1.U }
      val open  = !cas && busy === 0.U
      val ready = refList.zip(here).map { case (r, h) => h && r.bits.isReady }
      val canR  = VecInit(tr.banks.map(_.canCASR)).asUInt
      val canW  = VecInit(tr.banks.map(_.canCASW)).asUInt
      val bankOk = refList.zip(ready).map { case (r, x) =>
        x && (Mux(r.bits.xaction.isWrite, canW, canR) & r.bits.bankAddrOH).orR
      }
      val bgOk = refList.zip(bankOk).map { case (r, x) =>
        x && (Mux(r.bits.xaction.isWrite, tr.bgCanCASW.asUInt, tr.bgCanCASR.asUInt) & r.bits.bankGroupAddrOH).orR
      }
      val pcOk = refList.zip(bankOk).map { case (r, x) => x && Mux(r.bits.xaction.isWrite, tr.canCASW, tr.canCASR) }
      val legalHere  = refList.zip(casLegal).map { case (r, l) => l && r.bits.pcAddrOH(pc) }
      val actLegal   = refList.zip(here).map { case (r, h) => h && !r.bits.isReady && canLegallyACT(r.bits) }
      val preLegal   = refList.zip(here).map { case (r, h) =>
        h && !r.bits.isReady && canLegallyPRE(r.bits) }
      val wantsBank  = refList.zip(here).map { case (r, h) =>
        h && !r.bits.isReady && (VecInit(tr.banks.map(_.canACT)).asUInt & r.bits.bankAddrOH).orR }
      val any = (x: Seq[Bool]) => x.reduce(_ || _)
      val refPend = any(refList.zip(here).map { case (r, h) => h && pendingRefreshBlocks(r.bits) })
      val cats = Seq(
        (cas || busy =/= 0.U),                 // 0 data
        !any(here),                            // 1 empty: no request for this PC in the window
        any(legalHere),                        // 2 legal CAS exists (column bus given to the other PC, or drain mode)
        any(bgOk) && !any(pcOk),               // 3 read/write turnaround
        any(bankOk) && any(pcOk),              // 4 same-bank-group tCCDL (or a mix of 3 and tCCDL)
        any(bankOk),                           // 5 turnaround and bank group both
        any(ready) && refPend,                 // 6 row open, refresh pending
        any(ready),                            // 7 row open, bank column timing (tRCD)
        refPend && !any(actLegal) && !any(preLegal), // 8 refresh
        any(actLegal) || any(preLegal),        // 9 row command legal but the row bus or policy gave it to another
        any(wantsBank),                        // 10 ACT held by tRRD / tFAW / row-bus ACT second cycle
        true.B,                                // 11 bank row timing (tRP, tRC, tRAS, tRTP, tWR)
      )
      val first = cats.scanLeft(false.B)(_ || _).init.zip(cats).map { case (before, c) => !before && c }
      (first.map(f => acc(f.asUInt)), acc(Mux(open, 1.U, 0.U)))
    }
    when(tCycle(9, 0) === 0.U) {
      printf("HBMSTAT,%d,%d,%d,%d,%d,%d,%d", tCycle, sumOcc, sumReady, sumLegal, sumHitCand, rowBusUsed, colBusUsed)
      perPC.foreach { case (c, _) => c.foreach(x => printf(",%d", x)) }
      printf("\n")
    }
  }

  // Dump both command streams (pseudo channel printed in the rank position).
  // Row bus: activate / precharge / refresh / refsb; column bus: read / write.
  // Multi-channel configurations prefix every line with "m<edge base>ch<N>:"
  // so that several bridges sharing one console, and the channels within each,
  // can be separated. A 1-channel model on a striped FASED port uses the
  // stripe index instead. A contiguous one-channel edge leaves the historical
  // format unchanged.
  val monitorPrefix =
    if (hbmKey.maxChannels > 1) FasedEdgeBase().map(b => s"m${b.toString(16)}").getOrElse("") + s"ch$chIdx:"
    else FasedStripePort().map(i => s"ch$i:").getOrElse("")

  val rowCmdMonitor = Module(new CommandBusMonitor(monitorPrefix))
  rowCmdMonitor.io.cmd     := selectedRowCmd
  rowCmdMonitor.io.rank    := rowPC
  rowCmdMonitor.io.bank    := rowBank
  rowCmdMonitor.io.row     := cmdRow
  rowCmdMonitor.io.autoPRE := false.B

  val colCmdMonitor = Module(new CommandBusMonitor(monitorPrefix))
  colCmdMonitor.io.cmd     := selectedColCmd
  colCmdMonitor.io.rank    := colPC
  colCmdMonitor.io.bank    := colBank
  colCmdMonitor.io.row     := 0.U
  colCmdMonitor.io.autoPRE := casAutoPRE
}

// ============================================================================
// The timing model
// ============================================================================

class HBMModelIO(val cfg: HBMModelConfig)(implicit p: Parameters) extends TimingModelIO()(p) {
  val mmReg = new HBMMMRegIO(cfg)
}

class HBMModel(cfg: HBMModelConfig)(implicit p: Parameters)
    extends TimingModel(cfg)(p)
    with HasDRAMMASConstants {

  val longName = if (cfg.hbmKey.hbm3) "HBM3 Pseudo-Channel First-Ready FCFS MAS" else "HBM2 Pseudo-Channel First-Ready FCFS MAS"
  def printTimingModelGenerationConfig: Unit = {}

  /** ************************** CHISEL BEGINS ********************************
    */
  lazy val io = IO(new HBMModelIO(cfg))

  val hbmKey    = cfg.hbmKey
  val nChannels = hbmKey.maxChannels

  // Shared front-end: the single AXI4 port bounds request-acceptance
  // bandwidth to one transaction per cycle regardless of channel count.
  val xactionScheduler = cfg.splitRW match {
    case None    => Module(new UnifiedFIFOXactionScheduler(p(NastiKey), cfg.transactionQueueDepth, cfg))
    case Some(_) => Module(new SplitFIFOXactionScheduler(p(NastiKey), cfg.transactionQueueDepth / 2, cfg))
  }
  xactionScheduler.io.req          <> nastiReq
  xactionScheduler.io.pendingAWReq := pendingAWReq.value
  xactionScheduler.io.pendingWReq  := pendingWReq.value

  // Decode the next transaction's HBM coordinates once, then dispatch it to
  // the channel selected by the (runtime-programmable) chAddr bits. The
  // isReady / mayPRE flags depend on channel-local scheduler state, so the
  // owning channel recomputes them at acceptance time.
  val newReference = Wire(Decoupled(new HBMEntry(p(NastiKey), cfg)))
  newReference.valid := xactionScheduler.io.nextXaction.valid
  newReference.bits.decode(xactionScheduler.io.nextXaction.bits, io.mmReg)
  newReference.bits.isReady := false.B // recomputed by the owning channel
  newReference.bits.mayPRE  := false.B // recomputed by the owning channel

  // Channel select: constant 0 in single-channel configurations (whose
  // decode and register set are unchanged), programmable otherwise.
  // On a striped FASED port the reported id is the memory-port index, which
  // is constant for this instance (the port already filtered the address).
  val chSel = io.mmReg.chAddr
    .map(_.getSubAddr(xactionScheduler.io.nextXaction.bits.addr))
    .getOrElse(0.U)
  val reportCh = FasedStripePort().map(_.U).getOrElse(chSel)

  val channels = Seq.tabulate(nChannels) { i => Module(new HBMChannelScheduler(cfg, i)) }
  channels.zipWithIndex.foreach { case (channel, i) =>
    channel.io.newReference.valid := newReference.valid && chSel === i.U
    channel.io.newReference.bits  := newReference.bits

    channel.io.timings             := io.mmReg.hbmTimings
    channel.io.tCCDR.zip(io.mmReg.tCCDR).foreach { case (c, r) => c := r }
    channel.io.hbm3Timings.zip(io.mmReg.hbm3Timings).foreach { case (c, r) => c := r }
    channel.io.openPagePolicy      := io.mmReg.openPagePolicy
    channel.io.perBankRefresh      := io.mmReg.perBankRefresh
    channel.io.refsbIdleFirst      := io.mmReg.refsbIdleFirst
    channel.io.refsbMaxPostponed   := io.mmReg.refsbMaxPostponed
    channel.io.refsbIdleAge        := io.mmReg.refsbIdleAge
    channel.io.refsbYield          := io.mmReg.refsbYield
    channel.io.refsbLRU            := io.mmReg.refsbLRU
    channel.io.refsbAgeScale       := io.mmReg.refsbAgeScale
    channel.io.schedulerWindowSize := io.mmReg.schedulerWindowSize
    channel.io.pcsInUse            := io.mmReg.pcAddr.maskToOH()
    channel.io.backendLatency      := io.mmReg.backendLatency
    channel.io.tCycle              := tCycle
    channel.io.schedPolicy         := io.mmReg.schedPolicy
    channel.io.rowHitCap           := io.mmReg.rowHitCap
    channel.io.split.zip(io.mmReg.split).foreach { case (c, r) => c := r }
    io.mmReg.chStats(i)            := channel.io.stats
    io.mmReg.frontStats.dispatched(i) := HBMStatCounter(channel.io.newReference.fire)
  }
  newReference.ready                    := VecInit(channels.map(_.io.newReference.ready))(chSel)
  xactionScheduler.io.nextXaction.ready := newReference.ready
  io.mmReg.frontStats.holBlockedCycles  := HBMStatCounter(newReference.valid && !newReference.ready)

  // Split queues: writes have their own FIFO and dispatch path
  val newWriteReference = xactionScheduler match {
    case split: SplitFIFOXactionScheduler =>
      val w   = Wire(Decoupled(new HBMEntry(p(NastiKey), cfg)))
      w.valid := split.nextWrite.valid
      w.bits.decode(split.nextWrite.bits, io.mmReg)
      w.bits.isReady := false.B
      w.bits.mayPRE  := false.B
      val sel = io.mmReg.chAddr.map(_.getSubAddr(split.nextWrite.bits.addr)).getOrElse(0.U)
      channels.zipWithIndex.foreach { case (channel, i) =>
        channel.io.newWriteReference.get.valid := w.valid && sel === i.U
        channel.io.newWriteReference.get.bits  := w.bits
      }
      w.ready               := VecInit(channels.map(_.io.newWriteReference.get.ready))(sel)
      split.nextWrite.ready := w.ready
      Some((w, split.nextWrite.bits.addr))
    case _                                => None
  }

  // --------------------------------------------------------------------
  // Optional request trace (cfg.requestTrace): one CSV line per memory
  // transaction as it is accepted into a channel's scheduler, using the
  // exact same runtime-programmable decode the scheduler itself uses. Format:
  //   HBMREQ,<tCycle>,<isWrite>,<addr hex>,<axi id>,<axi len>,
  //          <channel>,<pseudo channel>,<bank group>,<bank>,<row hex>
  // Purely observational: no state, no effect on newReference readiness.
  // --------------------------------------------------------------------
  if (cfg.requestTrace) {
    when(newReference.fire) {
      printf(
        "HBMREQ,%d,%d,%x,%d,%d,%d,%d,%d,%d,%x\n",
        tCycle,
        newReference.bits.xaction.isWrite,
        xactionScheduler.io.nextXaction.bits.addr,
        newReference.bits.xaction.id,
        newReference.bits.xaction.len,
        reportCh,
        newReference.bits.pcAddr,
        newReference.bits.bankGroupAddr,
        newReference.bits.bankAddr,
        newReference.bits.rowAddr,
      )
    }
    newWriteReference.foreach { case (w, addr) =>
      when(w.fire) {
        printf(
          "HBMREQ,%d,%d,%x,%d,%d,%d,%d,%d,%d,%x\n",
          tCycle, w.bits.xaction.isWrite, addr, w.bits.xaction.id, w.bits.xaction.len, reportCh, w.bits.pcAddr,
          w.bits.bankGroupAddr, w.bits.bankAddr, w.bits.rowAddr,
        )
      }
    }
  }

  // Merge per-channel completions onto the shared AXI4 response channels.
  // Responses drain at one per cycle (the AXI4 port's bandwidth); channels
  // with simultaneously-completed transactions queue them in their own
  // backend pipes, so one channel's completions never stall another
  // channel's command scheduling.
  val readCompletionArb  = Module(new RRArbiter(new ReadResponseMetaData(p(NastiKey)), nChannels))
  val writeCompletionArb = Module(new RRArbiter(new WriteResponseMetaData(p(NastiKey)), nChannels))
  readCompletionArb.io.in.zip(channels).foreach { case (in, channel) => in <> channel.io.completedRead }
  writeCompletionArb.io.in.zip(channels).foreach { case (in, channel) => in <> channel.io.completedWrite }
  rResp <> readCompletionArb.io.out
  wResp <> writeCompletionArb.io.out
}
