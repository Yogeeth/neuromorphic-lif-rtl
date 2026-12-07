# Spiking Neural Networks (SNNs): Intuition, Mathematics & Hardware Co-Design

> [!NOTE]
> **Companion Field Guide** to [README.md](../../README.md), grounded directly in our two technical reports:
> - **Static Vision FPGA RTL Report:** [Biological Intuition on Digital Hardware: An RTL Implementation of Poisson-Encoded SNNs for Static Image Classification (PDF)](../../Spiking%20Neural%20Networks%20for%20Image%20Classification%20on%20MNIST.pdf)
> - **Edge Audio Capstone Report:** [Temporal-Spectral Ternary Encoding with Global Dead-Zone Control for Spiking Keyword Spotting (PDF)](../../TemporalSpectralTernarySNNKWSCapstoneReport.pdf)

---

## Contents
1. [The Paradigm Shift: Von Neumann ANNs vs. Neuromorphic SNNs](#1-the-paradigm-shift-von-neumann-anns-vs-neuromorphic-snns)
2. [Biological Action Potentials & Continuous-Time RC Physics](#2-biological-action-potentials--continuous-time-rc-physics)
3. [Discrete-Time Digital LIF Model & RTL Fixed-Point Physics](#3-discrete-time-digital-lif-model--rtl-fixed-point-physics)
4. [Spike Encoding: Rate (Poisson), Temporal (TTFS) & Temporal–Spectral Ternary](#4-spike-encoding-rate-poisson-temporal-ttfs--temporalspectral-ternary)
5. [Surrogate Gradient Learning & Hardware-Matched QAT](#5-surrogate-gradient-learning--hardware-matched-qat)
6. [Zynq-7000 SoC Mapping & The Four Hardware Scaling Laws](#6-zynq-7000-soc-mapping--the-four-hardware-scaling-laws)
7. [Reference Fixed-Point Python Twin & Symbol Table](#7-reference-fixed-point-python-twin--symbol-table)

---

## 1. The Paradigm Shift: Von Neumann ANNs vs. Neuromorphic SNNs

In conventional deep learning, information is processed as dense **static snapshots** (floating-point vectors multiplied at every layer, every frame). In **Spiking Neural Networks (SNNs)**, information is **event-driven over time** — neurons stay silent until enough evidence accumulates to trigger an all-or-nothing pulse (*spike*).

```mermaid
flowchart LR
    subgraph VN["Traditional Von Neumann ANN (Dense Every Frame)"]
        DRAM["Off-Chip DRAM / Weights<br/>(100-1000 pJ per load)"] -->|Memory Bus Bottleneck| MAC["Dense Float MAC Array<br/>(4.6 pJ/MAC @ 45nm)"]
        MAC -->|Write Activations| DRAM
    end

    subgraph SNN["Neuromorphic Event-Driven SNN (Sparse Conditional Add)"]
        SPK["Binary Spike Stream S in {0, 1}"] --> GATE{"Spike == 1 ?"}
        GATE -- "Yes (sparse)" --> ADD["Accumulator += int8 Weight<br/>(0 DSPs; local BRAM fetch)"]
        GATE -- "No (0)" --> IDLE["Skip Accumulate<br/>(Zero Dynamic Weight Ops)"]
        ADD --> LIF["Shift-Leak LIF Update<br/>(V - ((V + 4) >>> 3))"]
    end
```

### Why Move Beyond Standard ANNs?
- **The AI Energy Crisis:** The human brain executes continuous sensory perception, speech comprehension, and control on roughly **$20\text{ W}$**, whereas a data-center GPU such as an NVIDIA A100 draws $\sim 400\text{ W}$. Even more striking is the per-operation gap driven by the **Von Neumann memory bottleneck**:

| Operation (45 nm CMOS / System Reference) | Reported Energy Cost | Architectural Implication |
| :--- | :---: | :--- |
| **32-bit Float Add (AC)** *(Horowitz 2014)* | $0.9\text{ pJ}$ | Core SNN conditional accumulation primitive |
| **32-bit Float Multiply-Accumulate (MAC)** *(Horowitz 2014)* | $4.6\text{ pJ}$ ($3.7 + 0.9$) | Core dense ANN arithmetic primitive |
| **Local `int8` Weight SRAM Fetch** *(Lemaire et al. 2022)* | $1.25\text{ pJ}$ | Exceeds AC arithmetic when uncached |
| **General SRAM Cache Load** | $\sim 5\text{ pJ}$ | On-chip buffer access (~5x arithmetic add) |
| **Off-Chip DRAM Fetch** | $100\text{–}1000\text{ pJ}$ | ~90% of deep learning inference energy is data movement |

- **Dense vs. Event-Driven Example (`784 -> 256 -> 10` MNIST):** A conventional MLP executes $784 \times 256 + 256 \times 10 = 203{,}264$ dense MACs on *every single image*, even blank background noise. In biology, only **$1\text{–}5\%$** of cortical neurons are active at any instant while $95\text{–}99\%$ remain quiescent.

### ANN (2nd Gen) vs. SNN (3rd Gen)

| Property | Artificial Neural Network (2nd Gen) | Spiking Neural Network (3rd Gen) |
| :--- | :--- | :--- |
| **Neuron Output** | Continuous float / multi-bit scalar | Discrete pulse: binary $\{0,1\}$ or ternary $\{-1,0,+1\}$ |
| **Layer Activity** | Always active every forward pass | Event-driven; active only on threshold crossing |
| **Time Dimension** | Not modeled natively | Intrinsic physical state via membrane integration |
| **Information Carrier** | Scalar activation amplitude | Spike timing, polarity, firing frequency & neuron ID |
| **Primary Hardware Op** | Dense Multiply-Accumulate (`MAC`) | Sparse conditional Accumulate (`AC`, **0 DSPs**) |
| **Dynamic Energy Scaling** | Constant regardless of input salience | Scales with active spike density $\rho$ |

---

## 2. Biological Action Potentials & Continuous-Time RC Physics

### The Leaky-Bucket Intuition
A biological neuron integrates charge like an electrical **parallel resistor–capacitor (RC) circuit**:
1. **Integrate:** Incoming spikes inject packets of synaptic charge into membrane capacitance $C_m$.
2. **Leak:** Charge continuously leaks through membrane resistance $R_m$ back toward resting potential $V_{\text{rest}}$.
3. **Fire:** Once membrane voltage $V(t)$ crosses threshold $\theta$, an output spike $S(t) = 1$ is emitted.
4. **Reset:** Potential resets (soft subtraction $V - \theta$ or hard reset to $V_{\text{reset}}$).

```mermaid
flowchart LR
    IN["Pre-Synaptic Spikes x_i[t]"] --> WEIGHT["Sum Weighted Active Inputs<br/>Sigma (w_i * x_i[t])"]
    MEM["Previous Potential V[t-1]"] --> LEAK["Exponential / Shift Leak<br/>beta * V[t-1]"]
    WEIGHT --> SUM(("+"))
    LEAK --> SUM
    SUM --> PRE["Pre-Reset Potential U[t]"]
    PRE --> CMP{"U[t] >= theta ?"}
    CMP -- "Yes: Fire S=1" --> SOFT["Soft Reset: V[t] = U[t] - theta<br/>(Hard Reset: V[t] = 0)"]
    CMP -- "No: Silent S=0" --> HOLD["Keep V[t] = U[t]"]
    SOFT --> MEM
    HOLD --> MEM
```

> [!TIP]
> **Coincidence Detection:** Because past spikes decay exponentially, spikes arriving **close together in time** sum constructively and cross threshold $\theta$, whereas scattered noise spikes leak away before reaching threshold.

### Continuous-Time RC Differential Equation
From Kirchhoff's current law on the parallel $R_m C_m$ membrane:

$$
C_m \frac{dV(t)}{dt} = -\frac{V(t) - V_{\text{rest}}}{R_m} + I(t)
$$

Multiplying through by $R_m$, defining the membrane time constant $\tau_m = R_m C_m$, and setting $V_{\text{rest}} = 0$ yields the standard LIF differential equation:

$$
\tau_m \frac{dV(t)}{dt} = -V(t) + R_m I(t)
$$

With spike-train synaptic current $I(t) = \sum_i w_i \sum_k \delta(t - t_{i,k})$, the closed-form membrane response for unit membrane resistance is a superposition of decaying exponentials:

$$
V(t) = \sum_{i,k} w_i \, e^{-\frac{t - t_{i,k}}{\tau_m}} \, u(t - t_{i,k})
$$

---

## 3. Discrete-Time Digital LIF Model & RTL Fixed-Point Physics

Discretizing time into synchronous hardware clock/frame steps $\Delta t$ via forward Euler integration gives the exact update rule executed on GPUs and FPGAs:

$$
U[t] = \beta V[t-1] + W X[t] + b
$$

$$
S[t] = \Theta\big(U[t] - \theta\big) =
\begin{cases}
1, & U[t] \ge \theta \\
0, & \text{otherwise}
\end{cases}
$$

$$
\beta = 1 - \frac{\Delta t}{\tau_m} \approx e^{-\Delta t / \tau_m} \in (0, 1), \qquad \tau_m = \frac{-\Delta t}{\ln(\beta)}
$$

### Steady-State Gain & Weight Initialization Rule
Under sustained constant synaptic drive $W \cdot X$, $V[t]$ converges to a steady-state asymptote:

$$
V_{\text{steady}} = \frac{W \cdot X}{1 - \beta} \implies \text{Target firing drive: } W \cdot X \approx \theta(1 - \beta)
$$

For our hardware leak factor $\beta = 7/8 = 0.875$ ($\tau_m \approx 7.49$ steps), $\frac{1}{1 - \beta} = \mathbf{8\times}$. That $8\times$ accumulation gain explains why narrow 8-bit membrane registers silently wrap around (`Q4.x` suffered ~4,700 overflows in our audio audit, whereas **24-bit** registers in [`network_top.sv`](../../rtl-systollic-array/design/network_top.sv) / `Q5.6 INT12` in audio KWS eliminate overflow completely).

### Hard Reset vs. Soft Reset

| Mechanism | Post-Spike Update Rule | Training & Silicon Trade-off |
| :--- | :--- | :--- |
| **Hard Reset** | $V[t] \leftarrow V_{\text{reset}}$ (`0`) | Simplest mux (`1'b0`), but discards excess suprathreshold energy $(U[t] - \theta)$ and distorts firing rate estimation. |
| **Soft Reset** *(used in our RTL)* | $V[t] \leftarrow U[t] - \theta$ | Preserves residual charge $(U[t] - \theta)$ cleanly into the next timestep; matches BPTT surrogate training accurately (`SOFT_RESET = 1`). |

### Hardware Bit-Shift Leak Trap: Raw Truncation vs. Midpoint Rounding

> [!IMPORTANT]
> **Why `>>> 3` creates an asymmetric positive floor bias — and how `(V + 4) >>> 3` fixes it:**
>
> Multiplying by floating-point $\beta = 0.875$ requires a hardware multiplier or DSP block. Instead, [`002lif.sv`](../../rtl-on-pynq-z2/002lif.sv) and [`lif_neuron.sv`](../../rtl-systollic-array/design/lif_neuron.sv) compute exact $\beta = 1 - 2^{-3} = 7/8 = 0.875$ using a single arithmetic shift-subtract:
>
> - **Raw truncation `V - (V >>> 3)`:** In two's-complement arithmetic, shifting right truncates toward $-\infty$. For small **positive** potentials $1 \le V \le 7$, `V >>> 3 == 0`, so the neuron stops decaying completely (`positive floor stall`)! Meanwhile, $-7 \le V \le -1$ shifts to `-1`, so negative potentials decay all the way to zero.
> - **Our 1-Adder Fix (`(V + 4) >>> 3`):** Adding rounding offset $2^{\text{LEAK\_SHIFT}-1} = 4$ before `>>> 3` removes positive floor stall (`V = 5` leaks by `1` instead of `0`) and lifted `INT12` exact spike-count agreement with FP32 from `72.8% -> 85.9%` in our fixed-point audit.
> - **Verilog Signedness Pitfall Fixed:** Never mix an unsigned literal like `{(POT_WIDTH+1){1'b0}}` in the false branch of `(LEAK_SHIFT > 0) ? (pot_rounded >>> LEAK_SHIFT) : ...` — IEEE 1800 coerces the entire ternary expression to unsigned, turning `>>>` into a logical shift on negative membrane potentials! Both [`002lif.sv`](../../rtl-on-pynq-z2/002lif.sv) and [`lif_neuron.sv`](../../rtl-systollic-array/design/lif_neuron.sv) explicitly keep `pot_rounded >>> LEAK_SHIFT` in a `signed` wire before muxing.

---

## 4. Spike Encoding: Rate (Poisson), Temporal (TTFS) & Temporal–Spectral Ternary

A continuous pixel ($0.85$) or log-mel bin cannot be sent directly over a **1-bit binary wire** (or 2-bit ternary wire). Encoding converts amplitude into **events distributed over time**.

### A. Bernoulli / Poisson Rate Coding (Used in Our MNIST FPGA RTL)
- At each timestep $t$, compare pixel intensity $p \in [0, 255]$ against a hardware PRNG (`rng_val`): emit a spike when `p == 255 || p > rng_val` (fixing the edge case where strict `255 > rng_val` failed whenever `rng == 255`, giving true $p/256$ expectations).
- **Bucket-with-a-Hole Analogy:** A deterministic counter pours exact regular drops; a Bernoulli/Poisson generator drops random impulses whose instantaneous timing fluctuates, **but over the leaky integration window (bucket) the membrane potential settles to the same expected level** while smoothing power draw.

> [!WARNING]
> **Preventing the "Soldier March" Correlation Bug:**
> Using the **exact same RNG threshold** for every pixel/neuron forces pixels with identical intensity to spike on the exact same clock cycles, creating spatial correlation, `di/dt` current surges, and network harmonics.
> - Hardware Fix 1 (**XOR Masking** from report): `RNG_pixel = LFSR_output ^ pixel_ID`.
> - Hardware Fix 2 (**Decorrelated Seeds** in [`000Layer.sv`](../../rtl-on-pynq-z2/000Layer.sv)): Assigning 10 distinct maximal 16-bit seeds (`16'hBFB6`, `16'h8A4F`, ..., `16'h6D87`) across the 10 parallel MAC lanes.

### B. Rate Coding vs. Time-to-First-Spike (TTFS) on MNIST

| Metric / Property (MNIST Software Study, 3 Epochs) | Poisson / Rate Coding | Time-to-First-Spike (TTFS) |
| :--- | :--- | :--- |
| **Encoding Rule** | $P(\text{spike}) = p/255$ per step | $t_{\text{spike}}(p) = \text{round}((1 - p)(T - 1))$, fires at most once |
| **Test Accuracy ($T=5 / T=10$)** | `90.94%` ($T=5$, `2..5` optimal) | **`91.40%`** ($T=10$, ~2.5x fewer spikes) |
| **Input Current Peak Range** | `-5.7` to `+5.3` (spread across $T$) | **`-37.7` to `+16.4`** (4–7x higher transient current!) |
| **Min Fixed-Point Register Width** | Signed Q4.4 (`8-bit` suffices; `24-bit` safe) | **12-bit signed (`Q6.2`) minimum** to avoid wrap-around overflow |
| **Timestep Over-Budget Behavior** | Accuracy *drops* (`90.13%` at $T=20 \to 88.42\%$ at $T=50$) due to variance & BPTT gradient dilution | Stable latency ramp (`T=10` sweeps full range cleanly) |

### C. From Static Vision to Temporal–Spectral Speech KWS (Capstone Extension)
Static MNIST images have **no intrinsic time axis**, forcing FPGA accelerators to burn LFSRs to fabricate artificial Poisson time steps. Speech spectrograms $X \in \mathbb{R}^{F \times T}$ (`F = 40` Mel bins, `T = 101` frames), by contrast, carry information natively along **both time and frequency axes**:

$$
d^T[i, t] = x[i, t] - x[i, t - 1], \qquad d^F[i, t] = x[i, t] - x[i - 1, t]
$$

$$
Q_\varepsilon(d) =
\begin{cases}
0, & |d| \le \varepsilon \\
+1, & d > \varepsilon \\
-1, & d < -\varepsilon
\end{cases}
\qquad \Longrightarrow \qquad
S = \operatorname{stack}\big(Q_\varepsilon(D^T),\, Q_\varepsilon(D^F)\big) \in \{-1, 0, +1\}^{2 \times F \times T}
$$

- **Why Both Axes Matter (Nullspace Complementarity):** $\ker(D^T)$ loses steady-state vowel formants; $\ker(D^F)$ loses common-mode energy trajectories; their intersection contains only a global constant offset.
- **Controlled 12-Class GSC-v2 Results (Shared Spiking DS-CNN, `156.5k` params):** **Two-axis T+F reaches `90.06%` test accuracy** (`+2.78 pts` over Temporal-only `87.28%`, `+5.58 pts` over Spectral-only `84.48%`, `+16.18 pts` over Rate/Poisson `73.88%`, zero learned encoder parameters) at **$5.02\text{ }\mu\text{J}$** analytical arithmetic energy ($9.24\times$ below matched dense ANN `46.39 uJ`; **$4.67\times$ lower Lemaire memory+arithmetic total** `12.64 vs. 59.00 uJ`) while eliminating all LFSR hardware.

---

## 5. Surrogate Gradient Learning & Hardware-Matched QAT

### The Dead-Gradient Problem
Standard backpropagation needs $\frac{\partial S[t]}{\partial U[t]} = \frac{d}{dU}\Theta(U[t] - \theta) = \delta(U[t] - \theta)$, which is **$0$ almost everywhere** and $\infty$ at $U = \theta$ — killing all weight updates.

### Surrogate Gradient Backpropagation Through Time (BPTT)
During the **forward pass**, the true step function runs unchanged so hardware spike physics remain exact. During the **backward pass only**, $\delta(U[t] - \theta)$ is replaced by a smooth localized surrogate kernel $\hat{g}(U[t] - \theta)$:

| Surrogate Kernel | Backward Derivative $\hat{g}(x)$ | Where Used in This Repository |
| :--- | :--- | :--- |
| **Arctangent (`ATan`)** | $\dfrac{\alpha}{1 + (\pi \alpha x)^2}$ ($\alpha = 2.0$) | Initial MNIST exploratory notebooks & `EdgeAudioSNN` |
| **Fast Sigmoid (`FastSig`)** | $\dfrac{1}{(1 + k\|x\|)^2}$ ($k = 4.0$) | [`scripts/export_weights.py`](../../scripts/export_weights.py) QAT & GSC-v2 benchmark (fast, high sparsity) |
| **Piecewise Linear (Triangle)** | $\max(0,\, 1 - \|x\|)$ | Multiplier-free derivative option |

### Closing the Legacy HW–SW Gap on MNIST (`84.80% -> 92.41%`)
Naive post-training truncation of float weights to `.mem` files + `THRESHOLD > 255` + raw `argmax(counts)` caused **61 / 500 silent images** on PYNQ-Z2 (`424/500 = 84.80%`), collapsing silent inputs to Digit `0`. Training [`scripts/export_weights.py`](../../scripts/export_weights.py) with **Straight-Through Estimator (STE) QAT** locked directly to $\beta = 0.875$, `int8` range `[-127, 127]`, integer threshold `128`, soft reset, and `{pot_sat16, spike_count8, spike_train8}` output packing lifted bit-exact MNIST accuracy to **`92.41%` (`T=8`)** and **`92.74%` (`T=20`)**.

---

## 6. Zynq-7000 SoC Mapping & The Four Hardware Scaling Laws

![Vivado Zynq-7000 AXI-DMA Block Design](../../rtl-on-pynq-z2/blockdesignforpynq.png)

In the PYNQ-Z2 system above, the **ARM Cortex-A9 PS** writes normalized 784-byte frames into DDR3 buffers and dispatches them through `axi_dma_0` (`MM2S` $\to$ `layer_0` $\to$ `S2MM`). Inside the Programmable Logic, **10 `stochastic_mac` + `lif_neuron` lanes** consume zero DSPs (`10 RAMB18E1 = 5 BRAM36` tiles) and serialize `{pot_sat16[31:16], spike_count[15:8], spike_train[7:0]}` back to DDR3.

### Architectural Scaling Bottlenecks & Proven Hardware Solutions

| Bottleneck at Scale ($10^3+$ Neurons) | Naive Broadcast Failure Mode | Industry / Repository Hardware Solution | Verified Quantitative Result in Our Studies |
| :--- | :--- | :--- | :--- |
| **1. Routing Congestion & Fan-Out** | Driving 1 bus to 1,000 MACs in 10 ns fails setup timing | **1D Wave-Pipelined Systolic Array** ([`network_top.sv`](../../rtl-systollic-array/design/network_top.sv)) / NoC | **`-34.6%` LUTs** (`2,443 -> 1,597`), **`-36.9%` FFs**, $+17\text{ MHz}$ ($F_{\max} = 123.29\text{ MHz}$) on `xc7z020` |
| **2. BRAM Exhaustion (Memory Wall)** | Stamping 1,000 `RAMB18E1` exceeds `xc7z020` limit (`280` `RAMB18E1` max) | **Time-Division Multiplexing (TDM)** of virtual neurons over shared wide BRAMs | `152.8 KB` `int8` DS-CNN weights fit in `~25–27%` of Zynq-7020 BRAM (`35–38` tiles) |
| **3. Dense Polling vs. I/O Bloat** | Scanning 10k silent neurons wastes cycles; 15b coordinate AER bloats payload when active | **Packed 2-bit `(valid, sign)` bus** for $\rho > 13.33\%$; **Address-Event Representation (AER)** when sparse ($\rho \le 13.33\%$) | At $\rho = 0.553$, packed 2-bit is $2{,}020\text{ B}$ vs. $8{,}378\text{ B}$ for 15-bit AER ($4.15\times$ smaller) |
| **4. Power Surges / SSN ($di/dt$)** | Synchronized spikes brown out power rails | **Decorrelated LFSR seeds / XOR masks**, GALS clocking, deterministic differential encoders | [`000Layer.sv`](../../rtl-on-pynq-z2/000Layer.sv) decorrelated 16-bit seeds; SAIF dynamic power measured at `24–25 mW` |

---

## 7. Reference Fixed-Point Python Twin & Symbol Table

Below is the exact integer update physics implemented across our hardware ([`002lif.sv`](../../rtl-on-pynq-z2/002lif.sv), [`lif_neuron.sv`](../../rtl-systollic-array/design/lif_neuron.sv)) and verified bit-for-bit in [`scripts/export_weights.py`](../../scripts/export_weights.py):

```python
# Exact hardware-matched discrete LIF update (beta = 7/8 = 0.875, threshold = 128)
pot = 0
spike_count = 0
round_half = 1 << (leak_shift - 1)   # +4 when leak_shift == 3

for t in range(T):
    acc = sum(w_int8[i] for i in range(N) if spike[t][i])  # Multiplier-free conditional add
    leak = (pot + round_half) >> leak_shift                 # Midpoint-rounded V/8 shift-leak
    integrated = (pot - leak) + acc

    if integrated >= 128:
        pot = integrated - 128                              # Soft reset preserves excess charge
        spike_out = 1
        spike_count += 1
    else:
        pot = integrated
        spike_out = 0
```

### Key Mathematical Symbols Reference

| Symbol | Meaning | Hardware / Benchmark Value |
| :--- | :--- | :--- |
| $V[t],\, U[t]$ | Post-reset and pre-reset membrane potential | Signed `24-bit` (`network`) / `32-bit` (`layer`) |
| $\beta$ | Discrete membrane leak factor ($1 - \Delta t / \tau_m$) | $7/8 = 0.875$ via `(V + 4) >>> 3` |
| $\tau_m$ | Continuous RC membrane time constant ($R_m C_m$) | $\approx 7.49$ steps ($\Delta t = 1$) at $\beta = 0.875$ |
| $\theta$ | Firing threshold potential | `128` (`1.0` scaled by $2^7$) |
| $S[t]$ | Emitted spike event | $\{0, 1\}$ (MNIST RTL) or $\{-1, 0, +1\}$ (KWS T+F) |
| $T$ | Integration timesteps per sample | `8` or `20` (MNIST); `101` frames (GSC-v2) |
| $\hat{g}(x)$ | Surrogate backward derivative kernel | `FastSigmoid` ($k=4$) / `ATan` ($\alpha=2$) |
| $\rho,\, N_{\text{evt}}$ | Normalized active spike density & total events | $\rho = \|S\|_0 / (CFT)$ |
| $\varepsilon$ | Shared global dead-zone threshold (KWS encoder) | $\varepsilon \ge 0$ (pilot optimal $\approx 0.10$) |
