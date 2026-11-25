# Source this to get the locally-extracted open-source EDA tools (Ubuntu 24.04 .debs, no root needed).
# Re-create with: scripts/get_tools.sh
RTL_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export TOOLROOT="$RTL_ROOT/tools/root"
export PATH="$TOOLROOT/usr/bin:$PATH"
export VERILATOR_ROOT="$TOOLROOT/usr/share/verilator"
IVL_LIB="$TOOLROOT/usr/lib/x86_64-linux-gnu/ivl"
alias iverilog="iverilog -B $IVL_LIB"
alias vvp="vvp -M $IVL_LIB"
export IVL_LIB
