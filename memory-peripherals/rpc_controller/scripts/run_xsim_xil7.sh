#!/bin/bash
# Simulate the Xilinx 7-series PHY variant (UNISIM primitives) with Vivado xsim.
# Usage: scripts/run_xsim_xil7.sh [TCK_PS] [CL] [TDQSCK_PS] [plusargs...]
cd "$(dirname "$0")/.."
VIV=${VIVADO_BIN:-/ecad/tools/xilinx/Vivado/2023.1/bin}
TCK=${1:-2500}; CLV=${2:-8}; DQ=${3:-3000}; shift 3 2>/dev/null
R=$PWD; W=${XSIM_DIR:-sim/xsim}; mkdir -p $W && cd $W
$VIV/xvlog -sv -d XIL7 -d TCK_PS=$TCK -d CL=$CLV -d TDQSCK_PS=$DQ -d STREAM_EN=1 \
   $R/rtl/rpc_sync_fifo.v $R/rtl/rpc_async_fifo.v $R/rtl/rpc_frontend.v $R/rtl/rpc_core.v \
   $R/rtl/xil7/rpc_phy_xil7.v $R/rtl/xil7/rpc_ctrl_top_xil7.v $R/tb/rpc_dram_model.sv $R/tb/tb_top.sv \
   $VIV/../data/verilog/src/glbl.v > xvlog.log 2>&1 || { tail -20 xvlog.log; exit 1; }
$VIV/xelab -L unisims_ver -timescale 1ns/1ps -debug off tb_top glbl -s tb_xil7 > xelab.log 2>&1 || { tail -30 xelab.log; exit 1; }
$VIV/xsim tb_xil7 -R --testplusarg seed=1 "$@" > xsim_run.log 2>&1
grep -E "TB RESULT|TB SUMMARY|MODEL COVERAGE|ERROR" xsim_run.log | head -20
