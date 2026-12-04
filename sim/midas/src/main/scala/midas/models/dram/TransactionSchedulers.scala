package midas
package models

import chisel3._
import chisel3.util._

import org.chipsalliance.cde.config.Parameters
import freechips.rocketchip.util.DecoupledHelper

import midas.widgets._

import firesim.lib.nasti._

// Add some scheduler specific metadata to a reference
class XactionSchedulerEntry(nastiParams: NastiParameters) extends NastiBundle(nastiParams) {
  val xaction = new TransactionMetaData(nastiParams)
  val addr    = UInt(nastiXAddrBits.W)
}

class XactionSchedulerIO(nastiParams: NastiParameters, val cfg: BaseConfig)(implicit p: Parameters) extends Bundle {
  val req          = Flipped(new NastiReqChannels(nastiParams))
  val nextXaction  = Decoupled(new XactionSchedulerEntry(nastiParams))
  val pendingWReq  = Input(UInt((cfg.maxWrites + 1).W))
  val pendingAWReq = Input(UInt((cfg.maxWrites + 1).W))
}

abstract class XactionScheduler(nastiParams: NastiParameters, cfg: BaseConfig)(implicit p: Parameters) extends Module {
  val io = IO(new XactionSchedulerIO(nastiParams, cfg))
}

class UnifiedFIFOXactionScheduler(nastiParams: NastiParameters, depth: Int, cfg: BaseConfig)(implicit p: Parameters)
    extends XactionScheduler(nastiParams, cfg) {

  import DRAMMasEnums._

  val transactionQueue    = Module(new Queue(new XactionSchedulerEntry(nastiParams), depth))
  val transactionQueueArb = Module(new RRArbiter(new XactionSchedulerEntry(nastiParams), 2))

  transactionQueueArb.io.in(0).valid        := io.req.ar.valid
  io.req.ar.ready                           := transactionQueueArb.io.in(0).ready
  transactionQueueArb.io.in(0).bits.xaction := TransactionMetaData(nastiParams, io.req.ar.bits)
  transactionQueueArb.io.in(0).bits.addr    := io.req.ar.bits.addr

  transactionQueueArb.io.in(1).valid        := io.req.aw.valid
  io.req.aw.ready                           := transactionQueueArb.io.in(1).ready
  transactionQueueArb.io.in(1).bits.xaction := TransactionMetaData(nastiParams, io.req.aw.bits)
  transactionQueueArb.io.in(1).bits.addr    := io.req.aw.bits.addr

  transactionQueue.io.enq <> transactionQueueArb.io.out

  // Accept up to one additional write data request
  // TODO: More sensible model; maybe track a write buffer volume
  io.req.w.ready := io.pendingWReq <= io.pendingAWReq

  val selectedCmd     = WireInit(cmd_nop)
  val completedWrites = SatUpDownCounter(cfg.maxWrites)
  completedWrites.inc := io.req.w.fire && io.req.w.bits.last
  completedWrites.dec := io.nextXaction.fire && io.nextXaction.bits.xaction.isWrite

  // Prevent release of oldest transaction if it is a write and it's data is not yet available
  val deqGate = DecoupledHelper(
    transactionQueue.io.deq.valid,
    io.nextXaction.ready,
    (!io.nextXaction.bits.xaction.isWrite || ~completedWrites.empty),
  )

  io.nextXaction                <> transactionQueue.io.deq
  io.nextXaction.valid          := deqGate.fire(io.nextXaction.ready)
  transactionQueue.io.deq.ready := deqGate.fire(transactionQueue.io.deq.valid)
}

/** Separate read and write transaction FIFOs (`depth` each): reads leave on io.nextXaction, writes on nextWrite. The
  * write-data acceptance rule and the "no write leaves before its data arrived" gate are those of the unified FIFO.
  */
class SplitFIFOXactionScheduler(nastiParams: NastiParameters, depth: Int, cfg: BaseConfig)(implicit p: Parameters)
    extends XactionScheduler(nastiParams, cfg) {
  val nextWrite = IO(Decoupled(new XactionSchedulerEntry(nastiParams)))

  val readQueue  = Module(new Queue(new XactionSchedulerEntry(nastiParams), depth))
  val writeQueue = Module(new Queue(new XactionSchedulerEntry(nastiParams), depth))

  readQueue.io.enq.valid        := io.req.ar.valid
  io.req.ar.ready               := readQueue.io.enq.ready
  readQueue.io.enq.bits.xaction := TransactionMetaData(nastiParams, io.req.ar.bits)
  readQueue.io.enq.bits.addr    := io.req.ar.bits.addr

  writeQueue.io.enq.valid        := io.req.aw.valid
  io.req.aw.ready                := writeQueue.io.enq.ready
  writeQueue.io.enq.bits.xaction := TransactionMetaData(nastiParams, io.req.aw.bits)
  writeQueue.io.enq.bits.addr    := io.req.aw.bits.addr

  io.req.w.ready := io.pendingWReq <= io.pendingAWReq
  val completedWrites = SatUpDownCounter(cfg.maxWrites)
  completedWrites.inc := io.req.w.fire && io.req.w.bits.last
  completedWrites.dec := nextWrite.fire

  io.nextXaction <> readQueue.io.deq
  nextWrite.valid         := writeQueue.io.deq.valid && ~completedWrites.empty
  nextWrite.bits          := writeQueue.io.deq.bits
  writeQueue.io.deq.ready := nextWrite.ready && ~completedWrites.empty
}
