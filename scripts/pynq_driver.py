#!/usr/bin/env python3
"""
PYNQ-Z2 Zynq-7000 Hardware Inference Driver for neuromorphic-lif-rtl (layer.bit)

Matches rtl-on-pynq-z2/000Layer.sv (v2 packed telemetry output):
  word[7:0]   = trailing 8-timestep binary spike train
  word[15:8]  = exact 8-bit spike count across all MAX_TIMESTAMPS batches
  word[31:16] = signed 16-bit residual membrane potential (used when all neurons stay silent)
"""

import numpy as np


def decode_layer_words(raw_words):
    """Decode 10 x uint32 AXI-Stream words into (pred_class, spike_counts, residual_potentials)."""
    counts = np.zeros(10, dtype=np.int64)
    potentials = np.zeros(10, dtype=np.int64)
    for idx, word in enumerate(raw_words[:10]):
        w = int(word) & 0xFFFFFFFF
        counts[idx] = (w >> 8) & 0xFF
        pot_u16 = (w >> 16) & 0xFFFF
        potentials[idx] = pot_u16 - 0x10000 if (pot_u16 & 0x8000) else pot_u16

    if int(counts.max()) > 0:
        # Break spike-count ties deterministically using final residual potential
        best_cnt = counts.max()
        tied = np.where(counts == best_cnt)[0]
        pred = int(tied[np.argmax(potentials[tied])])
    else:
        # Silent frame fallback prevents argmax([0]*10) -> Digit 0 collapse
        pred = int(np.argmax(potentials))
    return pred, counts.tolist(), potentials.tolist()


def predict_image_pynq(dma, image_u8, timesteps=8):
    """Run one 28x28 uint8 MNIST image over AXI-DMA on PYNQ-Z2."""
    from pynq import allocate

    send_buf = allocate(shape=(784,), dtype=np.uint32)
    recv_buf = allocate(shape=(10,), dtype=np.uint32)
    try:
        send_buf[:] = np.asarray(image_u8, dtype=np.uint8).reshape(-1).astype(np.uint32)
        for ts in range(timesteps):
            if ts == timesteps - 1:
                dma.recvchannel.transfer(recv_buf)
            dma.sendchannel.transfer(send_buf)
            dma.sendchannel.wait()
        dma.recvchannel.wait()
        return decode_layer_words(recv_buf)
    finally:
        send_buf.freebuffer()
        recv_buf.freebuffer()


if __name__ == "__main__":
    # Self-test telemetry decoder offline
    sample = [((((-500 & 0xFFFF) << 16)) | (0 << 8) | 0) for _ in range(10)]
    sample[7] = ((110 & 0xFFFF) << 16) | (0 << 8) | 0  # All 0 spikes, N7 has highest potential (+110)
    pred, cnts, pots = decode_layer_words(sample)
    assert pred == 7 and pots[7] == 110
    print(f"[SELF-TEST OK] Silent tie-break decoded Digit {pred}, pot[7]={pots[7]}")
