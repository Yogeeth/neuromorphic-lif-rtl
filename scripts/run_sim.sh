#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$REPO_ROOT/build/sim_iverilog"

echo "=== 1. Verifying Weight & Vector Sync ==="
python3 "$REPO_ROOT/scripts/export_weights.py" --verify-only

mkdir -p "$BUILD_DIR"
cp "$REPO_ROOT"/rtl-on-pynq-z2/weight_*.mem "$BUILD_DIR/"
cp "$REPO_ROOT"/rtl-on-pynq-z2/testbench/vectors/*.mem "$BUILD_DIR/"

cd "$BUILD_DIR"

echo "=== 2. Compiling & Running tb_layer (Icarus Verilog) ==="
iverilog -g2012 -o sim_layer.vvp \
    "$REPO_ROOT/rtl-on-pynq-z2/001accumulator.sv" \
    "$REPO_ROOT/rtl-on-pynq-z2/002lif.sv" \
    "$REPO_ROOT/rtl-on-pynq-z2/000Layer.sv" \
    "$REPO_ROOT/rtl-on-pynq-z2/testbench/tb_layer.sv"
vvp sim_layer.vvp

echo "=== 3. Compiling & Running tb_snn_core (Icarus Verilog) ==="
iverilog -g2012 -o sim_core.vvp \
    "$REPO_ROOT/rtl-systollic-array/design/synaptic_ram.sv" \
    "$REPO_ROOT/rtl-systollic-array/design/lif_neuron.sv" \
    "$REPO_ROOT/rtl-systollic-array/design/snn_core.sv" \
    "$REPO_ROOT/rtl-systollic-array/testbench/tb_snn_core.sv"
vvp sim_core.vvp

echo "=== 4. Compiling & Running tb_snn_top (Icarus Verilog) ==="
iverilog -g2012 -o sim_top.vvp \
    "$REPO_ROOT/rtl-systollic-array/design/xor_shift_rng.sv" \
    "$REPO_ROOT/rtl-systollic-array/design/synaptic_ram.sv" \
    "$REPO_ROOT/rtl-systollic-array/design/lif_neuron.sv" \
    "$REPO_ROOT/rtl-systollic-array/design/snn_core.sv" \
    "$REPO_ROOT/rtl-systollic-array/design/snn_top.sv" \
    "$REPO_ROOT/rtl-systollic-array/testbench/tb_snn_top.sv"
vvp sim_top.vvp

echo "=== 5. Compiling & Running tb_network (Icarus Verilog) ==="
iverilog -g2012 -o sim_net.vvp \
    "$REPO_ROOT/rtl-systollic-array/design/xor_shift_rng.sv" \
    "$REPO_ROOT/rtl-systollic-array/design/synaptic_ram.sv" \
    "$REPO_ROOT/rtl-systollic-array/design/lif_neuron.sv" \
    "$REPO_ROOT/rtl-systollic-array/design/snn_core.sv" \
    "$REPO_ROOT/rtl-systollic-array/design/network_top.sv" \
    "$REPO_ROOT/rtl-systollic-array/testbench/tb_network.sv"
vvp sim_net.vvp

echo "[ALL TESTS PASSED]"
