#include <cmath>
#include <cstdint>
#include <cstdio>

#include "verilated.h"
#include "Vba_projection_top.h"

static uint32_t f2u(float value) { union { float f; uint32_t u; } bits{value}; return bits.u; }
static float u2f(uint32_t value) { union { float f; uint32_t u; } bits{.u = value}; return bits.f; }
static void tick(Vba_projection_top* dut) { dut->clk_i = 0; dut->eval(); dut->clk_i = 1; dut->eval(); }

static void reset(Vba_projection_top* dut) {
  dut->reset_i = 1; dut->start_valid_i = 0; dut->result_ready_i = 0;
  for (int cycle = 0; cycle < 3; ++cycle) tick(dut);
  dut->reset_i = 0; tick(dut);
}

static void reference(const float state[9], const float intrinsics[4], float prediction[2]) {
  const float x = state[3], y = state[4], z = state[5];
  const float theta = std::sqrt(x*x + y*y + z*z);
  const float a = theta < 1.0e-8f ? 1.0f : std::sin(theta) / theta;
  const float b = theta < 1.0e-8f ? 0.5f : (1.0f - std::cos(theta)) / (theta*theta);
  const float w[9] = {0, -z, y, z, 0, -x, -y, x, 0};
  const float w2[9] = {-y*y-z*z, x*y, x*z, x*y, -x*x-z*z, y*z, x*z, y*z, -x*x-y*y};
  float point[3] = {state[0], state[1], state[2]};
  for (int row = 0; row < 3; ++row)
    for (int column = 0; column < 3; ++column)
      point[row] += ((row == column ? 1.0f : 0.0f) + a*w[row*3+column] + b*w2[row*3+column]) * state[6+column];
  prediction[0] = intrinsics[0] * point[0] / point[2] + intrinsics[2];
  prediction[1] = intrinsics[1] * point[1] / point[2] + intrinsics[3];
}

static bool run_case(Vba_projection_top* dut, const float state[9], const float intrinsics[4], bool expect_fail) {
  for (int index = 0; index < 9; ++index) dut->start_state_flat_i[index] = f2u(state[index]);
  for (int index = 0; index < 4; ++index) dut->start_intrinsics_flat_i[index] = f2u(intrinsics[index]);
  dut->start_valid_i = 1; tick(dut); dut->start_valid_i = 0;
  int cycles = 0;
  while (!dut->result_valid_o && cycles++ < 600) tick(dut);
  bool pass = dut->result_valid_o && bool(dut->result_fail_o) == expect_fail;
  if (!expect_fail) {
    float expected[2]; reference(state, intrinsics, expected);
    for (int index = 0; index < 2; ++index) {
      const float actual = u2f(uint32_t(dut->result_prediction_flat_o >> (index * 32)));
      if (std::fabs(actual - expected[index]) > 0.02f) {
        std::printf("FAIL: prediction[%d]=%.8f expected=%.8f\n", index, actual, expected[index]);
        pass = false;
      }
    }
    tick(dut);
    pass &= dut->result_valid_o;
  }
  dut->result_ready_i = 1; tick(dut); dut->result_ready_i = 0;
  if (!pass) std::printf("FAIL: projection fail=%d cycles=%d\n", int(dut->result_fail_o), cycles);
  return pass;
}

int run_test(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* dut = new Vba_projection_top;
  reset(dut);
  const float intrinsics[4] = {517.306408f, 516.469215f, 318.64304f, 255.313989f};
  const float state0[9] = {0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.1f, -0.2f, 1.0f};
  const float state1[9] = {0.41741678f, 0.05913809f, 0.08906686f, -0.17701466f, 0.5149315f, 0.55290824f, 0.04606426f, -0.03407480f, 0.84376311f};
  const float zero_depth[9] = {0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f, 1.0f, 1.0f, 0.0f};
  bool pass = run_case(dut, state0, intrinsics, false);
  pass &= run_case(dut, state1, intrinsics, false);
  pass &= run_case(dut, zero_depth, intrinsics, true);
  std::printf("ba_projection %s\n", pass ? "PASS" : "FAIL");
  delete dut;
  return pass ? 0 : 1;
}
