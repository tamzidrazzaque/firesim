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

/** StreamProbe with pattern / in-flight / length / argument poked at run time (one phase per run). Patterns P1..P6
  * are those of StreamProbe; see StreamProbeRTDUT for P7..P11.
  */
class StreamProbeRTDUT(nastiParams: NastiParameters, gap: Int)(implicit val p: Parameters)
    extends NastiModule(nastiParams) {
  require(nastiParams.dataBits == 256, s"StreamProbe needs a 256-bit AXI port, got ${nastiParams.dataBits}")
  require(nastiParams.idBits >= 8, "StreamProbe needs 8 AXI ID bits (256 distinct IDs)")
  require(nastiParams.addrBits >= 29, "StreamProbe addresses span a 29-bit region (P6 reaches 0xc017fc0)")

  val io = IO(new Bundle {
    val nasti = new NastiIO(nastiParams)
    val go    = Input(Bool())
    val pat   = Input(UInt(4.W))
    val mf    = Input(UInt(9.W))
    val n     = Input(UInt(21.W))
    val arg   = Input(UInt(9.W))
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
  val pat = io.pat
  val mf  = io.mf
  val n   = io.n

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

  // P7 / P8: write decision from a second LFSR; arg / 256 = write fraction. P8 = one sequential read and one write stream.
  val lfsr2  = RegInit(BigInt("1234567", 16).U(32.W))
  val rdIdx  = RegInit(0.U(18.W))
  val wrIdx  = RegInit(0.U(18.W))
  val mixWr  = lfsr2(7, 0) < io.arg
  val p8Addr = Mux(mixWr, BigInt(0x02000000L).U + Cat(wrIdx, 0.U(6.W)), Cat(rdIdx, 0.U(6.W)))
  // P9 directed window test (bank 0 of PC 0, li2 map): 64 hits to row 0, arg conflicts to other rows, one row-0 hit
  // (marked), then 32 unrelated. P10 directed starvation: row-0 hit, one row-1 conflict, then row-0 hits.
  def bankRow(row: UInt, line: UInt) = Cat(row(13, 0), line(3, 1), 0.U(5.W), line(0), 0.U(6.W))
  val p9Addr = Mux(issued < 64.U || issued === 64.U + io.arg, bankRow(0.U, issued), bankRow(issued, 0.U))
  val p10Addr = Mux(issued === 1.U, bankRow(1.U, 0.U), bankRow(0.U, issued))
  // P11: write a line; once its B returns, read it back and compare (n counts writes + reads).
  val rawQ    = Module(new Queue(UInt(23.W), 256))
  val rawRead = rawQ.io.deq.valid
  val p11Line = (lfsr(17, 0) ^ 0.U)
  val rawWrites = RegInit(0.U(21.W))
  val p11Wr   = !rawRead
  val p11Addr = Cat(Mux(rawRead, rawQ.io.deq.bits, rawWrites(17, 0)), 0.U(6.W))

  val reqAddrHi = Mux(pat === 7.U, Cat(lfsr(17, 0), 0.U(6.W)),
    Mux(pat === 8.U, p8Addr, Mux(pat === 9.U, p9Addr, Mux(pat === 10.U, p10Addr, p11Addr))))
  val reqAddr = Mux(
    pat >= 7.U,
    reqAddrHi,
    Mux(
    pat === 2.U,
    Cat(lfsr(17, 0), 0.U(6.W)),
    Mux(pat === 3.U, triadAddr, Mux(pat === 5.U, p5Addr, Mux(pat === 6.U, p6Addr, Cat(lineSeq, 0.U(6.W))))),
  ))
  val reqIsWrite = pat === 4.U || (pat === 3.U && sub === 2.U) || (pat === 6.U && sgWrite) ||
    ((pat === 7.U || pat === 8.U) && mixWr) || (pat === 11.U && p11Wr)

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

  val canIssue = state === sRun && issued < n && inflight < mf && anyFree && wOwed < 255.U &&
    (pat =/= 11.U || rawRead || rawWrites < (n >> 1))

  io.nasti.ar.bits  := NastiReadAddressChannel(nastiParams, id = freeId, addr = reqAddr, size = 5.U, len = 1.U)
  io.nasti.ar.valid := canIssue && !reqIsWrite
  io.nasti.aw.bits  := NastiWriteAddressChannel(nastiParams, id = freeId, addr = reqAddr, size = 5.U, len = 1.U)
  io.nasti.aw.valid := canIssue && reqIsWrite

  // Write data = f(line address), in AW order
  val wLine = Module(new Queue(UInt(23.W), 256))
  wLine.io.enq.valid := io.nasti.aw.fire
  wLine.io.enq.bits  := reqAddr(28, 6)
  val wData = Cat(wLine.io.deq.bits, 0x5a.U(8.W), wBeat) ^ BigInt("C3A50F0F", 16).U(32.W)
  io.nasti.w.bits  := NastiWriteDataChannel(nastiParams, data = Fill(8, wData), last = wBeat)
  io.nasti.w.valid := wOwed =/= 0.U && wLine.io.deq.valid
  val wLastFire = io.nasti.w.fire && wBeat
  when(io.nasti.w.fire) { wBeat := !wBeat }
  wLine.io.deq.ready := wLastFire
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
    lfsr2 := Mux(lfsr2(0), (lfsr2 >> 1) ^ StreamProbe.lfsrTaps.U(32.W), lfsr2 >> 1)
    when(reqIsWrite) { wrIdx := wrIdx + 1.U }.otherwise { rdIdx := rdIdx + 1.U }
    when(pat === 11.U && reqIsWrite) { rawWrites := rawWrites + 1.U }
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
  // Per-ID bookkeeping: issue cycle and line
  val tStart = Reg(Vec(nIds, UInt(32.W)))
  val lineOf = Reg(Vec(nIds, UInt(23.W)))
  when(reqFire) {
    tStart(freeId) := cycle(31, 0)
    lineOf(freeId) := reqAddr(28, 6)
  }
  rawQ.io.enq.valid := bFire && pat === 11.U
  rawQ.io.enq.bits  := lineOf(bId)
  rawQ.io.deq.ready := reqFire && pat === 11.U && !reqIsWrite
  when(rLast) { printf("PLAT,0,%d\n", cycle(31, 0) - tStart(rId)) }
  when(bFire) { printf("PLAT,1,%d\n", cycle(31, 0) - tStart(bId)) }
  val rExp = Cat(lineOf(rId), 0x5a.U(8.W), rBeat(rId)) ^ BigInt("C3A50F0F", 16).U(32.W)
  when(io.nasti.r.fire && pat === 11.U && io.nasti.r.bits.data =/= Fill(8, rExp)) {
    error := true.B
    printf("PDATA mismatch id %d line %x\n", rId, lineOf(rId))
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

  when(reqFire && issued < 16.U) { printf("PADDR,%d,0x%x\n", issued, reqAddr) }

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
    state := sDone
  }
  when(state === sGap) {
    when(io.go && gapCnt =/= 0.U) { gapCnt := gapCnt - 1.U }
    when(gapCnt === 0.U) { state := sRun }
  }
  // A response with nothing outstanding is an error.
  when(completed + nDone > issued) { error := true.B }

  io.error := error
  io.done  := state === sDone
}


class StreamProbeRT(implicit val p: Parameters) extends RawModule {
  val clock       = RationalClockBridge().io.clocks.head
  val resetBridge = Module(new ResetPulseBridge(ResetPulseBridgeParameters()))
  resetBridge.io.clock := clock

  withClockAndReset(clock, resetBridge.io.reset) {
    val probe = Module(new StreamProbeRTDUT(p(NastiKey), 3000))
    val fased = Module(new FASEDBridge(CompleteConfig(p(NastiKey), None, Some("DefaultMemoryRegion"))))
    fased.io.axi4 <> probe.io.nasti
    fased.io.reset := resetBridge.io.reset
    fased.io.clock := clock
    PeekPokeBridge(clock, WireInit(false.B), ("done", probe.io.done), ("error", probe.io.error), ("go", probe.io.go),
      ("pat", probe.io.pat), ("mf", probe.io.mf), ("n", probe.io.n), ("arg", probe.io.arg))
  }
}
