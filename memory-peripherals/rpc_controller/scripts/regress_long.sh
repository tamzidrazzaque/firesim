#!/bin/bash
# Regression: speed bins x tDQSCK corners x streaming on/off x seeds, run in parallel.
# Usage: scripts/regress.sh [nops] [seeds...]   -> sim/regress/<cfg>.log, summary in sim/regress/SUMMARY.txt
cd "$(dirname "$0")/.."
source scripts/env.sh
NOPS=${1:-300}; shift || true
SEEDS=${@:-"1 2 3"}
OUT=sim/regress_long; mkdir -p $OUT
RTL="rtl/rpc_sync_fifo.v rtl/rpc_async_fifo.v rtl/rpc_frontend.v rtl/rpc_core.v rtl/rpc_phy_generic.v rtl/rpc_ctrl_top.v"
# speed bins from Table 11-3: CL=3@4ns, CL=8@2.5ns, CL=8@1.667ns, CL=10@1.5ns, CL=11@1.25ns
CFGS="4000:3 2500:8 1667:8 1500:10 1250:11"
pids=()
for cfg in $CFGS; do
  TCK=${cfg%%:*}; CLV=${cfg##*:}
  for DQSCK in 2500 7000; do
    for STR in 1 0; do
      name=t${TCK}_cl${CLV}_dq${DQSCK}_s${STR}
      iverilog -B "$IVL_LIB" -g2012 -Wno-timescale -o $OUT/$name.vvp -DTCK_PS=$TCK -DCL=$CLV -DTDQSCK_PS=$DQSCK -DSTREAM_EN=$STR \
         $RTL tb/rpc_dram_model.sv tb/tb_top.sv > $OUT/$name.compile.log 2>&1
      for seed in $SEEDS; do
        ( vvp -M "$IVL_LIB" -n $OUT/$name.vvp +seed=$seed +nops=$NOPS > $OUT/${name}_seed$seed.log 2>&1 ) &
        pids+=($!)
      done
    done
  done
done
# backpressure runs
for cfg in "2500:8" "1250:11" "4000:3"; do
  TCK=${cfg%%:*}; CLV=${cfg##*:}; name=t${TCK}_cl${CLV}_dq3000_s1
  [ -f $OUT/$name.vvp ] || iverilog -B "$IVL_LIB" -g2012 -Wno-timescale -o $OUT/$name.vvp -DTCK_PS=$TCK -DCL=$CLV -DTDQSCK_PS=3000 -DSTREAM_EN=1 $RTL tb/rpc_dram_model.sv tb/tb_top.sv > $OUT/$name.compile.log 2>&1
  for seed in $SEEDS; do
    ( vvp -M "$IVL_LIB" -n $OUT/$name.vvp +seed=$((seed+100)) +nops=$NOPS +rdbp +wrgap > $OUT/${name}_bp_seed$seed.log 2>&1 ) &
  done
done
wait
( echo "regression $(date -Is) nops=$NOPS seeds=$SEEDS"
  for f in $OUT/*_seed*.log; do
    r=$(grep -h "TB RESULT" $f | tail -1); s=$(grep -h "TB SUMMARY" $f | tail -1)
    echo "$(basename $f .log): ${r:-NO RESULT} | ${s#TB SUMMARY: }"
  done ) > $OUT/SUMMARY.txt
grep -c PASS $OUT/SUMMARY.txt; grep -v PASS $OUT/SUMMARY.txt
