// See LICENSE for license details.

package goldengate.tests

import org.scalatest.flatspec.AnyFlatSpec

import org.chipsalliance.cde.config.{Config, Parameters}

import junctions.NastiKey
import firesim.lib.nasti.NastiParameters
import midas.models._

/** Elaborates the FASED HBM2 timing model (and the DDR3 FR-FCFS model as a
  * control) to catch hardware construction errors: width mismatches, invalid
  * connections, unassigned wires, etc.
  */
class HBMModelSpec extends AnyFlatSpec with ElaborationUtils {

  implicit val p: Parameters = new Config((_, _, _) => { case NastiKey =>
    NastiParameters(dataBits = 64, addrBits = 32, idBits = 4)
  })

  def baseParams = BaseParams(maxReads = 16, maxWrites = 16)

  def hbmConfig = HBMModelConfig(
    hbmKey                = HBMOrganizationParams(
      maxPseudoChannels = 2,
      maxBankGroups     = 4,
      banksPerGroup     = 4,
      channelSize       = BigInt(1) << 34,
    ),
    schedulerWindowSize   = 8,
    transactionQueueDepth = 8,
    params                = baseParams,
  )

  def frfcfsConfig = FirstReadyFCFSConfig(
    dramKey               = DramOrganizationParams(maxBanks = 8, maxRanks = 4, dramSize = BigInt(1) << 34),
    schedulerWindowSize   = 8,
    transactionQueueDepth = 8,
    params                = baseParams,
  )

  behavior.of("FirstReadyFCFSModel (control)")

  it should "elaborate and lower to Verilog" in {
    elaborateAndLower(new FirstReadyFCFSModel(frfcfsConfig))
  }

  behavior.of("HBMModel")

  it should "elaborate and lower to Verilog" in {
    elaborateAndLower(new HBMModel(hbmConfig))
  }

  it should "elaborate and lower to Verilog with four channels" in {
    elaborateAndLower(
      new HBMModel(hbmConfig.copy(hbmKey = hbmConfig.hbmKey.copy(maxChannels = 4), requestTrace = true))
    )
  }

  def hbm4Key = new firesim.configs.HBM4FRFCFS16HiQuadChannel().apply(firesim.configs.HBMOrganizationKey)

  it should "take the HBM4 16-High organization from HBM4FRFCFS16HiQuadChannel" in {
    assert(hbm4Key.maxBanks == 64 && hbm4Key.maxBankGroups == 8 && hbm4Key.maxChannels == 4)
    assert(hbm4Key.maxPseudoChannels == 2)
  }

  it should "elaborate and lower to Verilog with the HBM4 16-High organization" in {
    elaborateAndLower(new HBMModel(hbmConfig.copy(hbmKey = hbm4Key, requestTrace = true)))
  }

  def hbm2x8HiKey = new firesim.configs.HBM2FRFCFS8HiQuadChannel().apply(firesim.configs.HBMOrganizationKey)

  it should "take the HBM2 8-High organization from HBM2FRFCFS8HiQuadChannel" in {
    assert(hbm2x8HiKey.maxBanks == 32 && hbm2x8HiKey.maxBankGroups == 8 && hbm2x8HiKey.banksPerGroup == 4)
    assert(hbm2x8HiKey.maxChannels == 4 && hbm2x8HiKey.maxPseudoChannels == 2 && hbm2x8HiKey.sidBits == 1)
    assert((0 until 8).map(hbm2x8HiKey.sidOfGroup) == Seq(0, 0, 0, 0, 1, 1, 1, 1))
  }

  it should "elaborate and lower to Verilog with the HBM2 8-High organization" in {
    elaborateAndLower(new HBMModel(hbmConfig.copy(hbmKey = hbm2x8HiKey, requestTrace = true)))
  }

  it should "add the tCCDR register only to organizations with stack-ID bits" in {
    def names(cfg: HBMModelConfig) = {
      val regs = new HBMMMRegIO(cfg)
      regs.registers.map { case (elem, _) => regs.getName(elem) }.toSet
    }
    val quad = hbmConfig.copy(hbmKey = hbmConfig.hbmKey.copy(maxChannels = 4))
    assert(!names(hbmConfig).contains("tCCDR") && !names(quad).contains("tCCDR"))
    assert(!names(hbmConfig.copy(hbmKey = hbm4Key)).contains("tCCDR"))
    assert(names(hbmConfig.copy(hbmKey = hbm2x8HiKey)) == names(quad) + "tCCDR")
  }

  it should "provide enough default backend entries to fill one 8-byte AXI port" in {
    assert(hbmConfig.backendKey.readDepth == 8)
    assert(hbmConfig.backendKey.writeDepth == 8)
    // A 32-byte CAS occupies four cycles at the AXI width. With tCAS=17
    // and backendLatency=2, at least five in-flight read completions are
    // needed before the backend stops being the throughput limiter.
    assert(hbmConfig.backendKey.readDepth >= math.ceil((17.0 + 2.0) / 4.0).toInt)
    elaborateAndLower(new HBMModel(hbmConfig))
  }

  it should "default to round-robin REFSB without postponement or bank hashing" in {
    val regs     = new HBMMMRegIO(hbmConfig)
    val defaults = regs.registers.map { case (elem, setting) => regs.getName(elem) -> setting }.toMap
    assert(defaults("refsbIdleFirst").default == 0)
    assert(defaults("refsbMaxPostponed").default == 0)
    assert(defaults("refsbIdleAge").default == 0)
    assert(defaults("refsbYield").default == 0)
    assert(defaults("refsbLRU").default == 0)
    assert(defaults("refsbAgeScale").default == 0)
    assert(defaults("bankXorHash").default == 0)
  }

  it should "cap REFSB postponement within JESD270-4A 6.3.2.5" in {
    for (cfg <- Seq(hbmConfig, hbmConfig.copy(hbmKey = hbm4Key), hbmConfig.copy(hbmKey = hbm2x8HiKey))) {
      val regs     = new HBMMMRegIO(cfg)
      val defaults = regs.registers.map { case (elem, setting) => regs.getName(elem) -> setting }.toMap
      val banks    = cfg.hbmKey.maxBanks
      val maxOwed  = defaults("refsbMaxPostponed").max.get.toInt
      assert(maxOwed == 6 * banks)
      // Worst case between two refreshes of one bank: it opens one set and
      // closes the next, and up to maxOwed + 1 refreshes are owed meanwhile.
      assert((2 * banks - 1 + maxOwed + 1) <= 9 * banks)
      // A catch-up from maxOwed + 1 owed, plus one accrual, refreshes a bank
      // at most this often within tREFI.
      assert(math.ceil((maxOwed + 1 + banks).toDouble / banks).toInt <= 9)
      // At most eight all-bank refreshes' worth may be postponed.
      assert(maxOwed + 1 <= 8 * banks)
      assert(defaults("refsbIdleAge").max.contains(4095))
    }
  }

  it should "encode HBM4-8000 from the printed JESD270-4A values plus documented fills" in {
    val t = HBMTimingTables.hbm4_8000
    assert(t.keySet == HBMTimingTables.hbm2_2000.keySet)
    // Printed by Table 107/108. One cycle is 0.5 ns.
    assert(t("tCCDS") == 2 && t("tCCDL") == 5 && t("tRREFD") == 16)
    assert(t("tRFCSB") == 560 && t("tRFC") == 900 && t("tREFI") == 7800)
    // Table 99 IDD example, not a minimum. nRAS + nRP = nRC.
    assert(t("tRAS") == 66 && t("tRP") == 30 && t("tRC") == 96)
    assert(t("tRC") == t("tRAS") + t("tRP"))
    // Not printed. HBM2-2000 nanoseconds, rounded up at 0.5 ns.
    assert(t("tCAS") == 28 && t("tRCDRD") == 28 && t("tRCDWR") == 24)
    assert(t("tCWD") == 10 && t("tRRDS") == 8 && t("tRRDL") == 8 && t("tFAW") == 30)
    assert(t("tWTRS") == 12 && t("tWTRL") == 16 && t("tRTP") == 10 && t("tWR") == 32)
  }

  it should "have complete HBM2 timing tables" in {
    val timings = new HBMProgrammableTimings()
    val fields  = timings.registers.map { case (elem, _) => timings.getName(elem) }.toSet
    for ((table, name) <- HBMTimingTables.grades) {
      assert(
        fields.subsetOf(table.keySet) && table.keySet.subsetOf(fields),
        s"Timing table '${name}' keys must exactly match HBMProgrammableTimings fields",
      )
    }
  }

  // ---- HBM3 (JESD238B.01), 2026-12-03 ----
  def hbm3Key     = new firesim.configs.HBM3FRFCFS8HiSingleChW32Reads256Stats().apply(firesim.configs.HBMOrganizationKey)
  def hbm3QuadKey = new firesim.configs.HBM3FRFCFS8HiQuadChannelReads256Stats().apply(firesim.configs.HBMOrganizationKey)
  def hbm3x16Key  = new firesim.configs.HBM3FRFCFS16BankSingleChW32Reads256Stats().apply(firesim.configs.HBMOrganizationKey)
  def i3Key       = new firesim.configs.HBM2FRFCFS16GBSingleChW32Reads256Stats().apply(firesim.configs.HBMOrganizationKey)

  it should "take the HBM3 8-High organization (32 banks, SID, 4 banks per group) from the HBM3 configs" in {
    for (k <- Seq(hbm3Key, hbm3QuadKey)) {
      assert(k.hbm3 && k.maxBanks == 32 && k.maxBankGroups == 8 && k.banksPerGroup == 4 && k.sidBits == 1)
      assert(k.maxPseudoChannels == 2)
      assert((0 until 8).map(k.sidOfGroup) == Seq(0, 0, 0, 0, 1, 1, 1, 1))
    }
    assert(hbm3Key.maxChannels == 1 && hbm3QuadKey.maxChannels == 4)
    assert(hbm3x16Key.hbm3 && hbm3x16Key.maxBanks == 16 && hbm3x16Key.sidBits == 0)
    // The HBM2 configurations are untouched
    for (k <- Seq(i3Key, hbm2x8HiKey, hbm4Key)) assert(!k.hbm3)
  }

  it should "elaborate and lower to Verilog with the HBM3 organizations" in {
    elaborateAndLower(new HBMModel(hbmConfig.copy(hbmKey = hbm3Key, requestTrace = true, schedTrace = true)))
    elaborateAndLower(new HBMModel(hbmConfig.copy(hbmKey = hbm3QuadKey, requestTrace = true)))
    elaborateAndLower(new HBMModel(hbmConfig.copy(hbmKey = hbm3x16Key)))
    elaborateAndLower(
      new HBMModel(hbmConfig.copy(hbmKey = hbm3Key, schedulerWindowSize = 64, splitRW = Some(HBMSplitQueueParams(32, 32))))
    )
  }

  it should "add tRTW and tPPD only to HBM3, and keep every HBM2 register" in {
    def keys(cfg: HBMModelConfig) = new HBMMMRegIO(cfg).getDefaults().map(_._1).toSet
    val h2   = keys(hbmConfig.copy(hbmKey = hbm2x8HiKey))
    val h3   = keys(hbmConfig.copy(hbmKey = hbm3QuadKey))
    assert(h3 == h2 ++ Set("hbm3Timings_tRTW", "hbm3Timings_tPPD"))
    assert(!keys(hbmConfig.copy(hbmKey = i3Key)).exists(_.startsWith("hbm3")))
    assert(keys(hbmConfig.copy(hbmKey = hbm3x16Key)) == keys(hbmConfig.copy(hbmKey = i3Key)) ++ Set("hbm3Timings_tRTW", "hbm3Timings_tPPD"))
  }

  it should "expose the merged scheduling policies (0 FR-FCFS .. 4 strict FCFS) and rowHitCap on HBM2 and HBM3" in {
    for (key <- Seq(i3Key, hbm2x8HiKey, hbm3QuadKey)) {
      val regs     = new HBMMMRegIO(hbmConfig.copy(hbmKey = key))
      val defaults = regs.registers.map { case (elem, setting) => regs.getName(elem) -> setting }.toMap
      assert(defaults("schedPolicy").default == HBMSchedPolicy.frfcfs)
      assert(defaults("schedPolicy").max.contains(BigInt(HBMSchedPolicy.strict)))
      assert(HBMSchedPolicy.strict < (1 << HBMSchedPolicy.bits))
      assert(defaults("rowHitCap").default == 4)
      assert(defaults("rowHitCap").max.contains(BigInt((1 << HBMSchedPolicy.capBits) - 1)))
    }
  }

  it should "encode HBM3-6400 and HBM3 at a 1 GHz CK as in hbm3_timing_sets.json" in {
    val a = HBMTimingTables.hbm3_6400
    val b = HBMTimingTables.hbm3_ck1000
    // native6400_8h (nCK at 625 ps)
    assert(a == Map("tCAS" -> 20, "tCWD" -> 10, "tBL" -> 2, "tCMD" -> 1, "tCCDS" -> 2, "tCCDL" -> 4, "tRRDS" -> 4, "tRRDL" -> 5,
      "tFAW" -> 24, "tWTRS" -> 7, "tWTRL" -> 10, "tRCDRD" -> 31, "tRCDWR" -> 15, "tRP" -> 26, "tRAS" -> 45, "tRC" -> 71,
      "tRTP" -> 9, "tWR" -> 33, "tREFI" -> 6240, "tRFC" -> 560, "tRFCSB" -> 320, "tRREFD" -> 13).map { case (k, v) => k -> BigInt(v) })
    // ck1000_8h (nCK at 1 ns)
    assert(b == Map("tCAS" -> 13, "tCWD" -> 7, "tBL" -> 2, "tCMD" -> 1, "tCCDS" -> 2, "tCCDL" -> 4, "tRRDS" -> 3, "tRRDL" -> 4,
      "tFAW" -> 15, "tWTRS" -> 5, "tWTRL" -> 7, "tRCDRD" -> 20, "tRCDWR" -> 10, "tRP" -> 17, "tRAS" -> 29, "tRC" -> 46,
      "tRTP" -> 6, "tWR" -> 21, "tREFI" -> 3900, "tRFC" -> 350, "tRFCSB" -> 200, "tRREFD" -> 8).map { case (k, v) => k -> BigInt(v) })
    for (t <- Seq(a, b)) {
      assert(t("tRC") == t("tRAS") + t("tRP"))
      assert(t("tRREFD") >= t("tRRDL")) // REFpb -> ACT (tRREFD) never shorter than ACT -> ACT; HBM3 ACT -> REFpb uses tRRD
    }
    // The grade list is positional: HBM3 entries are appended after HBM4
    assert(HBMTimingTables.grades.map(_._1).takeRight(2) == Seq(a, b))
  }
}
