"""Reference primitives for the first BA observation RTL frontend.

This mirrors ``src/gbp/reprojection_utils.cpp`` and the Huber/canonical
construction in ``FactorNode``.  It deliberately uses FP64: RTL tests may
apply an FP32 tolerance at their registered stage boundaries.
"""

from __future__ import annotations

import math

import numpy as np


def skew(vector: np.ndarray) -> np.ndarray:
    x, y, z = np.asarray(vector, dtype=np.float64)
    return np.array(((0.0, -z, y), (z, 0.0, -x), (-y, x, 0.0)), dtype=np.float64)


def so3_exp(rotation: np.ndarray) -> np.ndarray:
    rotation = np.asarray(rotation, dtype=np.float64)
    theta = float(np.linalg.norm(rotation))
    if theta < 1.0e-8:
        return np.eye(3, dtype=np.float64)
    rotation_hat = skew(rotation)
    return (
        np.eye(3, dtype=np.float64)
        + (math.sin(theta) / theta) * rotation_hat
        + ((1.0 - math.cos(theta)) / (theta * theta)) * (rotation_hat @ rotation_hat)
    )


def drotation_times_point(rotation: np.ndarray, point: np.ndarray) -> np.ndarray:
    """Return d(exp(w) * point)/dw using the simulator's exact convention."""
    rotation = np.asarray(rotation, dtype=np.float64)
    point = np.asarray(point, dtype=np.float64)
    rotation_norm_sq = float(rotation @ rotation)
    if rotation_norm_sq < 1.0e-8:
        return np.zeros((3, 3), dtype=np.float64)
    matrix = so3_exp(rotation)
    rotation_hat = skew(rotation)
    term = (
        np.outer(rotation, rotation)
        + (matrix.T - np.eye(3, dtype=np.float64)) @ rotation_hat
    ) / rotation_norm_sq
    return -matrix @ skew(point) @ term


def reprojection(state: np.ndarray, camera_matrix: np.ndarray) -> np.ndarray:
    state = np.asarray(state, dtype=np.float64)
    if state.shape != (9,):
        raise ValueError("BA reprojection state must have 9 scalars")
    camera_matrix = np.asarray(camera_matrix, dtype=np.float64)
    if camera_matrix.shape != (3, 3):
        raise ValueError("camera_matrix must be 3-by-3")
    camera_point = so3_exp(state[3:6]) @ state[6:9] + state[:3]
    homogeneous = camera_matrix @ camera_point
    return homogeneous[:2] / homogeneous[2]


def reprojection_jacobian(state: np.ndarray, camera_matrix: np.ndarray) -> np.ndarray:
    state = np.asarray(state, dtype=np.float64)
    camera_matrix = np.asarray(camera_matrix, dtype=np.float64)
    if state.shape != (9,) or camera_matrix.shape != (3, 3):
        raise ValueError("expected state[9] and camera_matrix[3][3]")
    rotation = state[3:6]
    point = state[6:9]
    homogeneous = camera_matrix @ (so3_exp(rotation) @ point + state[:3])
    z_inv = 1.0 / homogeneous[2]
    projection_jacobian = np.array(
        ((z_inv, 0.0, -homogeneous[0] * z_inv * z_inv),
         (0.0, z_inv, -homogeneous[1] * z_inv * z_inv)),
        dtype=np.float64,
    )
    jacobian = np.zeros((2, 9), dtype=np.float64)
    jacobian[:, :3] = projection_jacobian @ camera_matrix
    jacobian[:, 3:6] = projection_jacobian @ camera_matrix @ drotation_times_point(rotation, point)
    jacobian[:, 6:9] = projection_jacobian @ camera_matrix @ so3_exp(rotation)
    return jacobian


def huber_variance(
    measurement: np.ndarray,
    prediction: np.ndarray,
    base_variance: float,
    threshold: float,
) -> tuple[float, bool]:
    """Return the adaptive variance and robust flag used by ``FactorNode``."""
    if base_variance <= 0.0 or threshold <= 0.0:
        raise ValueError("base_variance and threshold must be positive")
    residual = np.asarray(measurement, dtype=np.float64) - np.asarray(prediction, dtype=np.float64)
    mahalanobis = float(np.linalg.norm(residual)) / math.sqrt(base_variance)
    if mahalanobis <= threshold:
        return base_variance, False
    denominator = 2.0 * (threshold * mahalanobis - 0.5 * threshold * threshold)
    return base_variance * mahalanobis * mahalanobis / denominator, True


def canonical_blocks(
    state: np.ndarray,
    measurement: np.ndarray,
    camera_matrix: np.ndarray,
    adaptive_variance: float,
) -> tuple[np.ndarray, np.ndarray]:
    """Build ``eta`` and ``Lambda`` for a 2-by-9 BA reprojection factor."""
    if adaptive_variance <= 0.0:
        raise ValueError("adaptive_variance must be positive")
    state = np.asarray(state, dtype=np.float64)
    measurement = np.asarray(measurement, dtype=np.float64)
    jacobian = reprojection_jacobian(state, camera_matrix)
    prediction = reprojection(state, camera_matrix)
    inverse_variance = 1.0 / adaptive_variance
    lam = inverse_variance * (jacobian.T @ jacobian)
    eta = inverse_variance * (jacobian.T @ (jacobian @ state + measurement - prediction))
    return eta, lam
