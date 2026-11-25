#!/bin/bash
# xsim corner sweep of the Xilinx 7-series PHY variant (UNISIM models). Summary: sim/xsim_regress/SUMMARY.txt
cd "$(dirname "$0")/.."
OUT=sim/xsim_regress; mkdir -p $OUT
for cfg in 4000:3 2500:8 1500:10 1250:11; do
  TCK=${cfg%%:*}; CLV=${cfg##*:}
  for DQ in 2500 7000; do
    tag=x_t${TCK}_cl${CLV}_dq${DQ}
    ( XSIM_DIR=$OUT/$tag scripts/run_xsim_xil7.sh $TCK $CLV $DQ --testplusarg nops=150 --testplusarg rdbp > $OUT/$tag.out 2>&1 ) &
  done
done
wait
( for f in $OUT/*.out; do echo "$(basename $f .out): $(grep -h 'TB RESULT' $f) | $(grep -h 'TB SUMMARY' $f | sed 's/TB SUMMARY: //')"; done ) > $OUT/SUMMARY.txt
cat $OUT/SUMMARY.txt
