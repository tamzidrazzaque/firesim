#!/bin/bash
# Usage: scripts/run_sim.sh <tag> [TCK_PS] [CL] [TDQSCK_PS] [STREAM_EN] [-- plusargs...]
# Compiles RTL + model + TB with Icarus Verilog and runs; log -> sim/<tag>.log
set -e
cd "$(dirname "$0")/.."
source scripts/env.sh
TAG=${1:-default}; TCK=${2:-2500}; CLV=${3:-8}; DQSCK=${4:-3000}; STR=${5:-1}
shift $(( $# < 5 ? $# : 5 )) || true
[ "$1" == "--" ] && shift
mkdir -p sim
RTL="rtl/rpc_sync_fifo.v rtl/rpc_async_fifo.v rtl/rpc_frontend.v rtl/rpc_core.v rtl/rpc_phy_generic.v rtl/rpc_ctrl_top.v"
iverilog -B "$IVL_LIB" -g2012 -Wall -Wno-timescale -o sim/$TAG.vvp \
  -DTCK_PS=$TCK -DCL=$CLV -DTDQSCK_PS=$DQSCK -DSTREAM_EN=$STR \
  $RTL tb/rpc_dram_model.sv tb/tb_top.sv 2>&1 | grep -v "sorry: constant selects" | tee sim/$TAG.compile.log
vvp -M "$IVL_LIB" -n sim/$TAG.vvp "$@" > sim/$TAG.log 2>&1 || true
tail -3 sim/$TAG.log
