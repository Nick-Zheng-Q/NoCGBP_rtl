// ldlt_solve_core.cc
// Unit test for ldlt_solve_core
// Uses ldlt_golden.hpp as the step-by-step reference model.

#include <cstdint>
#include <cstdio>
#include <cmath>
#include <array>
#include <string>
#include <vector>

#include "debug.h"
#include "verilated.h"
#include "Vldlt_solve_core_top.h"
#include "Vldlt_solve_core_top___024root.h"
#include "ldlt_golden.hpp"

static int error_count = 0;
static int test_count = 0;

static void check(bool condition, const char* msg) {
  test_count++;
  if (!condition) {
    error_count++;
    std::fprintf(stderr, "  [FAIL] %s\n", msg);
  } else {
    std::fprintf(stdout, "  [PASS] %s\n", msg);
  }
}

static uint32_t f2u(float f) {
  union { float f; uint32_t u; } c; c.f = f; return c.u;
}
static float u2f(uint32_t u) {
  union { float f; uint32_t u; } c; c.u = u; return c.f;
}

static void tick(Vldlt_solve_core_top* d) {
  d->clk_i = 0; d->eval();
  d->clk_i = 1; d->eval();
}

static void reset(Vldlt_solve_core_top* d) {
  d->reset_i = 1;
  for (int i = 0; i < 5; i++) tick(d);
  d->reset_i = 0;
  for (int i = 0; i < 3; i++) tick(d);
}

// Read B matrix from DUT inputs (row-major, stride GBP_MAX_RHS=7).
static std::vector<std::vector<float>> read_B_input(Vldlt_solve_core_top* d,
                                                    int d_dim, int nrhs) {
  std::vector<std::vector<float>> B(d_dim, std::vector<float>(nrhs, 0.0f));
  for (int r = 0; r < d_dim; ++r) {
    for (int c = 0; c < nrhs; ++c) {
      B[r][c] = u2f(d->ldlt_req_B_flat_i[r * 7 + c]);
    }
  }
  return B;
}

// Read X output from DUT (row-major, stride GBP_MAX_RHS=7).
static std::vector<std::vector<float>> read_X_output(Vldlt_solve_core_top* d,
                                                     int d_dim, int nrhs) {
  std::vector<std::vector<float>> X(d_dim, std::vector<float>(nrhs, 0.0f));
  for (int r = 0; r < d_dim; ++r) {
    for (int c = 0; c < nrhs; ++c) {
      X[r][c] = u2f(d->ldlt_rsp_X_flat_o[r * 7 + c]);
    }
  }
  return X;
}

// Read internal B/L/D arrays from the Verilated model.
static std::vector<std::vector<float>> read_internal_B(Vldlt_solve_core_top* d,
                                                       int d_dim, int nrhs) {
  std::vector<std::vector<float>> B(d_dim, std::vector<float>(nrhs, 0.0f));
  for (int r = 0; r < d_dim; ++r) {
    for (int c = 0; c < nrhs; ++c) {
      B[r][c] = u2f(d->rootp->ldlt_solve_core_top__DOT__u_ldlt__DOT__B[r][c]);
    }
  }
  return B;
}

static std::vector<std::vector<float>> read_internal_L(Vldlt_solve_core_top* d,
                                                       int d_dim) {
  std::vector<std::vector<float>> L(d_dim, std::vector<float>(d_dim, 0.0f));
  for (int r = 0; r < d_dim; ++r) {
    for (int c = 0; c < d_dim; ++c) {
      L[r][c] = u2f(d->rootp->ldlt_solve_core_top__DOT__u_ldlt__DOT__L[r][c]);
    }
  }
  return L;
}

static std::vector<float> read_internal_D(Vldlt_solve_core_top* d, int d_dim) {
  std::vector<float> D(d_dim, 0.0f);
  for (int i = 0; i < d_dim; ++i) {
    D[i] = u2f(d->rootp->ldlt_solve_core_top__DOT__u_ldlt__DOT__D[i]);
  }
  return D;
}

static void dump_matrix(const char* label,
                        const std::vector<std::vector<float>>& M) {
  NOCBP_DBG("[RTL] %s:\n", label);
  for (size_t r = 0; r < M.size(); ++r) {
    NOCBP_DBG("  row%zu:", r);
    for (size_t c = 0; c < M[r].size(); ++c) NOCBP_DBG(" %g", M[r][c]);
    NOCBP_DBG("\n");
  }
}

static void dump_vector(const char* label, const std::vector<float>& V) {
  NOCBP_DBG("[RTL] %s:", label);
  for (float v : V) NOCBP_DBG(" %g", v);
  NOCBP_DBG("\n");
}

// Generic runner: drive the DUT with given A/B, compare against golden model.
static std::vector<std::vector<float>> run_ldlt_case(
    Vldlt_solve_core_top* d,
    const std::string& name,
    int dim_enum,             // 0=DIM_1, 1=DIM_3, 2=DIM_6
    int nrhs,
    const std::vector<ldlt::fp32_t>& A_flat,
    const std::vector<std::vector<float>>& B,
    int d_dim,
    int timeout_cycles = 5000,
    bool regularize = false,
    float diag_lambda = 0.0f) {

  reset(d);

  d->ldlt_req_dim_i  = dim_enum;
  d->ldlt_req_nrhs_i = nrhs;
  for (size_t i = 0; i < A_flat.size(); ++i)
    d->ldlt_req_A_flat_i[i] = A_flat[i];
  for (int r = 0; r < d_dim; ++r)
    for (int c = 0; c < nrhs; ++c)
      d->ldlt_req_B_flat_i[r * 7 + c] = f2u(B[r][c]);

  d->ldlt_req_diag_lambda_i   = f2u(diag_lambda);
  d->ldlt_req_pivot_eps_i     = f2u(1e-12f);
  d->ldlt_req_regularize_en_i = regularize;
  d->ldlt_rsp_ready_i         = 1;

  // Golden reference, step-by-step.
  std::vector<ldlt::fp32_t> golden_A = A_flat;
  if (regularize) {
    int packed_idx = 0;
    for (int row = 0; row < d_dim; ++row) {
      for (int col = row; col < d_dim; ++col, ++packed_idx) {
        if (row == col)
          golden_A[packed_idx] = f2u(u2f(golden_A[packed_idx]) + diag_lambda);
      }
    }
  }
  ldlt::Result golden = ldlt::solve(golden_A, B, d_dim, nrhs, NOCBP_DEBUG);

  d->ldlt_req_valid_i = 1;
  tick(d);
  d->ldlt_req_valid_i = 0;

  int cycles = 0;
  int prev_state = -1;
  std::array<int, 10> state_cycles{};
  std::array<int, 32> uop_cycles{};
  std::array<int, 14> wait_cycles{};
  uint64_t scalar_add_issues = 0;
  uint64_t scalar_mul_issues = 0;
  uint64_t vector_add_lane_issues = 0;
  uint64_t vector_mul_lane_issues = 0;
  uint64_t fma_lane_issues = 0;
  uint64_t div_issues = 0;
  uint64_t max_equivalent_fma_demand = 0;
  uint64_t over_9_cycles = 0;
  while (!d->ldlt_rsp_valid_o && cycles < timeout_cycles) {
    d->clk_i = 0;
    d->eval();
    const unsigned converted_add_mul = __builtin_popcount(
        unsigned(d->rootp->ldlt_solve_core_top__DOT__ldlt_aux_valid));
    const unsigned fma = __builtin_popcount(
        unsigned(d->rootp->ldlt_solve_core_top__DOT__u_ldlt__DOT__fma_v_i));
    const unsigned equivalent_fma_demand = converted_add_mul + fma;
    vector_add_lane_issues += converted_add_mul;
    fma_lane_issues += fma;
    div_issues +=
        d->rootp->ldlt_solve_core_top__DOT__u_fabric__DOT__div_in_valid;
    if (equivalent_fma_demand > max_equivalent_fma_demand)
      max_equivalent_fma_demand = equivalent_fma_demand;
    over_9_cycles += equivalent_fma_demand > 9;
    d->clk_i = 1;
    d->eval();
    const int state = d->rootp->ldlt_solve_core_top__DOT__u_ldlt__DOT__state_r;
    const int uop = d->rootp->ldlt_solve_core_top__DOT__u_ldlt__DOT__uop_r;
    const int wait = d->rootp->ldlt_solve_core_top__DOT__u_ldlt__DOT__wait_kind_r;
    if (state >= 0 && state < static_cast<int>(state_cycles.size())) state_cycles[state]++;
    if (uop >= 0 && uop < static_cast<int>(uop_cycles.size())) uop_cycles[uop]++;
    if (wait >= 0 && wait < static_cast<int>(wait_cycles.size())) wait_cycles[wait]++;
    if (NOCBP_DEBUG) {
      // Dump matrices at interesting phase boundaries.
      // ST_FORWARD_FINISH(28) means forward solve just finished -> B holds y.
      if (prev_state != 28 && state == 28) {
        dump_matrix("B after forward", read_internal_B(d, d_dim, nrhs));
      }
      // ST_BACKWARD_INIT(32) means diagonal scale just finished -> B holds z.
      if (prev_state != 32 && state == 32) {
        dump_matrix("B after diag scale", read_internal_B(d, d_dim, nrhs));
        dump_vector("D", read_internal_D(d, d_dim));
        dump_matrix("L", read_internal_L(d, d_dim));
      }
      prev_state = state;
    }
    cycles++;
  }

  check(d->ldlt_rsp_valid_o == 1, (name + ": rsp_valid").c_str());
  if (!d->ldlt_rsp_valid_o) {
    std::printf("  %s: TIMEOUT after %d cycles\n", name.c_str(), cycles);
    return {};
  }
  check(d->ldlt_rsp_fail_o == 0, (name + ": no fail").c_str());
  std::printf("  %s: cycles=%d\n", name.c_str(), cycles);
  const uint64_t equivalent_ops = scalar_add_issues + scalar_mul_issues
      + vector_add_lane_issues + vector_mul_lane_issues + fma_lane_issues;
  const double shared_util = cycles == 0
      ? 0.0 : 100.0 * double(equivalent_ops) / double(cycles * 9);
  std::printf("  UTIL %s scalar_add=%llu scalar_mul=%llu vector_add=%llu vector_mul=%llu fma=%llu div=%llu model_ops=%llu max_same_cycle=%llu over_9_cycles=%llu average_lane_util=%.2f%%\n",
      name.c_str(),
      (unsigned long long)scalar_add_issues,
      (unsigned long long)scalar_mul_issues,
      (unsigned long long)vector_add_lane_issues,
      (unsigned long long)vector_mul_lane_issues,
      (unsigned long long)fma_lane_issues,
      (unsigned long long)div_issues,
      (unsigned long long)equivalent_ops,
      (unsigned long long)max_equivalent_fma_demand,
      (unsigned long long)over_9_cycles,
      shared_util);
  if (d_dim == 6 && nrhs == 7 && !regularize) {
    // The shared fabric registers each selected operation before the
    // two-cycle FMA pipeline.
    check(cycles == 212,
          (name + ": registered shared-FMA response latency").c_str());
  }
  if (d_dim == 6 && nrhs == 7) {
    std::printf("  profile states:");
    for (size_t idx = 0; idx < state_cycles.size(); ++idx) {
      if (state_cycles[idx] != 0) std::printf(" %zu=%d", idx, state_cycles[idx]);
    }
    std::printf("\n  profile uops:");
    for (size_t idx = 0; idx < uop_cycles.size(); ++idx) {
      if (uop_cycles[idx] != 0) std::printf(" %zu=%d", idx, uop_cycles[idx]);
    }
    std::printf("\n  profile waits:");
    for (size_t idx = 0; idx < wait_cycles.size(); ++idx) {
      if (wait_cycles[idx] != 0) std::printf(" %zu=%d", idx, wait_cycles[idx]);
    }
    std::printf("\n");
  }

  std::vector<std::vector<float>> X = read_X_output(d, d_dim, nrhs);

  NOCBP_DBG("[RTL] %s x output:\n", name.c_str());
  for (int r = 0; r < d_dim; ++r) {
    for (int c = 0; c < nrhs; ++c) {
      NOCBP_DBG("  X[%d][%d]=%g (golden=%g)\n", r, c, X[r][c], golden.x[r][c]);
    }
  }

  for (int r = 0; r < d_dim; ++r) {
    for (int c = 0; c < nrhs; ++c) {
      char buf[64];
      std::snprintf(buf, sizeof(buf), "%s: X[%d][%d]", name.c_str(), r, c);
      check(std::fabs(X[r][c] - golden.x[r][c]) < 0.01f, buf);
    }
  }

  return X;
}

// ============================================================
void test_ldlt_solve_core_scalar(Vldlt_solve_core_top* d) {
  std::printf("\n=== ldlt_solve_core scalar ===\n");
  std::vector<ldlt::fp32_t> A = { f2u(4.0f) };
  std::vector<std::vector<float>> B = { { 8.0f } };
  auto X = run_ldlt_case(d, "ldlt scalar", 0, 1, A, B, 1);
  if (!X.empty()) {
    std::printf("  ldlt scalar: fail=%d min_pivot=%g x=%g\n",
                d->ldlt_rsp_fail_o, u2f(d->ldlt_rsp_min_pivot_o), X[0][0]);
  }
}

void test_ldlt_solve_core_3x3_identity(Vldlt_solve_core_top* d) {
  std::printf("\n=== ldlt_solve_core 3x3 identity ===\n");
  std::vector<ldlt::fp32_t> A(6);
  A[0] = f2u(1.0f); A[1] = f2u(0.0f); A[2] = f2u(0.0f);
  A[3] = f2u(1.0f); A[4] = f2u(0.0f); A[5] = f2u(1.0f);
  std::vector<std::vector<float>> B = { { 1.0f }, { 2.0f }, { 3.0f } };
  auto X = run_ldlt_case(d, "ldlt 3x3 I", 1, 1, A, B, 3);
  if (!X.empty()) {
    std::printf("  ldlt 3x3 I: fail=%d min_pivot=%g x=[%g,%g,%g]\n",
                d->ldlt_rsp_fail_o, u2f(d->ldlt_rsp_min_pivot_o),
                X[0][0], X[1][0], X[2][0]);
  }
}

void test_ldlt_solve_core_3x3(Vldlt_solve_core_top* d) {
  std::printf("\n=== ldlt_solve_core 3x3 SPD ===\n");
  // A = [[4,1,1],[1,3,1],[1,1,2]]
  std::vector<ldlt::fp32_t> A(6);
  A[0] = f2u(4.0f); A[1] = f2u(1.0f); A[2] = f2u(1.0f);
  A[3] = f2u(3.0f); A[4] = f2u(1.0f); A[5] = f2u(2.0f);
  std::vector<std::vector<float>> B = { { 9.0f }, { 7.0f }, { 5.0f } };
  auto X = run_ldlt_case(d, "ldlt 3x3", 1, 1, A, B, 3);
  if (!X.empty()) {
    std::printf("  ldlt 3x3: x=[%g,%g,%g]\n", X[0][0], X[1][0], X[2][0]);
  }
}

void test_ldlt_solve_core_3x3_nrhs4(Vldlt_solve_core_top* d) {
  std::printf("\n=== ldlt_solve_core 3x3 nrhs=4 ===\n");
  // A = 2*I
  std::vector<ldlt::fp32_t> A(6);
  A[0] = f2u(2.0f); A[1] = f2u(0.0f); A[2] = f2u(0.0f);
  A[3] = f2u(2.0f); A[4] = f2u(0.0f); A[5] = f2u(2.0f);

  // B = [I | [2,0,0]^T]
  std::vector<std::vector<float>> B(3, std::vector<float>(4, 0.0f));
  for (int r = 0; r < 3; ++r) {
    for (int c = 0; c < 4; ++c) {
      if (c < 3 && r == c) B[r][c] = 1.0f;
      if (c == 3 && r == 0) B[r][c] = 2.0f;
    }
  }

  auto X = run_ldlt_case(d, "ldlt 3x3 nrhs4", 1, 4, A, B, 3);
  if (!X.empty()) {
    std::printf("  ldlt 3x3 nrhs4: X =\n");
    for (int r = 0; r < 3; r++) {
      std::printf("    row%d: ", r);
      for (int c = 0; c < 4; c++) {
        std::printf("%g ", X[r][c]);
      }
      std::printf("\n");
    }
  }
}

void test_ldlt_solve_core_6x6_identity(Vldlt_solve_core_top* d) {
  std::printf("\n=== ldlt_solve_core 6x6 identity ===\n");
  // A = I_6 packed upper-triangular row-major
  std::vector<ldlt::fp32_t> A(21, f2u(0.0f));
  for (int row = 0; row < 6; row++) {
    int idx = row * 6 - row * (row - 1) / 2;
    A[idx] = f2u(1.0f);
  }

  std::vector<std::vector<float>> B(6, std::vector<float>(1, 0.0f));
  for (int r = 0; r < 6; r++) B[r][0] = (float)(r + 1);

  auto X = run_ldlt_case(d, "ldlt 6x6 I", 2, 1, A, B, 6);
  if (!X.empty()) {
    std::printf("  ldlt 6x6 I: x=[");
    for (int r = 0; r < 6; r++) {
      std::printf("%g%s", X[r][0], (r == 5) ? "]\n" : ", ");
    }
  }
}

void test_ldlt_solve_core_6x6_regularized(Vldlt_solve_core_top* d) {
  std::printf("\n=== ldlt_solve_core 6x6 regularized ===\n");
  std::vector<ldlt::fp32_t> A(21, f2u(0.0f));
  for (int row = 0; row < 6; row++) {
    int idx = row * 6 - row * (row - 1) / 2;
    A[idx] = f2u(1.0f);
  }
  std::vector<std::vector<float>> B(6, std::vector<float>(7, 0.0f));
  for (int row = 0; row < 6; ++row)
    for (int rhs = 0; rhs < 7; ++rhs)
      B[row][rhs] = float((row + 1) * (rhs + 1)) * 0.125f;

  run_ldlt_case(d, "ldlt 6x6 regularized", 2, 7, A, B, 6,
                5000, true, 0.25f);
}

void test_ldlt_solve_core_6x6_nrhs7_diag(Vldlt_solve_core_top* d) {
  std::printf("\n=== ldlt_solve_core 6x6 nrhs=7 diagonal RHS ===\n");
  std::vector<ldlt::fp32_t> A(21, f2u(0.0f));
  for (int row = 0; row < 6; row++) {
    int idx = row * 6 - row * (row - 1) / 2;
    A[idx] = f2u(2.0f);
  }

  std::vector<std::vector<float>> B(6, std::vector<float>(7, 0.0f));
  for (int r = 0; r < 6; ++r) B[r][r] = 0.5f;

  auto X = run_ldlt_case(d, "ldlt 6x6 nrhs7 diag", 2, 7, A, B, 6);
  if (!X.empty()) {
    for (int r = 0; r < 6; ++r) {
      for (int c = 0; c < 7; ++c) {
        const float expected = (r == c) ? 0.25f : 0.0f;
        char msg[96];
        std::snprintf(msg, sizeof(msg), "ldlt 6x6 nrhs7 diag X[%d,%d]", r, c);
        check(std::fabs(X[r][c] - expected) < 0.04f, msg);
      }
    }
  }
}

void test_ldlt_solve_core_6x6_nrhs7_spd(Vldlt_solve_core_top* d) {
  std::printf("\n=== ldlt_solve_core 6x6 nrhs=7 non-diagonal SPD ===\n");
  const float dense[6][6] = {
      {10.0f, 1.0f, 0.5f, 0.0f, 0.2f, 0.1f},
      {1.0f, 9.0f, 0.3f, 0.2f, 0.0f, 0.1f},
      {0.5f, 0.3f, 8.0f, 0.4f, 0.2f, 0.0f},
      {0.0f, 0.2f, 0.4f, 7.0f, 0.3f, 0.2f},
      {0.2f, 0.0f, 0.2f, 0.3f, 6.0f, 0.4f},
      {0.1f, 0.1f, 0.0f, 0.2f, 0.4f, 5.0f},
  };
  std::vector<ldlt::fp32_t> A;
  A.reserve(21);
  for (int row = 0; row < 6; ++row) {
    for (int col = row; col < 6; ++col) A.push_back(f2u(dense[row][col]));
  }

  std::vector<std::vector<float>> B(6, std::vector<float>(7, 0.0f));
  for (int row = 0; row < 6; ++row) {
    for (int rhs = 0; rhs < 7; ++rhs) {
      B[row][rhs] = static_cast<float>((row + 1) * (rhs + 2)) * 0.125f;
    }
  }
  run_ldlt_case(d, "ldlt 6x6 nrhs7 SPD", 2, 7, A, B, 6);
}

void test_ldlt_solve_core_ba_region_regression(Vldlt_solve_core_top* d) {
  std::printf("\n=== ldlt_solve_core BA Region 0 regression ===\n");
  const float dense[6][6] = {
      {3942.05151f, -1.01668238e-5f, 4.33414825e-5f, 107.356354f,
       3037.70947f, -89.3576584f},
      {-1.01668238e-5f, 3929.36426f, 9.59811587e-6f, -2929.37378f,
       155.808273f, -1042.25659f},
      {4.33414825e-5f, 9.59811587e-6f, 27.4120197f, -6.01713327e-6f,
       3.40156912e-5f, -3.55310385e-6f},
      {107.356354f, -2929.37378f, -6.01713327e-6f, 2229.57104f,
       -33.6652489f, 780.019043f},
      {3037.70947f, 155.808273f, 3.40156912e-5f, -33.6652489f,
       2390.85718f, -110.958588f},
      {-89.3576584f, -1042.25659f, -3.55310385e-6f, 780.019043f,
       -110.958588f, 307.850555f},
  };
  std::vector<ldlt::fp32_t> A;
  A.reserve(21);
  for (int row = 0; row < 6; ++row) {
    for (int col = row; col < 6; ++col) {
      A.push_back(f2u(dense[row][col] + (row == col ? 1e-3f : 0.0f)));
    }
  }
  const float rhs[6][4] = {
      {3851.98462f, -285.608765f, 686.98999f, 2059.18481f},
      {188.536057f, 3866.95142f, 550.513489f, 314.062012f},
      {4.31115586e-5f, 6.34986282e-6f, 8.96027359e-6f, 6.2022438f},
      {-35.9045448f, -2910.92969f, -394.455414f, -184.796677f},
      {2996.6189f, -67.2180405f, 555.07782f, 1611.22681f},
      {-138.287628f, -1026.38806f, -162.730148f, -129.661804f},
  };
  std::vector<std::vector<float>> B(6, std::vector<float>(4));
  for (int row = 0; row < 6; ++row)
    for (int col = 0; col < 4; ++col) B[row][col] = rhs[row][col];

  const auto X = run_ldlt_case(d, "ldlt BA Region 0 regression", 2, 4, A, B, 6);
  if (!X.empty()) {
    std::printf("  BA regression row2=[%.9g %.9g %.9g %.9g]\n",
                X[2][0], X[2][1], X[2][2], X[2][3]);
  }
}

// ============================================================
int run_test(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* dut = new Vldlt_solve_core_top;

  std::printf("========================================\n");
  std::printf("ldlt_solve_core unit tests\n");
  std::printf("========================================\n");

  test_ldlt_solve_core_scalar(dut);
  test_ldlt_solve_core_3x3_identity(dut);
  test_ldlt_solve_core_3x3(dut);
  test_ldlt_solve_core_3x3_nrhs4(dut);
  test_ldlt_solve_core_6x6_identity(dut);
  test_ldlt_solve_core_6x6_regularized(dut);
  test_ldlt_solve_core_6x6_nrhs7_diag(dut);
  test_ldlt_solve_core_6x6_nrhs7_spd(dut);
  test_ldlt_solve_core_ba_region_regression(dut);

  std::printf("\n========================================\n");
  std::printf("Test Summary: %d tests, %d errors\n", test_count, error_count);
  if (error_count == 0)
    std::printf("ALL TESTS PASSED!\n");
  else
    std::printf("SOME TESTS FAILED!\n");
  std::printf("========================================\n");

  delete dut;
  return error_count > 0 ? 1 : 0;
}
