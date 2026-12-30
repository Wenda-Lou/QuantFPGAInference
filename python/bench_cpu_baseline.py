"""Single-threaded CPU latency (p50/p95/p99/p99.9) and throughput benchmark.

Compares:
  1. Python + NumPy + XGBoost (`inplace_predict` single-sample streaming)
  2. Compiled C++ (-O3 -march=native) implementing the exact same 19-D Ridge + 32-tree
     depth-3 XGBoost + Blend + per-symbol EMA pipeline (when g++ is available)
"""

from __future__ import annotations

import argparse
import json
import shutil
import subprocess
import tempfile
import time
from pathlib import Path
from typing import Any

import numpy as np
import xgboost as xgb


def _summarize_ns(lat_ns: np.ndarray) -> dict[str, float]:
    mean_ns = float(np.mean(lat_ns))
    return {
        "p50_ns": float(np.percentile(lat_ns, 50)),
        "p95_ns": float(np.percentile(lat_ns, 95)),
        "p99_ns": float(np.percentile(lat_ns, 99)),
        "p999_ns": float(np.percentile(lat_ns, 99.9)),
        "mean_ns": mean_ns,
        "min_ns": float(np.min(lat_ns)),
        "max_ns": float(np.max(lat_ns)),
        "throughput_scores_per_sec": 1e9 / mean_ns,
    }


def bench_python_numpy_xgb(
    bundle: dict[str, Any],
    xgb_model_path: Path,
    X_val: np.ndarray,
    n_iters: int = 5000,
) -> dict[str, float]:
    w = np.array(bundle["ridge"]["coef"], dtype=np.float32)
    b = np.float32(bundle["ridge"]["intercept"])
    alpha = np.float32(bundle["blend"]["alpha"])
    one_minus_alpha = np.float32(1.0 - float(alpha))
    beta = np.float32(2.0 ** (-int(bundle["ema"]["shift_k"])))

    booster = xgb.Booster()
    booster.load_model(str(xgb_model_path))
    booster.set_param({"nthread": 1})

    ema_state = np.zeros(1024, dtype=np.float32)
    ema_init = np.zeros(1024, dtype=bool)
    n_val = X_val.shape[0]

    # Warmup
    for i in range(200):
        row = X_val[i % n_val : (i % n_val) + 1]
        _ = float(row[0] @ w) + float(b)
        _ = float(booster.inplace_predict(row)[0])

    lat_ns = np.empty(n_iters, dtype=np.float64)
    for i in range(n_iters):
        idx = i % n_val
        sym = i & 1023
        row = X_val[idx : idx + 1]
        t0 = time.perf_counter_ns()
        r_score = float(row[0] @ w) + float(b)
        x_score = float(booster.inplace_predict(row)[0])
        blended = float(alpha) * r_score + float(one_minus_alpha) * x_score
        if not ema_init[sym]:
            ema_state[sym] = blended
            ema_init[sym] = True
        else:
            ema_state[sym] = ema_state[sym] + float(beta) * (blended - ema_state[sym])
        t1 = time.perf_counter_ns()
        lat_ns[i] = t1 - t0

    return _summarize_ns(lat_ns)


def bench_cpp_o3(
    qmodel: dict[str, Any],
    X_val: np.ndarray,
    n_iters: int = 200000,
) -> dict[str, Any] | None:
    gpp = shutil.which("g++")
    if gpp is None:
        return None

    nf = int(qmodel["num_features"])
    n_trees = int(qmodel["xgb"]["n_trees"])
    w_init = ", ".join(str(int(v)) for v in qmodel["ridge"]["weights_q15"])
    b_init = int(qmodel["ridge"]["bias_q12"])
    base_init = int(qmodel["xgb"]["base_score_q12"])
    alpha_init = int(qmodel["blend"]["alpha_q15"])
    ema_k = int(qmodel["ema"]["shift_k"])

    tree_code_lines = []
    for t in qmodel["xgb"]["trees"]:
        f = t["features"]
        th = t["thresholds_q15"]
        lv = t["leaves_q12"]
        tree_code_lines.append(
            f"    acc_x += (x[{f[0]}] < {th[0]}) ? "
            f"((x[{f[1]}] < {th[1]}) ? ((x[{f[3]}] < {th[3]}) ? {lv[0]} : {lv[1]}) : ((x[{f[4]}] < {th[4]}) ? {lv[2]} : {lv[3]})) : "
            f"((x[{f[2]}] < {th[2]}) ? ((x[{f[5]}] < {th[5]}) ? {lv[4]} : {lv[5]}) : ((x[{f[6]}] < {th[6]}) ? {lv[6]} : {lv[7]}));"
        )
    trees_body = "\n".join(tree_code_lines)

    cpp_src = f"""
#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <vector>

static inline int16_t sat16(int64_t v) {{
    if (v > 32767) return 32767;
    if (v < -32768) return -32768;
    return static_cast<int16_t>(v);
}}

static const int16_t W[{nf}] = {{{w_init}}};
static int16_t ema_state[1024] = {{0}};
static bool ema_init[1024] = {{false}};

__attribute__((noinline))
int16_t infer_one(const int16_t* __restrict__ x, uint16_t sym) {{
    int64_t acc_r = 0;
    for (int i = 0; i < {nf}; ++i) acc_r += static_cast<int64_t>(x[i]) * W[i];
    int16_t r_q12 = sat16(((acc_r + (1LL << 17)) >> 18) + {b_init});

    int64_t acc_x = {base_init};
{trees_body}
    int16_t x_q12 = sat16(acc_x);

    int64_t b_acc = static_cast<int64_t>({alpha_init}) * r_q12 + static_cast<int64_t>(32768 - {alpha_init}) * x_q12;
    int16_t b_q12 = sat16((b_acc + (1LL << 14)) >> 15);

    sym &= 1023;
    int16_t y;
    if (!ema_init[sym]) {{
        y = b_q12;
        ema_init[sym] = true;
    }} else {{
        int32_t diff = static_cast<int32_t>(b_q12) - static_cast<int32_t>(ema_state[sym]);
        y = sat16(static_cast<int64_t>(ema_state[sym]) + (diff >> {ema_k}));
    }}
    ema_state[sym] = y;
    return y;
}}

int main() {{
    const int N = {n_iters};
    std::vector<int16_t> feats(1024 * {nf});
    uint32_t s = 123456789u;
    for (auto& v : feats) {{
        s = s * 1664525u + 1013904223u;
        v = static_cast<int16_t>((static_cast<int32_t>(s >> 17) - 16384));
    }}

    // Warmup
    volatile int64_t sink = 0;
    for (int i = 0; i < 10000; ++i) {{
        sink += infer_one(&feats[(i & 1023) * {nf}], i & 1023);
    }}

    // Batch throughput measurement
    auto tb0 = std::chrono::steady_clock::now();
    for (int i = 0; i < N; ++i) {{
        sink += infer_one(&feats[(i & 1023) * {nf}], i & 1023);
    }}
    auto tb1 = std::chrono::steady_clock::now();
    double batch_ns_per_sample = std::chrono::duration<double, std::nano>(tb1 - tb0).count() / N;

    // Per-sample latency distribution (grouped in blocks of 64 to beat timer granularity)
    const int B = 64;
    const int M = 20000;
    std::vector<double> samples_ns(M);
    for (int m = 0; m < M; ++m) {{
        auto t0 = std::chrono::steady_clock::now();
        for (int k = 0; k < B; ++k) {{
            int idx = (m * B + k) & 1023;
            sink += infer_one(&feats[idx * {nf}], idx);
        }}
        auto t1 = std::chrono::steady_clock::now();
        samples_ns[m] = std::chrono::duration<double, std::nano>(t1 - t0).count() / B;
    }}
    std::sort(samples_ns.begin(), samples_ns.end());
    printf("{{\\"batch_mean_ns\\": %.2f, \\"p50_ns\\": %.2f, \\"p95_ns\\": %.2f, \\"p99_ns\\": %.2f, \\"p999_ns\\": %.2f, \\"max_ns\\": %.2f, \\"throughput_scores_per_sec\\": %.1f}}\\n",
           batch_ns_per_sample,
           samples_ns[M * 50 / 100],
           samples_ns[M * 95 / 100],
           samples_ns[M * 99 / 100],
           samples_ns[M * 999 / 1000],
           samples_ns[M - 1],
           1e9 / batch_ns_per_sample);
    return (sink == 12345678912345LL) ? 1 : 0;
}}
"""
    with tempfile.TemporaryDirectory() as td:
        src_p = Path(td) / "bench.cpp"
        exe_p = Path(td) / "bench.exe"
        src_p.write_text(cpp_src, encoding="utf-8")
        subprocess.run(
            [gpp, "-O3", "-march=native", str(src_p), "-o", str(exe_p)],
            check=True,
        )
        out = subprocess.check_output([str(exe_p)], text=True).strip()
        return json.loads(out)


def main() -> None:
    parser = argparse.ArgumentParser(description="Benchmark single-threaded CPU inference.")
    parser.add_argument("--artifacts-dir", type=Path, default=Path("artifacts"))
    parser.add_argument("--n-iters", type=int, default=5000)
    args = parser.parse_args()

    bundle = json.loads((args.artifacts_dir / "model_bundle.json").read_text(encoding="utf-8"))
    qmodel = json.loads((args.artifacts_dir / "quantized_model.json").read_text(encoding="utf-8"))
    X_val = np.load(args.artifacts_dir / "val_dataset.npz")["X_val"]

    py_res = bench_python_numpy_xgb(
        bundle, args.artifacts_dir / "xgb_model.json", X_val, n_iters=args.n_iters
    )
    cpp_res = bench_cpp_o3(qmodel, X_val)

    results = {
        "python_numpy_xgb_1thread": py_res,
        "cpp_o3_fixedpoint_1thread": cpp_res,
    }
    out_path = args.artifacts_dir / "cpu_benchmark.json"
    out_path.write_text(json.dumps(results, indent=2), encoding="utf-8")
    print(json.dumps(results, indent=2))


if __name__ == "__main__":
    main()
