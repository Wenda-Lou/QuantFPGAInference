"""Fixed-point quantization, accuracy audit, and bit-exact integer Oracle.

Fixed-point conventions (identical to SystemVerilog RTL):
  - Input features x[0..18]: signed Q1.15 (int16, scale = 2**15 = 32768)
  - Ridge weights  w[0..18]: signed Q1.15 (int16, scale = 2**15 = 32768)
  - Ridge bias     b:        signed Q4.12 (int16, scale = 2**12 = 4096)
  - XGB thresholds thr:      signed Q1.15 (int16, scale = 2**15 = 32768), branch left iff x < thr
  - XGB leaves & base_score: signed Q4.12 (int16, scale = 2**12 = 4096)
  - Blend alpha:             unsigned Q1.15 (uint16 in [0, 32768], 1-alpha = 32768 - alpha)
  - Blended & EMA outputs:   signed Q4.12 (int16, scale = 2**12 = 4096)
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any

import numpy as np
from scipy.stats import pearsonr, spearmanr

Q15_SCALE = 1 << 15  # 32768
Q12_SCALE = 1 << 12  # 4096
INT16_MIN = -(1 << 15)  # -32768
INT16_MAX = (1 << 15) - 1  # 32767


def sat16(val: int) -> tuple[int, int]:
    """Saturate arbitrary-precision signed int to int16, returning (clamped, sat_flag)."""
    if val > INT16_MAX:
        return INT16_MAX, 1
    if val < INT16_MIN:
        return INT16_MIN, 1
    return int(val), 0


def float_to_q15(x: float) -> int:
    q, _ = sat16(int(round(float(x) * Q15_SCALE)))
    return q


def float_to_q12(x: float) -> int:
    q, _ = sat16(int(round(float(x) * Q12_SCALE)))
    return q


def float_array_to_q15(arr: np.ndarray) -> np.ndarray:
    scaled = np.rint(arr.astype(np.float64) * Q15_SCALE)
    return np.clip(scaled, INT16_MIN, INT16_MAX).astype(np.int16)


def quantize_model_bundle(bundle: dict[str, Any]) -> dict[str, Any]:
    """Convert float32 model bundle into fixed-point integer parameters."""
    ridge_w_q15 = [float_to_q15(w) for w in bundle["ridge"]["coef"]]
    ridge_b_q12 = float_to_q12(bundle["ridge"]["intercept"])

    xgb_trees_q = []
    for t in bundle["xgb"]["trees"]:
        xgb_trees_q.append(
            {
                "features": [int(f) for f in t["features"]],
                "thresholds_q15": [float_to_q15(th) for th in t["thresholds"]],
                "leaves_q12": [float_to_q12(lv) for lv in t["leaves"]],
            }
        )

    xgb_base_q12 = float_to_q12(bundle["xgb"]["base_score"])
    alpha_q15 = int(round(float(bundle["blend"]["alpha"]) * Q15_SCALE))
    alpha_q15 = max(0, min(Q15_SCALE, alpha_q15))
    ema_shift_k = int(bundle["ema"]["shift_k"])

    return {
        "schema_version": 1,
        "num_features": int(bundle["num_features"]),
        "ridge": {
            "weights_q15": ridge_w_q15,
            "bias_q12": ridge_b_q12,
        },
        "xgb": {
            "n_trees": int(bundle["xgb"]["n_trees"]),
            "max_depth": int(bundle["xgb"]["max_depth"]),
            "base_score_q12": xgb_base_q12,
            "trees": xgb_trees_q,
        },
        "blend": {
            "alpha_q15": alpha_q15,
        },
        "ema": {
            "shift_k": ema_shift_k,
        },
    }


class FixedPointOracle:
    """Bit-exact integer reference model matching the SystemVerilog RTL 1:1."""

    def __init__(self, qmodel: dict[str, Any], num_symbols: int = 1024) -> None:
        self.num_features = int(qmodel["num_features"])
        self.ridge_w = [int(w) for w in qmodel["ridge"]["weights_q15"]]
        self.ridge_b = int(qmodel["ridge"]["bias_q12"])
        self.xgb_n_trees = int(qmodel["xgb"]["n_trees"])
        self.xgb_max_depth = int(qmodel["xgb"]["max_depth"])
        self.xgb_base_q12 = int(qmodel["xgb"]["base_score_q12"])
        self.xgb_trees = qmodel["xgb"]["trees"]
        self.alpha_q15 = int(qmodel["blend"]["alpha_q15"])
        self.ema_shift_k = int(qmodel["ema"]["shift_k"])
        self.num_symbols = num_symbols
        self.reset_ema()

    def reset_ema(self) -> None:
        self.ema_state = [0] * self.num_symbols
        self.ema_init = [False] * self.num_symbols

    def eval_ridge(self, x_q15: list[int]) -> tuple[int, int]:
        # Product is Q2.30 (int32), exact sum in 37-bit signed int
        acc = 0
        for i in range(self.num_features):
            acc += int(x_q15[i]) * self.ridge_w[i]
        # Round-to-nearest-half-up from Q2.30 to Q4.12: (acc + 2^17) >>> 18
        dot_q12 = (acc + (1 << 17)) >> 18
        total = dot_q12 + self.ridge_b
        return sat16(total)

    def eval_xgb(self, x_q15: list[int]) -> tuple[int, int]:
        n_internal = (1 << self.xgb_max_depth) - 1
        acc = self.xgb_base_q12
        for t in self.xgb_trees:
            feats = t["features"]
            thrs = t["thresholds_q15"]
            lvs = t["leaves_q12"]
            idx = 0
            for _ in range(self.xgb_max_depth):
                if int(x_q15[feats[idx]]) < thrs[idx]:
                    idx = 2 * idx + 1
                else:
                    idx = 2 * idx + 2
            acc += lvs[idx - n_internal]
        return sat16(acc)

    def eval_blend(
        self,
        ridge_q12: int,
        xgb_q12: int,
        ridge_sat: int,
        xgb_sat: int,
        alpha_q15: int | None = None,
    ) -> tuple[int, int]:
        a = self.alpha_q15 if alpha_q15 is None else int(alpha_q15)
        one_minus_a = Q15_SCALE - a
        # Q5.27 -> round-half-up to Q4.12: (acc + 2^14) >>> 15
        acc = a * int(ridge_q12) + one_minus_a * int(xgb_q12)
        shifted = (acc + (1 << 14)) >> 15
        val, b_sat = sat16(shifted)
        return val, (ridge_sat | xgb_sat | b_sat)

    def eval_ema(
        self,
        x_q12: int,
        symbol_id: int,
        ema_enable: bool = True,
        ema_k: int | None = None,
    ) -> tuple[int, int]:
        sym = int(symbol_id) & (self.num_symbols - 1)
        k = self.ema_shift_k if ema_k is None else int(ema_k)
        if (not ema_enable) or k == 0:
            self.ema_state[sym] = int(x_q12)
            self.ema_init[sym] = True
            return int(x_q12), 0

        if not self.ema_init[sym]:
            y_next = int(x_q12)
            sat = 0
        else:
            y_prev = self.ema_state[sym]
            diff = int(x_q12) - y_prev
            # Python >> on signed int is arithmetic right shift (floor division by 2**k),
            # identical to SystemVerilog signed >>> k!
            delta = diff >> k
            y_next, sat = sat16(y_prev + delta)

        self.ema_state[sym] = y_next
        self.ema_init[sym] = True
        return y_next, sat

    def step(
        self,
        x_q15: list[int],
        symbol_id: int = 0,
        alpha_q15: int | None = None,
        ema_enable: bool = True,
        ema_k: int | None = None,
    ) -> dict[str, int]:
        r_val, r_sat = self.eval_ridge(x_q15)
        x_val, x_sat = self.eval_xgb(x_q15)
        b_val, b_sat = self.eval_blend(r_val, x_val, r_sat, x_sat, alpha_q15)
        e_val, e_sat = self.eval_ema(b_val, symbol_id, ema_enable=ema_enable, ema_k=ema_k)
        return {
            "ridge_q12": r_val,
            "xgb_q12": x_val,
            "blend_q12": b_val,
            "score_q12": e_val,
            "sat_flag": b_sat | e_sat,
        }


def _eval_float_bundle(bundle: dict[str, Any], X: np.ndarray) -> dict[str, np.ndarray]:
    w = np.array(bundle["ridge"]["coef"], dtype=np.float64)
    b = float(bundle["ridge"]["intercept"])
    ridge_f = X.astype(np.float64) @ w + b

    max_depth = int(bundle["xgb"]["max_depth"])
    n_internal = (1 << max_depth) - 1
    xgb_f = np.full(X.shape[0], float(bundle["xgb"]["base_score"]), dtype=np.float64)
    for t in bundle["xgb"]["trees"]:
        feats = t["features"]
        thrs = t["thresholds"]
        lvs = t["leaves"]
        for i in range(X.shape[0]):
            idx = 0
            for _ in range(max_depth):
                if float(X[i, feats[idx]]) < thrs[idx]:
                    idx = 2 * idx + 1
                else:
                    idx = 2 * idx + 2
            xgb_f[i] += lvs[idx - n_internal]

    alpha = float(bundle["blend"]["alpha"])
    blend_f = alpha * ridge_f + (1.0 - alpha) * xgb_f
    return {"ridge": ridge_f, "xgb": xgb_f, "blend": blend_f}


def audit_quantization(
    bundle: dict[str, Any],
    qmodel: dict[str, Any],
    X_val: np.ndarray,
    y_val: np.ndarray,
) -> dict[str, Any]:
    float_out = _eval_float_bundle(bundle, X_val)
    oracle = FixedPointOracle(qmodel)
    X_q15 = float_array_to_q15(X_val)

    n = X_val.shape[0]
    r_q = np.empty(n, dtype=np.float64)
    x_q = np.empty(n, dtype=np.float64)
    b_q = np.empty(n, dtype=np.float64)
    sat_count = 0

    for i in range(n):
        row = X_q15[i].tolist()
        res = oracle.step(row, symbol_id=0, ema_enable=False)
        r_q[i] = res["ridge_q12"] / Q12_SCALE
        x_q[i] = res["xgb_q12"] / Q12_SCALE
        b_q[i] = res["blend_q12"] / Q12_SCALE
        sat_count += res["sat_flag"]

    def metrics(f_arr: np.ndarray, q_arr: np.ndarray) -> dict[str, float]:
        err = np.abs(f_arr - q_arr)
        sp_fq = float(spearmanr(f_arr, q_arr).statistic)
        pe_fq = float(pearsonr(f_arr, q_arr).statistic)
        ic_float = float(spearmanr(f_arr, y_val).statistic)
        ic_fixed = float(spearmanr(q_arr, y_val).statistic)
        ic_ret = (ic_fixed / ic_float) if abs(ic_float) > 1e-12 else 1.0
        return {
            "spearman_float_vs_fixed": sp_fq,
            "pearson_float_vs_fixed": pe_fq,
            "ic_float": ic_float,
            "ic_fixed": ic_fixed,
            "ic_retention": ic_ret,
            "mae": float(np.mean(err)),
            "rmse": float(np.sqrt(np.mean(err**2))),
            "max_abs_err": float(np.max(err)),
            "max_lsb_err_q4_12": float(np.max(err) * Q12_SCALE),
        }

    report = {
        "n_val": int(n),
        "n_trees": int(qmodel["xgb"]["n_trees"]),
        "saturation_count": int(sat_count),
        "ridge": metrics(float_out["ridge"], r_q),
        "xgb": metrics(float_out["xgb"], x_q),
        "blend": metrics(float_out["blend"], b_q),
    }
    report["gate_g1_passed"] = (
        report["blend"]["spearman_float_vs_fixed"] > 0.998
        and report["blend"]["ic_retention"] > 0.995
    )
    return report


def run_quantize_and_audit(artifacts_dir: Path) -> tuple[dict[str, Any], dict[str, Any]]:
    bundle = json.loads((artifacts_dir / "model_bundle.json").read_text(encoding="utf-8"))
    val_npz = np.load(artifacts_dir / "val_dataset.npz")
    X_val = val_npz["X_val"]
    y_val = val_npz["y_val"]

    qmodel = quantize_model_bundle(bundle)
    report = audit_quantization(bundle, qmodel, X_val, y_val)

    (artifacts_dir / "quantized_model.json").write_text(
        json.dumps(qmodel, indent=2), encoding="utf-8"
    )
    (artifacts_dir / "quant_audit.json").write_text(
        json.dumps(report, indent=2), encoding="utf-8"
    )

    b = report["blend"]
    print(
        f"[quant] Gate G1={'PASS' if report['gate_g1_passed'] else 'FAIL'} | "
        f"Blend Spearman={b['spearman_float_vs_fixed']:.6f}, "
        f"IC_ret={b['ic_retention']*100:.3f}%, "
        f"MAE={b['mae']:.6f}, MaxErr={b['max_lsb_err_q4_12']:.2f} LSB, "
        f"Sat={report['saturation_count']}/{report['n_val']}"
    )
    return qmodel, report


def main() -> None:
    parser = argparse.ArgumentParser(description="Quantize model and run Gate G1 audit.")
    parser.add_argument("--artifacts-dir", type=Path, default=Path("artifacts"))
    args = parser.parse_args()
    _, report = run_quantize_and_audit(args.artifacts_dir)
    if not report["gate_g1_passed"]:
        raise SystemExit("Gate G1 failed!")


if __name__ == "__main__":
    main()
