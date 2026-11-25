#!/bin/bash
# xsim: FPGA bring-up design rpc_bist_xil7 (Xilinx PHY, UNISIM) vs the DRAM model, full-length init.
cd "$(dirname "$0")/.."; V=${VIVADO_BIN:-/ecad/tools/xilinx/Vivado/2023.1/bin}; R=$PWD
mkdir -p sim/xsim_bist && cd sim/xsim_bist
$V/xvlog -sv $R/rtl/rpc_sync_fifo.v $R/rtl/rpc_async_fifo.v $R/rtl/rpc_frontend.v $R/rtl/rpc_core.v \
  $R/rtl/xil7/rpc_phy_xil7.v $R/rtl/xil7/rpc_ctrl_top_xil7.v $R/rtl/xil7/rpc_bist_xil7.v \
  $R/tb/rpc_dram_model.sv $R/tb/tb_bist.sv $V/../data/verilog/src/glbl.v > xvlog.log 2>&1 || { tail xvlog.log; exit 1; }
$V/xelab -L unisims_ver -timescale 1ns/1ps tb_bist glbl -s tbb > xelab.log 2>&1 || { tail xelab.log; exit 1; }
$V/xsim tbb -R > xsim.log 2>&1; grep -E "BIST|RESULT" xsim.log
