"""Train 100% synthetic Ridge + XGBoost (depth=3) cross-sectional scoring models.

Zero real/CRSP data is used. All 19 features are synthetic cross-sectional
percentile ranks in [-0.5, +0.5], matching the dynamic range of Q1.15 fixed-point.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any

import numpy as np
from sklearn.linear_model import Ridge
import xgboost as xgb

NUM_FEATURES = 19
FEATURE_NAMES = [
    "mom_5d",
    "mom_20d",
    "mom_60d",
    "rev_1d",
    "rev_5d",
    "vol_10d",
    "vol_60d",
    "vol_ratio",
    "liq_turnover",
    "liq_amihud",
    "beta_mkt",
    "idio_vol",
    "skew_20d",
    "hl_range",
    "oc_gap",
    "val_ep",
    "val_bp",
    "qual_roe",
    "size_logmc",
]


def generate_synthetic_cross_section(
    n_samples: int,
    seed: int = 42,
) -> tuple[np.ndarray, np.ndarray]:
    """Generate synthetic 19-D rank features in [-0.5, +0.5] and target alpha."""
    rng = np.random.default_rng(seed)
    # Cross-sectional rank features uniformly distributed in [-0.5, +0.5]
    raw = rng.normal(0.0, 1.0, size=(n_samples, NUM_FEATURES))
    # Inject mild realistic factor correlation between related groups
    raw[:, 1] = 0.6 * raw[:, 0] + 0.8 * raw[:, 1]
    raw[:, 2] = 0.5 * raw[:, 1] + 0.85 * raw[:, 2]
    raw[:, 6] = 0.7 * raw[:, 5] + 0.7 * raw[:, 6]
    raw[:, 9] = 0.5 * raw[:, 8] + 0.85 * raw[:, 9]

    # Cross-sectional rank transform into [-0.5, +0.5]
    ranks = np.empty_like(raw, dtype=np.float32)
    for col in range(NUM_FEATURES):
        order = np.argsort(raw[:, col])
        r = np.empty(n_samples, dtype=np.float64)
        r[order] = (np.arange(n_samples, dtype=np.float64) + 0.5) / n_samples - 0.5
        ranks[:, col] = r.astype(np.float32)

    # Synthetic linear + nonlinear ground-truth signal (scaled so Ridge weights fit Q1.15)
    true_w = np.array(
        [
            0.35, 0.25, 0.18, -0.30, -0.15,
            -0.22, -0.12, 0.14, 0.10, -0.16,
            -0.08, -0.20, 0.11, -0.09, 0.07,
            0.24, 0.19, 0.21, -0.13,
        ],
        dtype=np.float32,
    )
    linear_part = ranks @ true_w
    nonlinear_part = (
        0.45 * np.tanh(3.0 * ranks[:, 0] * ranks[:, 5])
        + 0.35 * ((ranks[:, 3] < -0.15) & (ranks[:, 8] > 0.10)).astype(np.float32)
        - 0.30 * ((ranks[:, 6] > 0.20) & (ranks[:, 11] > 0.15)).astype(np.float32)
        + 0.25 * (ranks[:, 15] * ranks[:, 17])
        - 0.20 * np.maximum(0.0, ranks[:, 1] - 0.2) * np.maximum(0.0, ranks[:, 13])
    ).astype(np.float32)

    noise = rng.normal(0.0, 0.35, size=n_samples).astype(np.float32)
    y = (linear_part + nonlinear_part + noise).astype(np.float32)
    return ranks, y


def _canonicalize_xgb_tree(tree_json: dict[str, Any], max_depth: int = 3) -> dict[str, Any]:
    """Expand an XGBoost JSON tree into a complete binary tree of depth `max_depth`.

    Node indices follow heap layout:
      - Internal nodes: 0 .. (2**max_depth - 2)  (0..6 for depth=3)
      - Leaf nodes:     0 .. (2**max_depth - 1)  (0..7 for depth=3)
    If XGBoost pruned a branch before `max_depth`, we emit a dummy split
    (feature=0, threshold=0.0) and duplicate the leaf value down both children.
    """
    n_internal = (1 << max_depth) - 1
    n_leaves = 1 << max_depth
    features = [0] * n_internal
    thresholds = [0.0] * n_internal
    leaves = [0.0] * n_leaves

    def walk(node: dict[str, Any], depth: int, heap_idx: int) -> None:
        if depth == max_depth:
            if "leaf" not in node:
                raise ValueError(f"Expected leaf at max_depth={max_depth}, got {node}")
            leaf_idx = heap_idx - n_internal
            leaves[leaf_idx] = float(node["leaf"])
            return

        if "leaf" in node:
            # Pruned early: broadcast this leaf to all descendant leaves
            val = float(node["leaf"])
            features[heap_idx] = 0
            thresholds[heap_idx] = 0.0
            left_child = {"leaf": val}
            right_child = {"leaf": val}
            walk(left_child, depth + 1, 2 * heap_idx + 1)
            walk(right_child, depth + 1, 2 * heap_idx + 2)
            return

        split_feat = node["split"]
        if isinstance(split_feat, str) and split_feat.startswith("f"):
            feat_idx = int(split_feat[1:])
        else:
            feat_idx = int(split_feat)
        thr = float(node["split_condition"])
        features[heap_idx] = feat_idx
        thresholds[heap_idx] = thr

        yes_id = node["yes"]
        no_id = node["no"]
        children = {c["nodeid"]: c for c in node["children"]}
        walk(children[yes_id], depth + 1, 2 * heap_idx + 1)
        walk(children[no_id], depth + 1, 2 * heap_idx + 2)

    walk(tree_json, 0, 0)
    return {
        "features": features,
        "thresholds": thresholds,
        "leaves": leaves,
    }


def _extract_base_score(booster: xgb.Booster) -> float:
    cfg = json.loads(booster.save_config())
    raw = cfg["learner"]["learner_model_param"]["base_score"]
    # XGBoost >=3.x may serialize base_score as "[1.23E-1]"
    if isinstance(raw, str):
        raw = raw.strip()
        if raw.startswith("[") and raw.endswith("]"):
            raw = raw[1:-1]
    return float(raw)


def train_and_export(
    out_dir: Path,
    n_trees: int = 32,
    max_depth: int = 3,
    n_train: int = 24000,
    n_val: int = 6000,
    seed: int = 42,
) -> dict[str, Any]:
    out_dir.mkdir(parents=True, exist_ok=True)
    X_all, y_all = generate_synthetic_cross_section(n_train + n_val, seed=seed)
    X_train, y_train = X_all[:n_train], y_all[:n_train]
    X_val, y_val = X_all[n_train:], y_all[n_train:]

    # 1. Train Ridge
    ridge = Ridge(alpha=10.0)
    ridge.fit(X_train, y_train)
    max_w = float(np.max(np.abs(ridge.coef_)))
    if max_w >= 0.999:
        raise ValueError(
            f"Ridge max |weight|={max_w:.4f} exceeds Q1.15 range [-1, 1). "
            "Increase Ridge regularization or rescale target."
        )

    # 2. Train shallow XGBoost forest
    model_xgb = xgb.XGBRegressor(
        n_estimators=n_trees,
        max_depth=max_depth,
        learning_rate=0.1,
        subsample=0.8,
        colsample_bytree=0.8,
        reg_lambda=2.0,
        objective="reg:squarederror",
        tree_method="hist",
        random_state=seed,
        n_jobs=1,
    )
    model_xgb.fit(X_train, y_train)

    booster = model_xgb.get_booster()
    base_score = _extract_base_score(booster)
    dump_strs = booster.get_dump(dump_format="json")
    trees = [_canonicalize_xgb_tree(json.loads(s), max_depth=max_depth) for s in dump_strs]

    # Sanity-check our canonicalized float tree evaluator matches XGBoost predict()
    pred_xgb = model_xgb.predict(X_val[:256])
    pred_canon = np.full(256, base_score, dtype=np.float64)
    for t in trees:
        feats = t["features"]
        thrs = t["thresholds"]
        lvs = t["leaves"]
        for i in range(256):
            idx = 0
            for _ in range(max_depth):
                if float(X_val[i, feats[idx]]) < thrs[idx]:
                    idx = 2 * idx + 1
                else:
                    idx = 2 * idx + 2
            pred_canon[i] += lvs[idx - ((1 << max_depth) - 1)]
    max_tree_diff = float(np.max(np.abs(pred_xgb - pred_canon)))
    if max_tree_diff > 1e-4:
        raise RuntimeError(f"Canonical tree extraction mismatch: max_diff={max_tree_diff}")

    bundle = {
        "schema_version": 1,
        "synthetic_data_only": True,
        "num_features": NUM_FEATURES,
        "feature_names": FEATURE_NAMES,
        "ridge": {
            "coef": [float(c) for c in ridge.coef_],
            "intercept": float(ridge.intercept_),
        },
        "xgb": {
            "n_trees": n_trees,
            "max_depth": max_depth,
            "base_score": base_score,
            "trees": trees,
        },
        "blend": {
            "alpha": 0.5,
        },
        "ema": {
            "shift_k": 2,
        },
        "train_meta": {
            "n_train": n_train,
            "n_val": n_val,
            "seed": seed,
            "max_ridge_weight": max_w,
            "canonical_tree_max_diff": max_tree_diff,
        },
    }

    bundle_path = out_dir / "model_bundle.json"
    bundle_path.write_text(json.dumps(bundle, indent=2), encoding="utf-8")
    np.savez(out_dir / "val_dataset.npz", X_val=X_val, y_val=y_val)
    model_xgb.save_model(out_dir / "xgb_model.json")

    print(
        f"[train] Exported {bundle_path} | n_trees={n_trees}, depth={max_depth}, "
        f"max|w_ridge|={max_w:.4f}, canonical_diff={max_tree_diff:.2e}"
    )
    return bundle


def main() -> None:
    parser = argparse.ArgumentParser(description="Train synthetic Ridge + XGBoost models.")
    parser.add_argument("--out-dir", type=Path, default=Path("artifacts"))
    parser.add_argument("--n-trees", type=int, default=32)
    parser.add_argument("--max-depth", type=int, default=3)
    parser.add_argument("--seed", type=int, default=42)
    args = parser.parse_args()
    train_and_export(
        out_dir=args.out_dir,
        n_trees=args.n_trees,
        max_depth=args.max_depth,
        seed=args.seed,
    )


if __name__ == "__main__":
    main()
