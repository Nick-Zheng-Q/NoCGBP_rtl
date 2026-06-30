#!/usr/bin/env python3
"""Validate a synthetic_1d_v1 dataset.

Checks:
  - graph counts match the preset metadata
  - mean(abs(initial - ground_truth)) matches the requested starting MAE
  - pairwise measurements are consistent with a 1D anchored reconstruction
  - reconstructed MAE is at or below the convergence threshold

This does not simulate RTL.  It validates that the generated dataset has the
intended start error and a well-defined 1D target solution.
"""

from __future__ import annotations

import argparse
import json
from collections import deque
from pathlib import Path


def mean_abs(values: list[float]) -> float:
    return sum(abs(v) for v in values) / len(values) if values else 0.0


def validate(path: Path, tol: float) -> dict:
    data = json.loads(path.read_text(encoding="utf-8"))
    if data.get("schema_version") != "synthetic_1d_v1":
        raise ValueError(f"unsupported schema_version: {data.get('schema_version')}")

    graph = data["graph"]
    variables = data["variables"]
    factors = data["factors"]
    anchors = data.get("anchors", [])
    gen = data["generation"]

    n_vars = graph["variable_count"]
    n_factors = graph["factor_count"]
    expected_factors = graph["expected_factor_count"]
    if len(variables) != n_vars:
        raise ValueError(f"variable count mismatch: json={len(variables)} graph={n_vars}")
    if len(factors) != n_factors or n_factors != expected_factors:
        raise ValueError(
            f"factor count mismatch: json={len(factors)} graph={n_factors} expected={expected_factors}"
        )
    if not anchors:
        raise ValueError("dataset has no anchor")

    gt = [float(v["ground_truth"]) for v in variables]
    init = [float(v["initial"]) for v in variables]
    initial_mae = mean_abs([a - b for a, b in zip(init, gt)])
    target_initial = float(gen["initial_displacement_mae_target"])
    if abs(initial_mae - target_initial) > tol:
        raise ValueError(f"initial MAE mismatch: got {initial_mae}, target {target_initial}")

    adj: list[list[tuple[int, float]]] = [[] for _ in range(n_vars)]
    for f in factors:
        if f.get("type") != "pairwise_difference_1d":
            raise ValueError(f"unsupported factor type: {f.get('type')}")
        src, dst = [int(x) for x in f["vars"]]
        meas = float(f["measurement"])
        # x_dst - x_src = meas
        adj[src].append((dst, meas))
        adj[dst].append((src, -meas))

    anchor = anchors[0]
    anchor_var = int(anchor["var"])
    recon: list[float | None] = [None] * n_vars
    recon[anchor_var] = float(anchor["measurement"])
    q: deque[int] = deque([anchor_var])
    while q:
        u = q.popleft()
        assert recon[u] is not None
        for v, delta in adj[u]:
            val = recon[u] + delta
            if recon[v] is None:
                recon[v] = val
                q.append(v)
            elif abs(recon[v] - val) > tol:
                raise ValueError(
                    f"inconsistent measurement around edge {u}->{v}: {recon[v]} vs {val}"
                )

    missing = [i for i, x in enumerate(recon) if x is None]
    if missing:
        raise ValueError(f"graph is disconnected from anchor; first missing nodes: {missing[:8]}")

    recon_f = [float(x) for x in recon]
    for anchor in anchors:
        av = int(anchor["var"])
        ameas = float(anchor["measurement"])
        if abs(recon_f[av] - ameas) > tol:
            raise ValueError(
                f"anchor measurement mismatch at var {av}: reconstructed {recon_f[av]} vs anchor {ameas}"
            )
    recon_mae = mean_abs([a - b for a, b in zip(recon_f, gt)])
    threshold = float(gen["convergence_mae_threshold"])
    if recon_mae > threshold + tol:
        raise ValueError(f"reconstructed MAE {recon_mae} exceeds threshold {threshold}")

    return {
        "path": str(path),
        "workload": data["workload"],
        "variables": n_vars,
        "factors": n_factors,
        "initial_mae": initial_mae,
        "target_initial_mae": target_initial,
        "reconstructed_mae": recon_mae,
        "convergence_threshold": threshold,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("dataset", type=Path)
    ap.add_argument("--tol", type=float, default=1e-6)
    args = ap.parse_args()

    result = validate(args.dataset, args.tol)
    print(
        f"PASS {result['path']} workload={result['workload']} "
        f"V={result['variables']} F={result['factors']} "
        f"initial_MAE={result['initial_mae']:.12g} "
        f"reconstructed_MAE={result['reconstructed_mae']:.12g} "
        f"threshold={result['convergence_threshold']:.12g}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
