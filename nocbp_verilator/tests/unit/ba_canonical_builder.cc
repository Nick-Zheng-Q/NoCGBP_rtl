#include <cmath>
#include <cstdint>
#include <cstdio>

#include "verilated.h"
#include "Vba_canonical_builder_top.h"

static uint32_t f2u(float f) {
  union { float f; uint32_t u; } value{f};
  return value.u;
}
static float u2f(uint32_t u) {
  union { float f; uint32_t u; } value{.u = u};
  return value.f;
}
static void tick(Vba_canonical_builder_top* dut) {
  dut->clk_i = 0;
  dut->eval();
  dut->clk_i = 1;
  dut->eval();
}
static void reset(Vba_canonical_builder_top* dut) {
  dut->reset_i = 1;
  dut->start_valid_i = 0;
  dut->result_ready_i = 0;
  for (int i = 0; i < 3; ++i) tick(dut);
  dut->reset_i = 0;
  tick(dut);
}
static bool close(float got, float expected) {
  return std::fabs(got - expected) <= 0.02f * (1.0f + std::fabs(expected));
}

int run_test(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* dut = new Vba_canonical_builder_top;
  bool pass = true;
  reset(dut);

  float jacobian[2][9];
  float state[9];
  const float residual[2] = {0.75f, -0.25f};
  constexpr float variance = 4.0f;
  for (int r = 0; r < 2; ++r) {
    for (int c = 0; c < 9; ++c) {
      jacobian[r][c] = r == 0 ? 0.05f * float(c + 1) : 0.03f * float(c - 4);
      dut->start_jacobian_flat_i[r * 9 + c] = f2u(jacobian[r][c]);
    }
  }
  for (int i = 0; i < 9; ++i) {
    state[i] = 0.1f * float(i - 3);
    dut->start_state_flat_i[i] = f2u(state[i]);
  }
  dut->start_residual_flat_i = uint64_t(f2u(residual[0]))
                             | (uint64_t(f2u(residual[1])) << 32);
  dut->start_variance_i = f2u(variance);
  dut->start_valid_i = 1;
  tick(dut);
  dut->start_valid_i = 0;

  int cycles = 0;
  while (!dut->result_valid_o && cycles < 5000) {
    tick(dut);
    ++cycles;
  }
  if (!dut->result_valid_o || dut->result_fail_o) {
    std::printf("FAIL: canonical result did not complete successfully (cycles=%d)\n", cycles);
    pass = false;
  }

  float g[2] = {residual[0], residual[1]};
  for (int r = 0; r < 2; ++r)
    for (int c = 0; c < 9; ++c) g[r] += jacobian[r][c] * state[c];
  for (int r = 0; r < 2; ++r) {
    for (int c = 0; c < 9; ++c) {
      const float expected = (jacobian[0][c] * g[0] + jacobian[1][c] * g[1]) / variance;
      const float got = u2f(dut->result_eta_flat_o[c]);
      if (!close(got, expected)) {
        std::printf("FAIL: eta[%d]=%g expected=%g\n", c, got, expected);
        pass = false;
      }
    }
  }
  for (int r = 0; r < 9; ++r) {
    for (int c = 0; c < 9; ++c) {
      const float expected = (jacobian[0][r] * jacobian[0][c]
                            + jacobian[1][r] * jacobian[1][c]) / variance;
      const float got = u2f(dut->result_lambda_flat_o[r * 9 + c]);
      if (!close(got, expected)) {
        std::printf("FAIL: lambda[%d][%d]=%g expected=%g\n", r, c, got, expected);
        pass = false;
      }
    }
  }

  dut->result_ready_i = 1;
  tick(dut);
  dut->result_ready_i = 0;
  if (!dut->start_ready_o) {
    std::printf("FAIL: result acknowledgement did not return builder to idle\n");
    pass = false;
  }

  // Invalid variance must produce a failed result without issuing arithmetic.
  dut->start_variance_i = 0;
  dut->start_valid_i = 1;
  tick(dut);
  dut->start_valid_i = 0;
  if (!dut->result_valid_o || !dut->result_fail_o) {
    std::printf("FAIL: zero variance was not rejected\n");
    pass = false;
  }

  std::printf("ba_canonical_builder %s cycles=%d\n",
              pass ? "PASS" : "FAIL", cycles);
  delete dut;
  return pass ? 0 : 1;
}
