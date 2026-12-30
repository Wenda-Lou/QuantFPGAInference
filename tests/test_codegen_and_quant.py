"""Unit tests for Phase 1: synthetic training, fixed-point quantization, Oracle, and SV codegen."""

from __future__ import annotations

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "python"))

from compile_xgb_to_sv import generate_ridge_params_svh, generate_xgb_forest_sv  # noqa: E402
from quantize_and_oracle import (  # noqa: E402
    FixedPointOracle,
    INT16_MAX,
    INT16_MIN,
    audit_quantization,
    quantize_model_bundle,
    sat16,
)
from train_synthetic_model import train_and_export  # noqa: E402


def test_sat16_bounds() -> None:
    assert sat16(0) == (0, 0)
    assert sat16(INT16_MAX) == (INT16_MAX, 0)
    assert sat16(INT16_MIN) == (INT16_MIN, 0)
    assert sat16(INT16_MAX + 1) == (INT16_MAX, 1)
    assert sat16(INT16_MIN - 1) == (INT16_MIN, 1)


def test_end_to_end_gate_g1_and_codegen(tmp_path: Path) -> None:
    bundle = train_and_export(tmp_path, n_trees=32, max_depth=3, n_train=6000, n_val=2000, seed=7)
    qmodel = quantize_model_bundle(bundle)

    import numpy as np

    val = np.load(tmp_path / "val_dataset.npz")
    report = audit_quantization(bundle, qmodel, val["X_val"], val["y_val"])
    assert report["gate_g1_passed"], f"Gate G1 failed: {report}"
    assert report["blend"]["spearman_float_vs_fixed"] > 0.998
    assert report["blend"]["ic_retention"] > 0.995

    svh = generate_ridge_params_svh(qmodel)
    sv = generate_xgb_forest_sv(qmodel)
    assert "DEFAULT_RIDGE_WEIGHTS" in svh
    assert "module xgb_forest" in sv
    assert "leaf_comb[31]" in sv


def test_ema_cold_start_and_shift_add() -> None:
    qmodel = {
        "num_features": 19,
        "ridge": {"weights_q15": [0] * 19, "bias_q12": 0},
        "xgb": {
            "n_trees": 2,
            "max_depth": 3,
            "base_score_q12": 0,
            "trees": [
                {"features": [0] * 7, "thresholds_q15": [0] * 7, "leaves_q12": [0] * 8},
                {"features": [0] * 7, "thresholds_q15": [0] * 7, "leaves_q12": [0] * 8},
            ],
        },
        "blend": {"alpha_q15": 16384},
        "ema": {"shift_k": 2},
    }
    oracle = FixedPointOracle(qmodel)
    # First observation for symbol 5: cold start -> exact passthrough
    y0, s0 = oracle.eval_ema(1000, symbol_id=5, ema_enable=True, ema_k=2)
    assert (y0, s0) == (1000, 0)
    # Second observation for symbol 5: diff = 2000 - 1000 = 1000, delta = 1000 >> 2 = 250 -> 1250
    y1, s1 = oracle.eval_ema(2000, symbol_id=5, ema_enable=True, ema_k=2)
    assert (y1, s1) == (1250, 0)
    # Negative diff arithmetic right shift check: diff = 1249 - 1250 = -1, (-1 >> 2) == -1 -> 1249
    y2, s2 = oracle.eval_ema(1249, symbol_id=5, ema_enable=True, ema_k=2)
    assert (y2, s2) == (1249, 0)
    # Independent symbol 6 still cold starts cleanly
    y_other, _ = oracle.eval_ema(-500, symbol_id=6, ema_enable=True, ema_k=2)
    assert y_other == -500
