#!/bin/bash
# Verilator lint of the synthesizable RTL (generic top). WIDTH warnings reviewed manually (see logs/DEVLOG.md).
cd "$(dirname "$0")/.."; source scripts/env.sh
verilator_bin --lint-only -Wall -DSYNTHESIS -Wno-DECLFILENAME -Wno-WIDTH -Wno-PINCONNECTEMPTY \
  rtl/rpc_sync_fifo.v rtl/rpc_async_fifo.v rtl/rpc_frontend.v rtl/rpc_core.v rtl/rpc_phy_generic.v rtl/rpc_ctrl_top.v \
  --top-module rpc_ctrl_top 2>&1 | tee sim/lint.log
echo "lint rc=${PIPESTATUS[0]}"
