#!/usr/bin/env python3
"""
Deterministic Weight Quantization, QAT Training & Golden Co-Simulation Exporter
for neuromorphic-lif-rtl (both rtl-on-pynq-z2 and rtl-systollic-array).

Usage:
  python scripts/export_weights.py --verify-only
  python scripts/export_weights.py --from-npz path/to/qat_weights.npz
  python scripts/export_weights.py --retrain-qat
  python scripts/export_weights.py --gen-vectors build/vectors --mnist-npz path/to/mnist.npz --num-images 10
"""

import argparse
import csv
import gzip
import math
import os
import sys
import time
import urllib.request
import numpy as np

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DATA_CSV = os.path.join(REPO_ROOT, "Weights", "data.csv")
INT8_CSV = os.path.join(REPO_ROOT, "Weights", "weights_int8.csv")
MEM_DIR = os.path.join(REPO_ROOT, "rtl-on-pynq-z2")

SCALE_FACTOR = 128
THRESHOLD_INT = 128
BETA_DECAY = 0.875  # 1 - 1/8 = 7/8 (matches RTL (V + 4) >>> 3 shift leak)
TAU_MEM = -1.0 / math.log(BETA_DECAY)  # ~7.4896

# Same 10 decorrelated 16-bit maximal LFSR seeds used in rtl-on-pynq-z2/000Layer.sv
LFSR16_SEEDS = [
    0xBFB6, 0x8A4F, 0x96E4, 0xE1BD, 0xCC52,
    0xD8EB, 0x2B80, 0x3659, 0x02EE, 0x6D87,
]


def load_csv_weights():
    with open(DATA_CSV, "r", encoding="utf-8") as f:
        rows = list(csv.reader(f))
    meta = [r[:5] for r in rows[1:]]
    w_flt = np.array([[float(x) for x in r[5:]] for r in rows[1:]], dtype=np.float64)
    with open(INT8_CSV, "r", encoding="utf-8") as f:
        w_int = np.array([[int(x) for x in r] for r in csv.reader(f)], dtype=np.int64)
    return meta, w_flt, w_int


def export_all_weights(W_int):
    assert W_int.shape == (10, 784), f"Expected (10, 784), got {W_int.shape}"
    assert W_int.min() >= -128 and W_int.max() <= 127, "Weights exceed signed int8 range"

    W_flt = W_int.astype(np.float64) / float(SCALE_FACTOR)
    os.makedirs(os.path.dirname(DATA_CSV), exist_ok=True)
    os.makedirs(MEM_DIR, exist_ok=True)

    # 1. Weights/data.csv
    header = ["neuron_index", "threshold", "reset_voltage", "tau", "beta_decay_factor"] + [
        f"w_in_{i}" for i in range(784)
    ]
    with open(DATA_CSV, "w", encoding="utf-8", newline="") as f:
        writer = csv.writer(f)
        writer.writerow(header)
        for n in range(10):
            row = [n, 1.0, 0.0, f"{TAU_MEM:.6f}", f"{BETA_DECAY:.6f}"] + [
                f"{x:.8f}" for x in W_flt[n]
            ]
            writer.writerow(row)

    # 2. Weights/weights_int8.csv
    with open(INT8_CSV, "w", encoding="utf-8", newline="") as f:
        writer = csv.writer(f)
        for n in range(10):
            writer.writerow([int(x) for x in W_int[n]])

    # 3. rtl-on-pynq-z2/weight_0.mem .. weight_9.mem (16-bit signed hex)
    for n in range(10):
        mem_path = os.path.join(MEM_DIR, f"weight_{n}.mem")
        with open(mem_path, "w", encoding="utf-8", newline="\n") as f:
            for val in W_int[n]:
                f.write(f"{int(val) & 0xFFFF:04x}\n")

    print(f"[EXPORT OK] Wrote {DATA_CSV}, {INT8_CSV}, and weight_0..9.mem ({MEM_DIR})")


def verify_sync():
    meta, w_flt, w_int = load_csv_weights()
    assert len(meta) == 10 and w_flt.shape == (10, 784) and w_int.shape == (10, 784)
    for idx, m in enumerate(meta):
        assert int(m[0]) == idx
        beta_csv = float(m[4])
        assert abs(beta_csv - BETA_DECAY) < 1e-4, f"Neuron {idx} beta mismatch: {beta_csv} vs {BETA_DECAY}"

    recon = np.clip(np.round(w_flt * SCALE_FACTOR), -128, 127).astype(np.int64)
    max_diff = int(np.abs(recon - w_int).max())
    assert max_diff == 0, f"data.csv vs weights_int8.csv mismatch (max_diff={max_diff})"

    for n in range(10):
        mem_path = os.path.join(MEM_DIR, f"weight_{n}.mem")
        assert os.path.exists(mem_path), f"Missing {mem_path}"
        with open(mem_path, "r", encoding="utf-8") as f:
            lines = [ln.strip() for ln in f if ln.strip()]
        assert len(lines) == 784, f"{mem_path} has {len(lines)} lines, expected 784"
        for i, hx in enumerate(lines):
            raw = int(hx, 16)
            signed_val = raw - 0x10000 if raw >= 0x8000 else raw
            assert signed_val == int(w_int[n, i]), (
                f"{mem_path}[{i}]: {signed_val} != weights_int8[{n},{i}]={w_int[n,i]}"
            )
    print(
        f"[VERIFY OK] data.csv (beta={BETA_DECAY}), weights_int8.csv "
        f"[{int(w_int.min())}, {int(w_int.max())}], and weight_0..9.mem are 100% synchronized."
    )


def rtl_pynq_golden(W_int, img_u8, T=8, th=128, leak_shift=3, soft_reset=True, rounded_leak=True, lfsr_init=None):
    """Exact bit-for-bit Python twin of rtl-on-pynq-z2/000Layer.sv + 001accumulator.sv + 002lif.sv."""
    lfsr = list(LFSR16_SEEDS) if lfsr_init is None else list(lfsr_init)
    pot = [0] * 10
    spike_train = [0] * 10
    spike_count = [0] * 10
    round_half = (1 << (leak_shift - 1)) if (rounded_leak and leak_shift > 0) else 0

    for _t in range(T):
        for n in range(10):
            acc = 0
            x = lfsr[n]
            for px_idx in range(784):
                fb = ((x >> 15) ^ (x >> 13) ^ (x >> 12) ^ (x >> 10)) & 1
                x = ((x << 1) | fb) & 0xFFFF
                px = int(img_u8[px_idx]) & 0xFF
                if px == 255 or px > (x & 0xFF):
                    acc += int(W_int[n, px_idx])
            lfsr[n] = x

            # 002lif.sv fixed-point leak + threshold + reset
            # Note: In Python, arithmetic >> on negative ints equals floor division, matching Verilog >>>
            leak_val = (pot[n] + round_half) >> leak_shift
            integrated = (pot[n] - leak_val) + acc
            if integrated >= th:
                pot[n] = (integrated - th) if soft_reset else 0
                spike_train[n] = ((spike_train[n] << 1) | 1) & 0xFF
                spike_count[n] = (spike_count[n] + 1) & 0xFF
            else:
                pot[n] = integrated
                spike_train[n] = (spike_train[n] << 1) & 0xFF

    # Match 002lif.sv m_axis_tdata packing: {pot_sat16, spike_count8, spike_train8}
    words = []
    for n in range(10):
        p_sat = max(-32768, min(32767, pot[n])) & 0xFFFF
        word = (p_sat << 16) | ((spike_count[n] & 0xFF) << 8) | (spike_train[n] & 0xFF)
        words.append(word & 0xFFFFFFFF)
    return words, spike_count, pot, lfsr


def generate_vectors(out_dir, mnist_npz, num_images=5):
    os.makedirs(out_dir, exist_ok=True)
    _, _, w_int = load_csv_weights()
    d = np.load(mnist_npz)
    X_te, y_te = d["X_test"], d["y_test"]

    indices = list(range(num_images))
    img_hex_path = os.path.join(out_dir, "mnist_images.mem")
    exp_hex_path = os.path.join(out_dir, "mnist_golden_words.mem")
    lbl_hex_path = os.path.join(out_dir, "mnist_labels.mem")

    correct = 0
    lfsr_state = list(LFSR16_SEEDS)
    with open(img_hex_path, "w", encoding="utf-8") as fi, \
         open(exp_hex_path, "w", encoding="utf-8") as fe, \
         open(lbl_hex_path, "w", encoding="utf-8") as fl:
        for k, idx in enumerate(indices):
            img = X_te[idx]
            lbl = int(y_te[idx])
            words, sc, pots, lfsr_state = rtl_pynq_golden(
                w_int, img, T=8, th=THRESHOLD_INT, lfsr_init=lfsr_state
            )
            pred = int(np.argmax(sc)) if max(sc) > 0 else int(np.argmax(pots))
            if pred == lbl:
                correct += 1
            for px in img:
                fi.write(f"{int(px) & 0xFFFFFFFF:08x}\n")
            for w in words:
                fe.write(f"{w:08x}\n")
            fl.write(f"{lbl:02x}\n")
            print(f"  Vector[{k}] MNIST# {idx} true={lbl} pred={pred} spikes={sc}")

    print(f"[VECTORS OK] Exported {len(indices)} MNIST frames to {out_dir} (golden={correct}/{len(indices)})")


def load_or_download_mnist(cache_path):
    if os.path.exists(cache_path):
        return np.load(cache_path)
    os.makedirs(os.path.dirname(cache_path), exist_ok=True)
    base = "https://storage.googleapis.com/cvdf-datasets/mnist/"
    def _dl(fn, off):
        with urllib.request.urlopen(base + fn, timeout=30) as r:
            return np.frombuffer(gzip.decompress(r.read()), dtype=np.uint8, offset=off)
    X_tr = _dl("train-images-idx3-ubyte.gz", 16).reshape(-1, 784)
    y_tr = _dl("train-labels-idx1-ubyte.gz", 8)
    X_te = _dl("t10k-images-idx3-ubyte.gz", 16).reshape(-1, 784)
    y_te = _dl("t10k-labels-idx1-ubyte.gz", 8)
    np.savez(cache_path, X_train=X_tr, y_train=y_tr, X_test=X_te, y_test=y_te)
    return {"X_train": X_tr, "y_train": y_tr, "X_test": X_te, "y_test": y_te}


def train_qat_and_export(mnist_cache, epochs=15, T=8, batch_size=512, lr=0.008, seed=42):
    d = load_or_download_mnist(mnist_cache)
    X_tr, y_tr, X_te, y_te = d["X_train"], d["y_train"], d["X_test"], d["y_test"]
    rng = np.random.default_rng(seed)
    W_fp = rng.normal(0.0, 0.05, size=(10, 784)).astype(np.float32)
    m, v = np.zeros_like(W_fp), np.zeros_like(W_fp)
    X_prob = X_tr.astype(np.float32) / 255.0
    max_w = 127.0 / THRESHOLD_INT
    step = 0
    best_W_int = None

    for ep in range(1, epochs + 1):
        perm = rng.permutation(len(X_tr))
        cur_lr = lr * 0.5 * (1.0 + np.cos(np.pi * (ep - 1) / epochs))
        for b in range(len(X_tr) // batch_size):
            idx = perm[b * batch_size : (b + 1) * batch_size]
            xb, yb = X_prob[idx], y_tr[idx]
            B = xb.shape[0]
            W_int = np.round(np.clip(W_fp, -max_w, max_w) * THRESHOLD_INT)
            W_q = (W_int / THRESHOLD_INT).astype(np.float32)

            V = np.zeros((B, 10), dtype=np.float32)
            U_list, X_list = [], []
            spike_counts = np.zeros((B, 10), dtype=np.float32)
            for _ in range(T):
                xs = (rng.random(size=(B, 784), dtype=np.float32) < xb).astype(np.float32)
                X_list.append(xs)
                V_pre = np.float32(BETA_DECAY) * V + (xs @ W_q.T)
                U_list.append(V_pre)
                s = (V_pre >= 1.0).astype(np.float32)
                V = V_pre - s
                spike_counts += s

            logits = (spike_counts + 0.15 * np.maximum(V, 0.0)) * 1.5
            logits -= logits.max(axis=1, keepdims=True)
            exp_l = np.exp(logits)
            probs = exp_l / exp_l.sum(axis=1, keepdims=True)
            d_logits = probs
            d_logits[np.arange(B), yb] -= 1.0
            d_logits *= (1.5 / B)

            dW = np.zeros_like(W_q)
            dV_next = d_logits * np.where(V > 0.0, 0.15, 0.0)
            for t in reversed(range(T)):
                sg = 4.0 / ((1.0 + 4.0 * np.abs(U_list[t] - 1.0)) ** 2)
                dU = dV_next + d_logits * sg
                dW += dU.T @ X_list[t]
                dV_next = np.float32(BETA_DECAY) * dU

            grad = dW * (np.abs(W_fp) <= max_w) + 1e-4 * W_fp
            step += 1
            m = 0.9 * m + 0.1 * grad
            v = 0.999 * v + 0.001 * (grad * grad)
            m_h = m / (1.0 - 0.9 ** step)
            v_h = v / (1.0 - 0.999 ** step)
            W_fp -= cur_lr * m_h / (np.sqrt(v_h) + 1e-8)

        print(f"Epoch {ep:2d}/{epochs} complete.", flush=True)

    best_W_int = np.clip(np.round(W_fp * THRESHOLD_INT), -127, 127).astype(np.int64)
    export_all_weights(best_W_int)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--verify-only", action="store_true")
    p.add_argument("--from-npz", type=str, default=None)
    p.add_argument("--retrain-qat", action="store_true")
    p.add_argument("--mnist-cache", type=str, default=os.path.join(REPO_ROOT, "mnist_cache", "mnist.npz"))
    p.add_argument("--gen-vectors", type=str, default=None)
    p.add_argument("--num-images", type=int, default=5)
    args = p.parse_args()

    if args.from_npz:
        d = np.load(args.from_npz)
        W_int = d["W128"]
        export_all_weights(W_int)
        verify_sync()
    elif args.retrain_qat:
        train_qat_and_export(args.mnist_cache)
        verify_sync()
    elif args.gen_vectors:
        verify_sync()
        generate_vectors(args.gen_vectors, args.mnist_cache, args.num_images)
    else:
        verify_sync()


if __name__ == "__main__":
    main()
