from pathlib import Path
import importlib.util

import numpy as np
import pytest


TOOLS_PATH = Path(__file__).resolve().parent
MODULE_PATH = TOOLS_PATH / "ba_factor_reference.py"
SPEC = importlib.util.spec_from_file_location("ba_factor_reference", MODULE_PATH)
assert SPEC is not None and SPEC.loader is not None
REFERENCE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(REFERENCE)


def test_identity_reprojection_and_jacobian_follow_simulator_small_angle_rule() -> None:
    state = np.array((0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 2.0, 4.0, 2.0))
    camera_matrix = np.eye(3)
    np.testing.assert_allclose(REFERENCE.reprojection(state, camera_matrix), (1.0, 2.0))
    jacobian = REFERENCE.reprojection_jacobian(state, camera_matrix)
    np.testing.assert_allclose(jacobian[:, :3], ((0.5, 0.0, -0.5), (0.0, 0.5, -1.0)))
    np.testing.assert_allclose(jacobian[:, 3:6], np.zeros((2, 3)))
    np.testing.assert_allclose(jacobian[:, 6:9], jacobian[:, :3])


def test_rotation_jacobian_matches_central_difference_away_from_zero() -> None:
    state = np.array((0.1, -0.2, 0.3, 0.2, -0.1, 0.15, 1.3, -0.4, 4.5))
    camera_matrix = np.array(((520.0, 0.0, 319.0), (0.0, 517.0, 255.0), (0.0, 0.0, 1.0)))
    analytic = REFERENCE.reprojection_jacobian(state, camera_matrix)[:, 3:6]
    finite_difference = np.zeros((2, 3))
    epsilon = 1.0e-6
    for column in range(3):
        plus = state.copy()
        minus = state.copy()
        plus[3 + column] += epsilon
        minus[3 + column] -= epsilon
        finite_difference[:, column] = (
            REFERENCE.reprojection(plus, camera_matrix)
            - REFERENCE.reprojection(minus, camera_matrix)
        ) / (2.0 * epsilon)
    np.testing.assert_allclose(analytic, finite_difference, rtol=2.0e-5, atol=2.0e-5)


def test_huber_variance_matches_factor_node_formula() -> None:
    variance, robust = REFERENCE.huber_variance(
        measurement=np.array((10.0, 0.0)),
        prediction=np.array((0.0, 0.0)),
        base_variance=4.0,
        threshold=3.0,
    )
    assert robust
    assert variance == pytest.approx(100.0 / 21.0)
    variance, robust = REFERENCE.huber_variance(
        measurement=np.array((5.0, 0.0)),
        prediction=np.array((0.0, 0.0)),
        base_variance=4.0,
        threshold=3.0,
    )
    assert not robust
    assert variance == 4.0


def test_canonical_blocks_have_expected_shapes_and_are_symmetric() -> None:
    state = np.array((0.1, 0.2, -0.1, 0.2, 0.1, -0.1, 1.0, 2.0, 5.0))
    eta, lam = REFERENCE.canonical_blocks(
        state=state,
        measurement=np.array((320.0, 240.0)),
        camera_matrix=np.array(((517.0, 0.0, 319.0), (0.0, 516.0, 255.0), (0.0, 0.0, 1.0))),
        adaptive_variance=4.0,
    )
    assert eta.shape == (9,)
    assert lam.shape == (9, 9)
    np.testing.assert_allclose(lam, lam.T, rtol=0.0, atol=1.0e-12)
    assert np.all(np.linalg.eigvalsh(lam) >= -1.0e-9)
