#!/bin/bash
# Fetch iverilog 12.0, verilator 5.020, yosys 0.33 Ubuntu (noble) packages and extract locally (no root).
set -e
cd "$(dirname "$0")/../tools"
mkdir -p debs && cd debs && apt download iverilog verilator yosys yosys-abc && cd ..
for d in debs/*.deb; do dpkg -x "$d" root; done
