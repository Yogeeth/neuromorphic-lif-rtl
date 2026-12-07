<div align="center">

# Neuromorphic LIF SNN Accelerator in SystemVerilog

**Multiplier-Free `int8` Spiking Neural Network Accelerators on Xilinx Zynq-7000 (`0 DSP48`)**

[![RTL Sim](https://img.shields.io/badge/RTL_Simulation-XSim_2025.2_Verified-brightgreen)](#4-verification--quick-start)
[![Vivado P&R](https://img.shields.io/badge/Vivado-2025.2_Routed_%2B_SAIF_Power-blue)](#2-measured-vivado-post-implementation-results)
[![DSP Usage](https://img.shields.io/badge/DSP48_Slices-0_Used_(Multiplier--Free)-orange)](#1-architecture-comparison)
[![Python QAT](https://img.shields.io/badge/MNIST_Golden_QAT-92.41%25_(T%3D8)_%7C_92.74%25_(T%3D20)-teal)](#3-hardware-software-co-design--mnist-accuracy)

[Architecture Comparison](#1-architecture-comparison) •
[Vivado Results](#2-measured-vivado-post-implementation-results) •
[MNIST Accuracy](#3-hardware-software-co-design--mnist-accuracy) •
[Intuition & Math Guide](docs/Notes/snn_intuition_and_math.md) •
[Quick Start](#4-verification--quick-start)

</div>

---

Two SystemVerilog implementations of a `784 -> 10` **Leaky Integrate-and-Fire (LIF)** Spiking Neural Network classifier for MNIST, co-designed with **hardware-matched Surrogate-Gradient Quantization-Aware Training (`int8`, $\beta = 7/8 = 0.875$)**, deterministic Python bit-exact verification, and SAIF-annotated post-implementation FPGA reports.

> [!NOTE]
> **Technical Reports & Companion Study Notes:**
> - **Visual & Mathematical Notes:** [docs/Notes/snn_intuition_and_math.md](docs/Notes/snn_intuition_and_math.md) — intuitive breakdown of RC membrane ODEs, shift-leak floor bias `(V + 4) >>> 3`, Soldier-March RNG decorrelation, TTFS vs. Poisson encoding, and scaling bottlenecks.
> - **Foundational MNIST Hardware–Software Co-Design Report:** [Spiking Neural Networks for Image Classification on MNIST (PDF)](Spiking%20Neural%20Networks%20for%20Image%20Classification%20on%20MNIST.pdf)
> - **Follow-On Spiking Keyword Spotting Capstone Report:** [Temporal-Spectral Ternary Encoding with Global Dead-Zone Control (PDF)](TemporalSpectralTernarySNNKWSCapstoneReport.pdf)

---

## 1. Architecture Comparison

Both designs use stochastic Bernoulli rate coding (`pixel == 255` fires 100%, `0` fires 0%, `p` fires with probability `p/256`) so synapses only require conditional signed addition (`accumulator += weight_int8`), eliminating all FPGA multipliers (`0` DSP48 slices).

```mermaid
flowchart LR
    subgraph A1["Arch 1: Broadcast AXI-Stream Layer (rtl-on-pynq-z2/000Layer.sv)"]
        direction LR
        DMA_IN["AXI-DMA s_axis<br/>(8-bit pixels)"] --> BCAST["Broadcast<br/>Fan-out (x10)"]
        BCAST --> MACS["10x stochastic_mac<br/>(10x 16b LFSR + Block ROM)"]
        MACS --> LIFS["10x lif_neuron<br/>({pot16, count8, train8})"]
        LIFS --> SER["Serializer Mux<br/>m_axis (10 words)"]
    end

    subgraph A2["Arch 2: 1D Wave-Pipelined Systolic Array (rtl-systollic-array/network_top.sv)"]
        direction LR
        PIX["pixel_val[7:0]"] --> PRNG["1x Shared xor_shift_rng<br/>+ Comparator"]
        PRNG --> N0["Neuron 0 Core<br/>(synaptic_ram + 24b LIF)"]
        N0 -- "spike_sr[0]<br/>start_tick_sr[0]" --> N1["Neuron 1 Core<br/>(1-cycle lag)"]
        N1 -- "O(1) fan-out<br/>daisy chain" --> N9["Neuron 9 Core"]
    end
```

### PYNQ-Z2 System Block Design (`layer_0` + AXI-DMA)

![Vivado Zynq-7000 AXI-DMA Block Design](rtl-on-pynq-z2/blockdesignforpynq.png)

In the Zynq-7000 SoC integration above, the ARM Cortex-A9 Processing System (`processing_system7_0`) streams quantized 784-byte frames from DDR3 through `axi_dma_0` (`MM2S`) into `layer_0` in Programmable Logic and reads back 10 serialized 32-bit telemetry words (`S2MM`) encoding:
- `[7:0]` — trailing 8-timestep binary spike history (backward-compatible)
- `[15:8]` — exact 8-bit total spike count across `MAX_TIMESTAMPS` (supports sweeps such as `T = 20`)
- `[31:16]` — signed 16-bit saturated residual membrane potential (prevents silent-frame `argmax([0]*10) -> Digit 0` collapse)

| Feature | Architecture 1 (`rtl-on-pynq-z2/000Layer.sv`) | Architecture 2 (`rtl-systollic-array/design/network_top.sv`) |
| :--- | :--- | :--- |
| **Interface & Control** | AXI4-Stream Master/Slave (`48` bonded IOBs) | Streaming `pixel_val` + `start_tick` + `program_mode` |
| **Spike Generation** | `10` independent 16-bit maximal LFSRs (decorrelated seeds) | `1` shared 32-bit `xor_shift_rng` wave-shifted along `spike_sr` |
| **Weight Memory** | `weight_0..9.mem` preloaded synchronous Block ROMs | Runtime-programmable single-port synchronous `synaptic_ram` |
| **Physical BRAM Inference** | **`10 RAMB18E1`** (`5` BRAM36 tiles, 2 halves packed per tile) | **`10 RAMB18E1`** (`5` BRAM36 tiles, 2 halves packed per tile) |
| **LIF Arithmetic** | Signed `32-bit` potential, `(V + 4) >>> 3`, soft reset | Parameterized `24-bit` potential, `(V + 4) >>> 3`, soft reset |

> [!IMPORTANT]
> **BRAM Reality, I/O Pin Budget & Scaling Bottlenecks (Corrected Claims):**
> 1. **Single-Port `RAMB18E1` Packing:** Vivado infers **10 separate single-port 18 Kb BRAMs** packed two-per-tile into **5 Block RAM Tiles** (`0` `RAMB36`, `0` LUT-RAMs) — matching `0.5` BRAM per single neuron in Phase 1 of the MNIST report (`10 x 0.5 = 5`), rather than dual-port weight sharing across pairs of neurons.
> 2. **Why `NUM_NEURONS = 1000` Needs Time-Division Multiplexing (TDM):** Expanding parallel cores to `1,000` would require `1,000` `RAMB18E1` primitives (exceeding the `280` `RAMB18E1` budget on `xc7z020`) and widen `monitor_potential_bus` to `24,000` bits. Real scaling uses **TDM** over shared wide BRAMs.
> 3. **Standalone Top vs. Out-of-Context (`OOC`) IP:** `layer` connects directly to physical FPGA pads (`48 / 125` IOBs on `xc7z020clg400-1`). Because `network` exposes raw runtime programming ports plus the un-muxed 240-bit `monitor_potential_bus`, it exceeds bare `clg400` (`125` IOBs) / `cpg236` (`106` IOBs) pin counts as a bare top module (`Place 30-68`) and is implemented via Vivado `-mode out_of_context` IP flow.

---

## 2. Measured Vivado Post-Implementation Results

Synthesized, placed, and routed in **Vivado v2025.2** (`100 MHz` / `10.000 ns` clock target) using SAIF switching activity captured from XSim ([`reports/`](reports/)).

| Design / Report Prefix | Architecture & Flow | Target Part | Slice LUTs | Slice FFs | BRAM36 Tiles (`RAMB18E1`) | DSP48 | Bonded IOBs | WNS @ 100 MHz | $F_{\max}$ | Dynamic Power (SAIF) | Total Power |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| [`pynq_layer_xc7z020`](reports/pynq_layer_xc7z020_util.rpt) | Broadcast AXI-Stream (`layer`, `N=784`, Top IOB) | `xc7z020clg400-1` | **2,443** (`4.59%`) | **1,116** (`1.05%`) | **5** (`10`, `3.57%`) | **0** | 48 / 125 (`38.40%`) | `+0.591 ns` | **106.28 MHz** | **25 mW** (`0.025 W`) | 0.131 W |
| [`systolic_mnist_xc7z020`](reports/systolic_mnist_xc7z020_util.rpt) | 1D Systolic (`network`, `N=784`, OOC IP) | `xc7z020clg400-1` | **1,597** (`3.00%`) | **704** (`0.66%`) | **5** (`10`, `3.57%`) | **0** | OOC IP | `+1.889 ns` | **123.29 MHz** | **24 mW** (`0.024 W`) | 0.127 W |
| [`systolic_256_xc7z010`](reports/systolic_256_xc7z010_util.rpt) | 1D Systolic (`network`, `N=256`, OOC IP) | `xc7z010clg400-1` | **1,328** (`7.55%`) | **684** (`1.94%`) | **5** (`10`, `8.33%`) | **0** | OOC IP | `+1.337 ns` | **115.43 MHz** | **23 mW** (`0.023 W`) | 0.113 W |

> [!TIP]
> **Key Implementation Gains:**
> - Sharing a single `xor_shift_rng` + 1D systolic wave bus cuts LUTs by **34.6%** (`2,443 -> 1,597`) and FFs by **36.9%** (`1,116 -> 704`) while lifting $F_{\max}$ from `106.28 MHz` to `123.29 MHz` on identical `xc7z020` silicon.
> - Annotating sparse Poisson SAIF activity lowered `pynq_layer` estimated dynamic power from `0.045 W` (vectorless) to **`0.025 W`** ([`pynq_layer_xc7z020_power.rpt`](reports/pynq_layer_xc7z020_power.rpt), `17%` / `1,062/6,367` nets matched, Medium confidence; [`systolic_mnist_xc7z020_power.rpt`](reports/systolic_mnist_xc7z020_power.rpt), `31%` matched, High confidence; [`systolic_256_xc7z010_power.rpt`](reports/systolic_256_xc7z010_power.rpt), `32%` matched, High confidence).
> - Earlier single-neuron prototyping reported in the MNIST PDF (`291 LUTs, 197 FFs, 0.50 BRAM`) reflects 1 `stochastic_mac` + 1 `lif_neuron`; [`scripts/build_vivado.tcl`](scripts/build_vivado.tcl) automatically targets Basys 3 (`xc7a35tcpg236-1`) when Artix-7 device files are installed and falls back to `xc7z010clg400-1` (`17,600` LUTs) otherwise.

---

## 3. Hardware–Software Co-Design & MNIST Accuracy

Training is aligned directly to discrete RTL arithmetic ($\beta = 7/8$, integer threshold `128`, `int8` clamped weights `[-127, 127]`, soft reset, residual potential tie-break) in [`scripts/export_weights.py`](scripts/export_weights.py) using Fast-Sigmoid surrogate-gradient QAT.

| Configuration | Timesteps (`T`) | Eval Scope | Accuracy | Silent Frames (`[0]*10`) | Root Cause / Verification Link |
| :--- | :---: | :--- | :---: | :---: | :--- |
| Legacy PYNQ Hardware Run ([`driver.ipynb`](driver.ipynb)) | `8` | 500 imgs (on-board) | **84.80%** (`424/500`) | 61 (`12.2%`) | `>255` threshold + `argmax(counts)` collapsed silent frames to Digit `0` |
| Legacy Systolic Model (`Vth=1000`, hard reset, `>=0` clamp) | `8` | 10,000 MNIST (Python) | **78.76%** | 1,969 (`19.7%`) | High threshold starved spiking + negative clamp broke inhibition |
| **Fixed QAT `int8` PYNQ Golden Model** (`Vth=128`, `(V+4)>>>3`, LFSR16, tie-break) | `8` | 10,000 MNIST (Python) | **92.41%** (`91.17%` w/o tie-break) | Eliminated via `[31:16]` potential | Verified bit-exact in XSim [`tb_layer.sv`](rtl-on-pynq-z2/testbench/tb_layer.sv) (`100/100` words, `9/10` sample) |
| **Fixed QAT `int8` Systolic Golden Model** (`Vth=128`, `(V+4)>>>3`, soft reset, tie-break) | `8` | 10,000 MNIST (Python) | **92.44%** | Eliminated via tie-break | Exact match to `POT_WIDTH=24` systolic RTL physics |
| **Fixed QAT `int8` PYNQ Golden Model** | `20` | 10,000 MNIST (Python) | **92.74%** | — | `T=20` no-deadlock verified in XSim [`tb_layer.sv`](rtl-on-pynq-z2/testbench/tb_layer.sv) |
| **Fixed QAT `int8` Systolic Golden Model** | `20` | 10,000 MNIST (Python) | **92.65%** | — | Verified with soft reset + `POT_WIDTH=24` |

### Summary of Bugs Fixed
1. **Parse, Deadlock & ROM Inference (`rtl-on-pynq-z2/`):** Stripped `0xC2 0xA0` non-breaking spaces and fixed signal ordering in `000Layer.sv`; replaced fixed `[2:0]` timestep counting with `$clog2(MAX_TIMESTAMPS)` in `002lif.sv`; converted ROM reads to synchronous single-port prefetch (`(* rom_style = "block" *)`) with 10 decorrelated 16-bit LFSR seeds and unbiased `255 -> 100%` thresholding in `001accumulator.sv`.
2. **Signed Arithmetic & Alignment (`rtl-systollic-array/`):** Fixed conditional-expression unsigned coercion on `>>>` in `lif_neuron.sv`, registered `current_spike` by 1 cycle in `snn_top.sv` to align with synchronous BRAM reads, widened datapaths to `POT_WIDTH = 24`, and guarded `synapse_idx` bounds in `snn_core.sv`.
3. **Race-Free Self-Checking Verification:** Converted all 4 testbenches ([`tb_layer.sv`](rtl-on-pynq-z2/testbench/tb_layer.sv), [`tb_snn_core.sv`](rtl-systollic-array/testbench/tb_snn_core.sv), [`tb_snn_top.sv`](rtl-systollic-array/testbench/tb_snn_top.sv), [`tb_network.sv`](rtl-systollic-array/testbench/tb_network.sv)) to `@(negedge clk)` timing with automated `[PASS]`/`[FAIL]` assertions covering backpressure, negative shift-leak, `784`-input overflow (`sum = 99,568`), and 100% bit-exact scoreboards.

---

## 4. Verification & Quick Start

### Verify Weights & Run Full RTL Regression
```powershell
# 1. Verify Weights/data.csv, Weights/weights_int8.csv, and weight_0..9.mem match 100%
python scripts/export_weights.py --verify-only

# 2. Run all 4 self-checking SystemVerilog suites in Vivado XSim (Windows)
powershell -ExecutionPolicy Bypass -File scripts/run_sim.ps1
```
```bash
# Linux / macOS / GitHub Actions CI (Icarus Verilog -g2012)
chmod +x scripts/run_sim.sh && ./scripts/run_sim.sh
```

### Reproduce Vivado Synthesis, P&R & SAIF Power Reports (`reports/`)
```powershell
powershell -ExecutionPolicy Bypass -File scripts/run_vivado_impl.ps1
```

### Run Updated v2 Telemetry Driver on PYNQ-Z2
After rebuilding `layer.bit` from [`rtl-on-pynq-z2/`](rtl-on-pynq-z2/), run [`driver.ipynb`](driver.ipynb) or invoke [`scripts/pynq_driver.py`](scripts/pynq_driver.py):
```python
from pynq import Overlay
from scripts.pynq_driver import predict_image_pynq

ol = Overlay("layer.bit")
pred, counts, potentials = predict_image_pynq(ol.axi_dma_0, image_28x28, timesteps=8)
```

---

## 5. Repository Structure

```text
neuromorphic-lif-rtl/
├── .github/workflows/rtl-ci.yml         # Ubuntu CI (Icarus Verilog + golden check)
├── Weights/
│   ├── data.csv                         # Float QAT metadata + 7840 quantized weights
│   └── weights_int8.csv                 # Exact int8 weight matrix [-127, 127]
├── docs/Notes/
│   └── snn_intuition_and_math.md        # Illustrated SNN & RTL co-design companion notes
├── reports/                             # Vivado 2025.2 post-P&R util, timing & SAIF power reports
├── rtl-on-pynq-z2/
│   ├── 000Layer.sv                      # AXI-Stream 10-neuron layer top (broadcast + serializer)
│   ├── 001accumulator.sv                # Block ROM stochastic MAC with 16-bit LFSR
│   ├── 002lif.sv                        # Rounded-leak LIF + {pot16, count8, train8} packetizer
│   ├── weight_0.mem .. weight_9.mem     # 16-bit hex sign-extended BRAM init files (784 entries)
│   ├── blockdesignforpynq.png           # Vivado Zynq AXI-DMA block design diagram
│   └── testbench/
│       ├── tb_layer.sv                  # Self-checking AXI-Stream + backpressure + MNIST suite
│       └── vectors/                     # Exported MNIST images, golden words & labels (.mem)
├── rtl-systollic-array/
│   ├── design/
│   │   ├── network_top.sv               # Parameterized 1D wave-pipelined systolic array
│   │   ├── snn_top.sv                   # Single-core top wrapper with aligned PRNG
│   │   ├── snn_core.sv                  # Neuron core (synaptic_ram + MAC + LIF)
│   │   ├── lif_neuron.sv                # Signed 24-bit midpoint-rounded LIF neuron
│   │   ├── synaptic_ram.sv              # Single-port synchronous weight RAM
│   │   └── xor_shift_rng.sv             # 32-bit Xorshift PRNG
│   ├── python scripts for testing/test.ipynb
│   └── testbench/
│       ├── tb_snn_core.sv               # Directed negative-leak + 784-input overflow tests
│       ├── tb_snn_top.sv                # One-hot RAM alignment & Bernoulli bounds tests
│       └── tb_network.sv                # 6-tick bit-exact systolic scoreboard across 10 neurons
├── scripts/
│   ├── export_weights.py                # QAT trainer, BRAM .mem exporter & golden verifier
│   ├── pynq_driver.py                   # v2 PYNQ-Z2 DMA helper + residual potential tie-breaker
│   ├── run_sim.ps1                      # One-command Vivado XSim regression (Windows)
│   ├── run_sim.sh                       # One-command Icarus Verilog regression (Linux / CI)
│   ├── run_vivado_impl.ps1              # XSim SAIF capture + Vivado batch P&R orchestrator
│   └── build_vivado.tcl                 # Vivado non-project synthesis, P&R & SAIF power script
├── driver.ipynb                         # PYNQ-Z2 notebook (legacy 84.8% run + v2 driver cell)
├── lifneuron.ipynb                      # Initial LIF exploration notebook
├── SNNExploration.ipynb                 # SNN training exploration notebook
├── Spiking Neural Networks for Image Classification on MNIST.pdf
└── TemporalSpectralTernarySNNKWSCapstoneReport.pdf
```
