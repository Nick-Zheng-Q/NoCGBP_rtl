#!/usr/bin/env python3
"""Generate 1D synthetic GBP datasets with normalized initial displacement MAE.

Presets:
  line10:      10 variables, 9 pairwise factors
  line100:     100 variables, 99 pairwise factors
  line1000:    1000 variables, 999 pairwise factors
  lattice4x4:  4x4 variables = 16, horizontal+vertical factors = 24
  lattice10x10: 10x10 variables = 100, horizontal+vertical factors = 180
  lattice1000: 31x32 variables = 992, horizontal+vertical factors = 1921

The pairwise factor model is scalar:
  x_j - x_i = measurement_ij
where measurement_ij is derived from the ground-truth scalar states.

The initial state is generated from a deterministic random perturbation and then
scaled so mean(abs(initial_x - ground_truth_x)) equals --initial-mae exactly up
to floating-point rounding.
"""

from __future__ import annotations

import argparse
import json
import math
import random
from pathlib import Path
from typing import Iterable


def make_line_edges(n: int) -> list[tuple[int, int]]:
    return [(i, i + 1) for i in range(n - 1)]


def make_lattice_edges(rows: int, cols: int) -> list[tuple[int, int]]:
    def node(r: int, c: int) -> int:
        return r * cols + c

    edges: list[tuple[int, int]] = []
    for r in range(rows):
        for c in range(cols - 1):
            edges.append((node(r, c), node(r, c + 1)))
    for r in range(rows - 1):
        for c in range(cols):
            edges.append((node(r, c), node(r + 1, c)))
    return edges


def mean_abs(values: Iterable[float]) -> float:
    vals = list(values)
    if not vals:
        return 0.0
    return sum(abs(v) for v in vals) / len(vals)


def scaled_initial_state(gt: list[float], seed: int, target_mae: float) -> tuple[list[float], float]:
    rng = random.Random(seed)
    perturb = [rng.gauss(0.0, 1.0) for _ in gt]
    current = mean_abs(perturb)
    if current == 0.0:
        raise RuntimeError("random perturbation has zero MAE")
    scale = target_mae / current
    init = [x + scale * d for x, d in zip(gt, perturb)]
    actual = mean_abs((a - b) for a, b in zip(init, gt))
    return init, actual


def build_dataset(
    *,
    kind: str,
    seed: int,
    initial_mae: float,
    convergence_mae: float,
    spacing: float,
    anchor_std: float,
    pairwise_std: float,
    anchor_mode: str,
    anchor_stride: int,
    line_nodes: int | None = None,
    rows: int | None = None,
    cols: int | None = None,
) -> dict:
    if kind == "line":
        if line_nodes is None:
            raise ValueError("line_nodes is required for line")
        n_vars = line_nodes
        gt = [spacing * i for i in range(n_vars)]
        edges = make_line_edges(n_vars)
        graph = {"type": "synthetic_line", "line_nodes": line_nodes}
        expected_factors = n_vars - 1
    elif kind == "lattice":
        if rows is None or cols is None:
            raise ValueError("rows and cols are required for lattice")
        n_vars = rows * cols
        # One-dimensional variable for now.  Use row-major scalar coordinate so
        # horizontal and vertical pairwise measurements are both deterministic.
        gt = [spacing * i for i in range(n_vars)]
        edges = make_lattice_edges(rows, cols)
        graph = {"type": "synthetic_lattice", "rows": rows, "cols": cols}
        expected_factors = rows * (cols - 1) + (rows - 1) * cols
    else:
        raise ValueError(f"unsupported kind: {kind}")

    initial, actual_initial_mae = scaled_initial_state(gt, seed, initial_mae)

    variables = [
        {
            "id": i,
            "dof": 1,
            "ground_truth": gt[i],
            "initial": initial[i],
        }
        for i in range(n_vars)
    ]

    pairwise_precision = 1.0 / (pairwise_std * pairwise_std)
    factors = []
    for fid, (src, dst) in enumerate(edges):
        factors.append(
            {
                "id": fid,
                "type": "pairwise_difference_1d",
                "vars": [src, dst],
                "measurement": gt[dst] - gt[src],
                "std": pairwise_std,
                "precision": pairwise_precision,
            }
        )

    anchor_precision = 1.0 / (anchor_std * anchor_std)
    if anchor_mode == "first":
        anchor_vars = [0]
    elif anchor_mode == "endpoints":
        anchor_vars = [0, n_vars - 1] if n_vars > 1 else [0]
    elif anchor_mode == "all":
        anchor_vars = list(range(n_vars))
    elif anchor_mode == "stride":
        if anchor_stride <= 0:
            raise ValueError("anchor_stride must be positive for anchor_mode=stride")
        anchor_vars = list(range(0, n_vars, anchor_stride))
        if (n_vars - 1) not in anchor_vars:
            anchor_vars.append(n_vars - 1)
    else:
        raise ValueError(f"unsupported anchor_mode: {anchor_mode}")

    anchors = [
        {
            "var": v,
            "measurement": gt[v],
            "std": anchor_std,
            "precision": anchor_precision,
        }
        for v in sorted(set(anchor_vars))
    ]

    dataset = {
        "schema_version": "synthetic_1d_v1",
        "workload": graph["type"],
        "graph": {
            **graph,
            "variable_count": n_vars,
            "factor_count": len(factors),
            "expected_factor_count": expected_factors,
            "spacing": spacing,
        },
        "generation": {
            "seed": seed,
            "initial_displacement_mae_target": initial_mae,
            "initial_displacement_mae_actual": actual_initial_mae,
            "convergence_mae_threshold": convergence_mae,
            "mae_definition": "mean(abs(initial - ground_truth)) over 1D variables",
            "anchor_std": anchor_std,
            "anchor_mode": anchor_mode,
            "anchor_stride": anchor_stride,
            "pairwise_std": pairwise_std,
        },
        "variables": variables,
        "factors": factors,
        "anchors": anchors,
    }

    if len(factors) != expected_factors:
        raise RuntimeError(f"factor count mismatch: got {len(factors)}, expected {expected_factors}")
    return dataset


def preset_args(name: str) -> dict:
    if name == "line10":
        return {"kind": "line", "line_nodes": 10}
    if name == "line100":
        return {"kind": "line", "line_nodes": 100}
    if name == "line1000":
        return {"kind": "line", "line_nodes": 1000}
    if name == "lattice4x4":
        return {"kind": "lattice", "rows": 4, "cols": 4}
    if name == "lattice10x10":
        return {"kind": "lattice", "rows": 10, "cols": 10}
    if name == "lattice1000":
        return {"kind": "lattice", "rows": 31, "cols": 32}
    raise ValueError(f"unknown preset: {name}")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument(
        "--preset",
        choices=("line10", "line100", "line1000", "lattice4x4", "lattice10x10", "lattice1000"),
        help="named dataset preset",
    )
    ap.add_argument("--kind", choices=("line", "lattice"), help="manual dataset kind")
    ap.add_argument("--line-nodes", type=int, help="number of line variables")
    ap.add_argument("--rows", type=int, help="lattice rows")
    ap.add_argument("--cols", type=int, help="lattice cols")
    ap.add_argument("--seed", type=int, default=12345)
    ap.add_argument("--initial-mae", type=float, default=10.0)
    ap.add_argument("--convergence-mae", type=float, default=1e-5)
    ap.add_argument("--spacing", type=float, default=1.0)
    ap.add_argument("--anchor-std", type=float, default=1e-3)
    ap.add_argument("--anchor-mode", choices=("first", "endpoints", "stride", "all"), default="first")
    ap.add_argument("--anchor-stride", type=int, default=64)
    ap.add_argument("--pairwise-std", type=float, default=1.0)
    ap.add_argument("--output", required=True, type=Path)
    args = ap.parse_args()

    params = {}
    if args.preset:
        params.update(preset_args(args.preset))
    else:
        if not args.kind:
            ap.error("either --preset or --kind is required")
        params.update({"kind": args.kind})
        if args.kind == "line":
            params["line_nodes"] = args.line_nodes
        else:
            params["rows"] = args.rows
            params["cols"] = args.cols

    dataset = build_dataset(
        **params,
        seed=args.seed,
        initial_mae=args.initial_mae,
        convergence_mae=args.convergence_mae,
        spacing=args.spacing,
        anchor_std=args.anchor_std,
        pairwise_std=args.pairwise_std,
        anchor_mode=args.anchor_mode,
        anchor_stride=args.anchor_stride,
    )

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(dataset, indent=2), encoding="utf-8")

    graph = dataset["graph"]
    gen = dataset["generation"]
    print(
        f"wrote {args.output} workload={dataset['workload']} "
        f"V={graph['variable_count']} F={graph['factor_count']} "
        f"anchors={len(dataset['anchors'])} "
        f"initial_MAE={gen['initial_displacement_mae_actual']:.12g} "
        f"target={gen['initial_displacement_mae_target']:.12g} "
        f"threshold={gen['convergence_mae_threshold']:.12g}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
