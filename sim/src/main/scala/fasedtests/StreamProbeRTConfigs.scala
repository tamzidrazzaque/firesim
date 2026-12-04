// See LICENSE for license details.
package firesim.fasedtests

import org.chipsalliance.cde.config.Config

import firesim.configs._

// Controller experiments, 2026-11-30 (paper/DATA/hbm_controller_20261130). All carry the scheduler trace (metasim only).
class ProbeRTW32F2Config extends Config(new WithProbeTransferLen ++ new WithHBMSchedTrace ++ new HBM2FRFCFS16GBSingleChW32Reads256Stats ++ new midas.F2Config)
class ProbeRTW64F2Config extends Config(new WithProbeTransferLen ++ new WithHBMSchedTrace ++ new HBM2FRFCFS16GBSingleChW64Reads256Stats ++ new midas.F2Config)
class ProbeRTW128F2Config extends Config(new WithProbeTransferLen ++ new WithHBMSchedTrace ++ new HBM2FRFCFS16GBSingleChW128Reads256Stats ++ new midas.F2Config)
class ProbeRTW256F2Config extends Config(new WithProbeTransferLen ++ new WithHBMSchedTrace ++ new HBM2FRFCFS16GBSingleChW256Reads256Stats ++ new midas.F2Config)
class ProbeRTSplit128F2Config extends Config(new WithProbeTransferLen ++ new WithHBMSchedTrace ++ new HBM2FRFCFS16GBSingleChSplit128Reads256Stats ++ new midas.F2Config)
class ProbeRTDDR3W32F2Config extends Config(new WithProbeTransferLen ++ new FRFCFS8GBQuadRankW32Reads256Stats ++ new midas.F2Config)
class ProbeRTDDR3W256F2Config extends Config(new WithProbeTransferLen ++ new FRFCFS8GBQuadRankW256Reads256Stats ++ new midas.F2Config)
class ProbeRTDDR3W256B32F2Config extends Config(new WithProbeTransferLen ++ new FRFCFS8GBQuadRankW256B32Reads256Stats ++ new midas.F2Config)
// HBM3 (JESD238B.01, 2026-12-03, paper/DATA/hbm3_20261203). All carry the scheduler trace (metasim only).
class ProbeRTH3W32F2Config extends Config(new WithProbeTransferLen ++ new WithHBMSchedTrace ++ new HBM3FRFCFS8HiSingleChW32Reads256Stats ++ new midas.F2Config)
class ProbeRTH3W256F2Config extends Config(new WithProbeTransferLen ++ new WithHBMSchedTrace ++ new HBM3FRFCFS8HiSingleChW256Reads256Stats ++ new midas.F2Config)
class ProbeRTH3Split128F2Config extends Config(new WithProbeTransferLen ++ new WithHBMSchedTrace ++ new HBM3FRFCFS8HiSingleChSplit128Reads256Stats ++ new midas.F2Config)
class ProbeRTH316BW32F2Config extends Config(new WithProbeTransferLen ++ new WithHBMSchedTrace ++ new HBM3FRFCFS16BankSingleChW32Reads256Stats ++ new midas.F2Config)
class ProbeRTH316BW256F2Config extends Config(new WithProbeTransferLen ++ new WithHBMSchedTrace ++ new HBM3FRFCFS16BankSingleChW256Reads256Stats ++ new midas.F2Config)
