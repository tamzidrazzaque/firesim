// See LICENSE for license details.
package firesim.fasedtests

import chisel3._
import chisel3.util._

import org.chipsalliance.cde.config.Parameters

import junctions._

import firesim.lib.bridges.{
  CompleteConfig,
  FASEDBridge,
  PeekPokeBridge,
  RationalClockBridge,
  ResetPulseBridge,
  ResetPulseBridgeParameters,
}
import firesim.lib.nasti._

/** Fixed synthetic AXI4 streams for FASED bandwidth validation (HBM validation, 2026-11-17).
  *
  * One 256-bit AXI port; every request is one aligned 64 B line (len = 1, size = 5: two 32 B beats). The address
  * sequence of each pattern does not depend on response timing; only the issue times do (bounded by maxFlight, reads +
  * writes counted together, and every outstanding request has a distinct AXI ID).
  *
  *   P1 seq_rd   : read 64 * i, N = 65536
  *   P2 rand_rd  : read 64 * (x_i mod 2^18), x_i from a 32-bit Galois LFSR (right shift; if the shifted-out bit is 1,
  *                 xor 0x80200003), seed 0xACE1, the value before stepping is used. N = 65536
  *   P3 triad    : for k = 0 .. N/3-1: read 64k, read 0x0100_0000 + 64k, write 0x0200_0000 + 64k (strict issue
  *                 order). N = 65538
  *   P4 seq_wr   : write 64 * i, N = 65536
  *   P5 one_bank : read row * 2^15 + colhi * 2^12 + col0 * 2^6, i = row * 16 + colhi * 2 + col0, N = 16384
  *   P6 llm_decode : one decode step of one TinyLlama-1.1B layer, N = 1411440, the segment list StreamProbe.llmSegments
  *                 (same as LLM_SEGMENTS in traces/gen_traces.py). Per segment: blocks of streams x per lines; in a
  *                 block stream s owns lines [s*per, (s+1)*per), streams take turns, `chunk` lines per turn, and stream
  *                 s starts at chunk warp_offset(segment, block, s) of its own lines and wraps (gen_traces.py).
  *
  * The phases run back to back; each starts after the previous one has fully drained and a gap of `gap` idle cycles.
  * Per phase one line is printed:
  *   PROBE,<pattern>,<maxflight>,<startCycle>,<endCycle>,<reads>,<writes>,<bytes>,<error>
  *   PHASH,<pattern>,<maxflight>,<requests>,<hash>   hash = djb2-xor over (line | write << 24) in issue order
  * start = cycle of the first request handshake, end = cycle of the last response handshake (R last or B).
  */
case class ProbePhase(pattern: Int, maxFlight: Int, nOverride: Option[Int] = None) {
  require(pattern >= 1 && pattern <= 6 && maxFlight >= 1 && maxFlight <= 256)
  def n: Int = nOverride.getOrElse(pattern match {
    case 3 => 3 * 21846
    case 5 => 16384
    case 6 => StreamProbe.llmSegments.map(_.lines).sum
    case _ => 65536
  })
}

case class LlmSeg(write: Boolean, baseLine: Int, lines: Int, streams: Int, per: Int, chunk: Int) {
  require(lines % (streams * per) == 0 && per % chunk == 0 && chunk <= per)
}

object StreamProbe {
  // P6: (write, base address >> 6, lines, streams, per, chunk); generated from traces/gen_traces.py LLM_SEGMENTS
  val llmSegments: Seq[LlmSeg] = Seq(
    LlmSeg(false, 0x300000, 64, 1, 64, 1),
    LlmSeg(false, 0x150000, 64, 1, 64, 1),
    LlmSeg(true , 0x300040, 64, 1, 64, 1),
    LlmSeg(false, 0x300040, 64, 1, 64, 1),
    LlmSeg(false, 0x000000, 163840, 16, 64, 8),
    LlmSeg(true , 0x300080, 64, 1, 64, 1),
    LlmSeg(true , 0x200ffe, 2, 1, 2, 1),
    LlmSeg(true , 0x201ffe, 2, 1, 2, 1),
    LlmSeg(true , 0x202ffe, 2, 1, 2, 1),
    LlmSeg(true , 0x203ffe, 2, 1, 2, 1),
    LlmSeg(true , 0x204ffe, 2, 1, 2, 1),
    LlmSeg(true , 0x205ffe, 2, 1, 2, 1),
    LlmSeg(true , 0x206ffe, 2, 1, 2, 1),
    LlmSeg(true , 0x207ffe, 2, 1, 2, 1),
    LlmSeg(false, 0x300080, 64, 1, 64, 1),
    LlmSeg(false, 0x200000, 32768, 32, 1024, 8),
    LlmSeg(true , 0x300400, 512, 1, 512, 1),
    LlmSeg(false, 0x300400, 512, 1, 512, 1),
    LlmSeg(true , 0x3000c0, 64, 1, 64, 1),
    LlmSeg(false, 0x3000c0, 64, 1, 64, 1),
    LlmSeg(false, 0x028000, 131072, 16, 64, 8),
    LlmSeg(false, 0x300000, 64, 1, 64, 1),
    LlmSeg(true , 0x300000, 64, 1, 64, 1),
    LlmSeg(false, 0x300000, 64, 1, 64, 1),
    LlmSeg(false, 0x150040, 64, 1, 64, 1),
    LlmSeg(true , 0x300040, 64, 1, 64, 1),
    LlmSeg(false, 0x300040, 64, 1, 64, 1),
    LlmSeg(false, 0x048000, 720896, 16, 64, 8),
    LlmSeg(true , 0x300100, 176, 1, 176, 1),
    LlmSeg(false, 0x300100, 176, 1, 176, 1),
    LlmSeg(false, 0x0f8000, 360448, 16, 176, 8),
    LlmSeg(false, 0x300000, 64, 1, 64, 1),
    LlmSeg(true , 0x300000, 64, 1, 64, 1)
  )
  val lfsrTaps = BigInt("80200003", 16)
  val lfsrSeed = BigInt("ACE1", 16)
  val allPhases: Seq[ProbePhase] = for (pat <- 1 to 5; mf <- Seq(16, 64, 256)) yield ProbePhase(pat, mf)
}

class StreamProbeDUT(nastiParams: NastiParameters, phases: Seq[ProbePhase], gap: Int)(implicit val p: Parameters)
    extends NastiModule(nastiParams) {
  require(nastiParams.dataBits == 256, s"StreamProbe needs a 256-bit AXI port, got ${nastiParams.dataBits}")
  require(nastiParams.idBits >= 8, "StreamProbe needs 8 AXI ID bits (256 distinct IDs)")
  require(nastiParams.addrBits >= 29, "StreamProbe addresses span a 29-bit region (P6 reaches 0xc017fc0)")
  require(phases.nonEmpty && gap >= 1)

  val io = IO(new Bundle {
    val nasti = new NastiIO(nastiParams)
    val done  = Output(Bool())
    val error = Output(Bool())
  })

  private val nIds    = 256
  private val cntBits = 21

  val cycle = RegInit(0.U(64.W))
  cycle := cycle + 1.U

  val sRun :: sGap :: sDone :: Nil = Enum(3)
  val state                        = RegInit(sGap)
  val gapCnt                       = RegInit(gap.U(32.W))
  val phaseIdx                     = RegInit(0.U(log2Ceil(phases.length + 1).W))

  val patV = VecInit(phases.map(_.pattern.U(3.W)))
  val mfV  = VecInit(phases.map(_.maxFlight.U(9.W)))
  val nV   = VecInit(phases.map(_.n.U(cntBits.W)))
  val lastPhase = phaseIdx === (phases.length - 1).U
  val pat  = patV(phaseIdx)
  val mf   = mfV(phaseIdx)
  val n    = nV(phaseIdx)

  val issued     = RegInit(0.U(cntBits.W))
  val completed  = RegInit(0.U(cntBits.W))
  val nReads     = RegInit(0.U(cntBits.W))
  val nWrites    = RegInit(0.U(cntBits.W))
  val started    = RegInit(false.B)
  val startCycle = RegInit(0.U(64.W))
  val endCycle   = RegInit(0.U(64.W))
  val error      = RegInit(false.B)

  // Address generators.
  val lfsr = RegInit(StreamProbe.lfsrSeed.U(32.W))
  val k    = RegInit(0.U(16.W)) // triad iteration
  val sub  = RegInit(0.U(2.W))  // triad step: 0 = A, 1 = B, 2 = C

  val lfsrNext = Mux(lfsr(0), (lfsr >> 1) ^ StreamProbe.lfsrTaps.U(32.W), lfsr >> 1)
  val lineSeq  = issued
  val p5Addr   = Cat(issued(13, 4), issued(3, 1), 0.U(5.W), issued(0), 0.U(6.W)) // row<<15|colhi<<12|col0<<6
  val kLine     = Cat(k, 0.U(6.W))
  val triadAddr = Mux(sub === 0.U, kLine, Mux(sub === 1.U, BigInt(0x01000000L).U + kLine, BigInt(0x02000000L).U + kLine))
  // P6 segment walker.
  private val segs = StreamProbe.llmSegments
  val segIdx    = RegInit(0.U(log2Ceil(segs.length + 1).W))
  val segCnt    = RegInit(0.U(cntBits.W)) // requests issued in this segment
  val blkOff    = RegInit(0.U(cntBits.W)) // block start, lines
  val rOff      = RegInit(0.U(cntBits.W)) // turn offset inside the stream's lines
  val blkIdx    = RegInit(0.U(10.W))
  val sIdx      = RegInit(0.U(6.W))
  val streamOff = RegInit(0.U(cntBits.W)) // sIdx * per
  val cIdx      = RegInit(0.U(4.W))
  val sgWrite   = VecInit(segs.map(_.write.B))(segIdx)
  val sgBase    = VecInit(segs.map(_.baseLine.U(24.W)))(segIdx)
  val sgLines   = VecInit(segs.map(_.lines.U(cntBits.W)))(segIdx)
  val sgStreams = VecInit(segs.map(_.streams.U(7.W)))(segIdx)
  val sgPer     = VecInit(segs.map(_.per.U(cntBits.W)))(segIdx)
  val sgChunk   = VecInit(segs.map(_.chunk.U(5.W)))(segIdx)
  val sgNch     = VecInit(segs.map(s => (s.per / s.chunk).U(cntBits.W)))(segIdx)
  // Start chunk of this stream: 32-bit hash of (segment, block, stream) mod chunks per stream (warp_offset()).
  val hKey      = Cat(segIdx.pad(6)(5, 0), blkIdx, sIdx)
  val hX1       = (hKey * BigInt("9E3779B1", 16).U(32.W))(31, 0)
  val hX2       = hX1 ^ (hX1 >> 15)
  val hX3       = (hX2 * BigInt("85EBCA6B", 16).U(32.W))(31, 0)
  val hX4       = hX3 ^ (hX3 >> 13)
  val rot       = Mux(sgStreams === 1.U, 0.U, (hX4 % sgNch) * sgChunk)
  val rSum      = rOff +& rot
  val rr        = Mux(rSum >= sgPer, rSum - sgPer, rSum)
  val p6Line    = sgBase +& blkOff +& streamOff +& rr +& cIdx
  val p6Addr    = Cat(p6Line(22, 0), 0.U(6.W))

  val reqAddr = Mux(
    pat === 2.U,
    Cat(lfsr(17, 0), 0.U(6.W)),
    Mux(pat === 3.U, triadAddr, Mux(pat === 5.U, p5Addr, Mux(pat === 6.U, p6Addr, Cat(lineSeq, 0.U(6.W))))),
  )
  val reqIsWrite = pat === 4.U || (pat === 3.U && sub === 2.U) || (pat === 6.U && sgWrite)

  // Address-stream hash (all patterns): djb2-xor over (line | write << 24).
  val hash = RegInit(5381.U(32.W))

  // Distinct IDs for every outstanding request (reads and writes share one ID space).
  val busy     = RegInit(VecInit(Seq.fill(nIds)(false.B)))
  val rBeat    = RegInit(VecInit(Seq.fill(nIds)(false.B))) // read beats received so far for this ID (0 or 1)
  val isWr     = RegInit(VecInit(Seq.fill(nIds)(false.B)))
  val freeOH   = PriorityEncoderOH(busy.map(!_))
  val anyFree  = busy.map(!_).reduce(_ || _)
  val freeId   = OHToUInt(freeOH)
  val inflight = issued - completed

  // Owed W bursts (two beats each) for accepted AWs.
  val wOwed = RegInit(0.U(10.W))
  val wBeat = RegInit(false.B)

  val canIssue = state === sRun && issued < n && inflight < mf && anyFree && wOwed < 255.U

  io.nasti.ar.bits  := NastiReadAddressChannel(nastiParams, id = freeId, addr = reqAddr, size = 5.U, len = 1.U)
  io.nasti.ar.valid := canIssue && !reqIsWrite
  io.nasti.aw.bits  := NastiWriteAddressChannel(nastiParams, id = freeId, addr = reqAddr, size = 5.U, len = 1.U)
  io.nasti.aw.valid := canIssue && reqIsWrite

  io.nasti.w.bits  := NastiWriteDataChannel(nastiParams, data = Fill(8, cycle(31, 0)), last = wBeat)
  io.nasti.w.valid := wOwed =/= 0.U
  val wLastFire = io.nasti.w.fire && wBeat
  when(io.nasti.w.fire) { wBeat := !wBeat }
  wOwed := wOwed + io.nasti.aw.fire.asUInt - wLastFire.asUInt

  io.nasti.r.ready := true.B
  io.nasti.b.ready := true.B

  val reqFire = io.nasti.ar.fire || io.nasti.aw.fire
  when(reqFire) {
    issued := issued + 1.U
    when(!started) {
      started    := true.B
      startCycle := cycle
    }
    hash := (hash * 33.U)(31, 0) ^ (Cat(reqIsWrite, 0.U(24.W)) | reqAddr(28, 6))
    lfsr := lfsrNext
    when(pat === 6.U) {
      when(segCnt + 1.U === sgLines) {
        segIdx    := segIdx + 1.U
        segCnt    := 0.U
        blkOff    := 0.U
        blkIdx    := 0.U
        rOff      := 0.U
        sIdx      := 0.U
        streamOff := 0.U
        cIdx      := 0.U
      }.otherwise {
        segCnt := segCnt + 1.U
        when(cIdx + 1.U < sgChunk) {
          cIdx := cIdx + 1.U
        }.otherwise {
          cIdx := 0.U
          when(sIdx + 1.U < sgStreams) {
            sIdx      := sIdx + 1.U
            streamOff := streamOff + sgPer
          }.otherwise {
            sIdx      := 0.U
            streamOff := 0.U
            when(rOff + sgChunk < sgPer) {
              rOff := rOff + sgChunk
            }.otherwise {
              rOff   := 0.U
              blkOff := blkOff + sgStreams * sgPer
              blkIdx := blkIdx + 1.U
            }
          }
        }
      }
    }
    when(sub === 2.U) {
      sub := 0.U
      k   := k + 1.U
    }.otherwise { sub := sub + 1.U }
  }

  // Responses.
  val rId      = io.nasti.r.bits.id(7, 0)
  val bId      = io.nasti.b.bits.id(7, 0)
  val rLast    = io.nasti.r.fire && io.nasti.r.bits.last
  val bFire    = io.nasti.b.fire
  when(io.nasti.r.fire) {
    when(io.nasti.r.bits.resp =/= 0.U || !busy(rId) || isWr(rId)) { error := true.B }
    when(io.nasti.r.bits.last =/= rBeat(rId)) { error := true.B } // last exactly on the 2nd beat
    rBeat(rId) := !io.nasti.r.bits.last
  }
  when(bFire) {
    when(io.nasti.b.bits.resp =/= 0.U || !busy(bId) || !isWr(bId)) { error := true.B }
  }
  // busy / isWr update: the issued ID is always free, so it never equals a retiring one.
  for (i <- 0 until nIds) {
    val set = reqFire && freeOH(i)
    val clr = (rLast && rId === i.U) || (bFire && bId === i.U)
    when(set) {
      busy(i) := true.B
      isWr(i) := reqIsWrite
    }.elsewhen(clr) { busy(i) := false.B }
  }
  val nDone = rLast.asUInt +& bFire.asUInt
  completed := completed + nDone
  nReads    := nReads + rLast.asUInt
  nWrites   := nWrites + bFire.asUInt
  when(rLast || bFire) { endCycle := cycle }

  // First 16 P6 addresses of the first P6 phase.
  val firstP6 = phases.indexWhere(_.pattern == 6)
  if (firstP6 >= 0) {
    when(reqFire && phaseIdx === firstP6.U && issued < 16.U) {
      printf("P6ADDR,%d,0x%x\n", issued, reqAddr)
    }
  }
  // Dump the first 16 P2 addresses of the first P2 phase (pattern identity check against track B).
  val firstP2 = phases.indexWhere(_.pattern == 2)
  if (firstP2 >= 0) {
    when(reqFire && phaseIdx === firstP2.U && issued < 16.U) {
      printf("P2ADDR,%d,0x%x\n", issued, reqAddr)
    }
  }

  val phaseDone = state === sRun && issued === n && completed === n && wOwed === 0.U
  when(phaseDone) {
    printf(
      "PROBE,P%d,%d,%d,%d,%d,%d,%d,%d\n",
      pat,
      mf,
      startCycle,
      endCycle,
      nReads,
      nWrites,
      (nReads +& nWrites) << 6,
      error.asUInt,
    )
    printf("PHASH,P%d,%d,%d,0x%x\n", pat, mf, issued, hash)
    state     := Mux(lastPhase, sDone, sGap)
    gapCnt    := gap.U
    phaseIdx  := phaseIdx + 1.U
    issued    := 0.U
    completed := 0.U
    nReads    := 0.U
    nWrites   := 0.U
    started   := false.B
    lfsr      := StreamProbe.lfsrSeed.U
    k         := 0.U
    sub       := 0.U
    hash      := 5381.U
    segIdx    := 0.U
    segCnt    := 0.U
    blkOff    := 0.U
    blkIdx    := 0.U
    rOff      := 0.U
    sIdx      := 0.U
    streamOff := 0.U
    cIdx      := 0.U
  }
  when(state === sGap) {
    gapCnt := gapCnt - 1.U
    when(gapCnt === 0.U) { state := sRun }
  }
  // A response with nothing outstanding is an error.
  when(completed + nDone > issued) { error := true.B }

  io.error := error
  io.done  := state === sDone
}

class StreamProbeTop(phases: Seq[ProbePhase], gap: Int)(implicit val p: Parameters) extends RawModule {
  val clock       = RationalClockBridge().io.clocks.head
  val resetBridge = Module(new ResetPulseBridge(ResetPulseBridgeParameters()))
  resetBridge.io.clock := clock

  withClockAndReset(clock, resetBridge.io.reset) {
    val probe = Module(new StreamProbeDUT(p(NastiKey), phases, gap))
    val fased = Module(new FASEDBridge(CompleteConfig(p(NastiKey), None, Some("DefaultMemoryRegion"))))
    fased.io.axi4 <> probe.io.nasti
    fased.io.reset := resetBridge.io.reset
    fased.io.clock := clock
    PeekPokeBridge(clock, WireInit(false.B), ("done", probe.io.done), ("error", probe.io.error))
  }
}

// All 5 patterns x maxFlight {16, 64, 256}, 15 phases, 6000 idle cycles between phases (the gap is longer than two
// +profile-interval=2000 periods, so every phase boundary has a counter sample with no traffic in flight).
class StreamProbe(implicit p: Parameters) extends StreamProbeTop(StreamProbe.allPhases, 6000)

// Short smoke test: P1 and P3 at maxFlight 256 only.
class StreamProbeSmoke(implicit p: Parameters) extends StreamProbeTop(Seq(ProbePhase(1, 256), ProbePhase(3, 64)), 6000)

// Latency diagnostics (shortened phases): one request in flight (unloaded round trip), then 16 in flight.
class StreamProbeLat(implicit p: Parameters)
    extends StreamProbeTop(
      Seq(
        ProbePhase(1, 1, Some(2048)),
        ProbePhase(2, 1, Some(2048)),
        ProbePhase(1, 16, Some(8192)),
        ProbePhase(4, 1, Some(2048)),
      ),
      6000,
    )

// P6 (LLM decode, one TinyLlama layer), one maxFlight per design so the three run in parallel.
class StreamProbeLLM16(implicit p: Parameters)  extends StreamProbeTop(Seq(ProbePhase(6, 16)), 6000)
class StreamProbeLLM64(implicit p: Parameters)  extends StreamProbeTop(Seq(ProbePhase(6, 64)), 6000)
class StreamProbeLLM256(implicit p: Parameters) extends StreamProbeTop(Seq(ProbePhase(6, 256)), 6000)

// P6 smoke: the first 20000 requests at maxFlight 64.
class StreamProbeLLMSmoke(implicit p: Parameters) extends StreamProbeTop(Seq(ProbePhase(6, 64, Some(20000))), 6000)
