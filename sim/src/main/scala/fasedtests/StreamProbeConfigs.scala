// See LICENSE for license details.
package firesim.fasedtests

import org.chipsalliance.cde.config.Config

import firesim.configs._
import firesim.lib.nasti.NastiParameters

/** Configs for StreamProbe (HBM validation, 2026-11-17).
  *
  * Target: one 256-bit AXI port (32 B beats, as the DirDP GPU ports), 8 ID bits (256 distinct IDs, one per outstanding
  * request), 29 address bits (512 MiB, the GPU-bridge region size used by fased_conf.py).
  */
class StreamProbeConfig
    extends Config((_, _, _) => {
      case BeatBytes        => 32
      case IDBits           => 8
      case AddrBits         => 29
      case junctions.NastiKey => NastiParameters(256, 29, 8)
    })

// The DirDP images pass the target AXI edge to FASED, which sizes the functional model for 64 B (2-beat) transfers and
// for the masters' per-ID reuse. StreamProbe passes no edge, so set both explicitly: 2-beat bursts, and one outstanding
// request per AXI ID (StreamProbe never reuses an outstanding ID). Without the per-ID bound FASED assumes 256 in flight
// per ID x 256 IDs, and its host-side AXI4ToTL / TLError width-adapter path gets 2^16 TL sources; the Verilator C++
// of that path needed > 190 GB per cc1plus. Neither setting changes the timing model.
class WithProbeTransferLen
    extends Config((_, _, up) => { case BaseParamsKey =>
      up(BaseParamsKey).copy(maxReadLength = 2, maxWriteLength = 2, maxReadsPerID = Some(1), maxWritesPerID = Some(1))
    })

// I3 memory model: one HBM2 channel, window 32, 32 completions, 256 reads / writes in flight.
class StreamProbeHBM1chF2Config
    extends Config(
      new WithProbeTransferLen ++
        new HBM2FRFCFS16GBSingleChW32Reads256Stats ++
        new midas.F2Config
    )

// I1 memory model: four HBM2 channels, window 8, 128-entry FIFO, 256 reads / writes in flight.
class StreamProbeHBM4chF2Config
    extends Config(
      new WithProbeTransferLen ++
        new HBM2FRFCFS16GBQuadChannelReads256Stats ++
        new midas.F2Config
    )

// I5 memory model: one DDR3 channel (4 ranks x 8 banks), window 32, 256 reads / writes in flight.
class StreamProbeDDR3F2Config
    extends Config(
      new WithProbeTransferLen ++
        new FRFCFS8GBQuadRankW32Reads256Stats ++
        new midas.F2Config
    )

// I3 model with the per-request HBMREQ trace (diagnostics only).
class StreamProbeHBM1chTraceF2Config
    extends Config(
      new WithProbeTransferLen ++
        new WithHBMRequestTrace ++
        new HBM2FRFCFS16GBSingleChW32Reads256Stats ++
        new midas.F2Config
    )
