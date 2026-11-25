#!/bin/bash
# Cross-check: our controller vs. a THIRD-PARTY DRAM model (Anoushka Iyer's rpc_dram_model.sv).
# Usage: ANOU_SIM=/path/to/anoushka-rpc-dram/sim scripts/regress_anou.sh [nops] [seeds...]
cd "$(dirname "$0")/.."; source scripts/env.sh
A=${ANOU_SIM:-/scratch/trazzaque/anoushka-rpc-dram/sim}; NOPS=${1:-200}; shift || true; SEEDS=${@:-"1 2"}
OUT=sim/anou_regress; mkdir -p $OUT; rm -f $OUT/*.log
RTL="rtl/rpc_sync_fifo.v rtl/rpc_async_fifo.v rtl/rpc_frontend.v rtl/rpc_core.v rtl/rpc_phy_generic.v rtl/rpc_ctrl_top.v"
for cfg in 4000:3 2500:8 1667:8 1500:10 1250:11; do
  TCK=${cfg%%:*}; CLV=${cfg##*:}
  for DQ in 2500 7000; do for STR in 1 0; do
    n=a_t${TCK}_cl${CLV}_dq${DQ}_s${STR}
    iverilog -B "$IVL_LIB" -g2012 -Wno-timescale -I $A -o $OUT/$n.vvp -DANOU -DTCK_PS=$TCK -DCL=$CLV -DTDQSCK_PS=$DQ -DSTREAM_EN=$STR $RTL $A/rpc_dram_model.sv tb/tb_top.sv > $OUT/$n.compile.log 2>&1
    for s in $SEEDS; do
      pa=""; [ $((s % 2)) = 0 ] && pa="+rdbp +wrgap"
      ( vvp -M "$IVL_LIB" -n $OUT/$n.vvp +seed=$s +nops=$NOPS $pa > $OUT/${n}_seed$s.log 2>&1 ) &
    done
  done; done
done
wait
( for f in $OUT/*_seed*.log; do echo "$(basename $f .log): $(grep -h 'TB RESULT' $f | tail -1) | $(grep -h 'TB SUMMARY' $f | tail -1 | sed 's/TB SUMMARY: //')"; done ) > $OUT/SUMMARY.txt
echo "PASS: $(grep -c 'RESULT: PASS' $OUT/SUMMARY.txt) / $(wc -l < $OUT/SUMMARY.txt)"; grep -v "RESULT: PASS" $OUT/SUMMARY.txt | head
