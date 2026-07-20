#include <cmath>
#include <cstdint>
#include <cstdio>

#include "verilated.h"
#include "Vba_so3_rotation_top.h"

static uint32_t f2u(float value) { union { float f; uint32_t u; } bits{value}; return bits.u; }
static float u2f(uint32_t value) { union { float f; uint32_t u; } bits{.u = value}; return bits.f; }
static void tick(Vba_so3_rotation_top* dut) { dut->clk_i = 0; dut->eval(); dut->clk_i = 1; dut->eval(); }

static void reset(Vba_so3_rotation_top* dut) {
  dut->reset_i = 1; dut->start_valid_i = 0; dut->result_ready_i = 0;
  for (int cycle = 0; cycle < 3; ++cycle) tick(dut);
  dut->reset_i = 0; tick(dut);
}

static void reference(const float rotation[3], float matrix[9]) {
  const float theta = std::sqrt(rotation[0] * rotation[0] + rotation[1] * rotation[1] + rotation[2] * rotation[2]);
  const float a = theta < 1.0e-8f ? 1.0f : std::sin(theta) / theta;
  const float b = theta < 1.0e-8f ? 0.5f : (1.0f - std::cos(theta)) / (theta * theta);
  const float x = rotation[0], y = rotation[1], z = rotation[2];
  const float w[9] = {0, -z, y, z, 0, -x, -y, x, 0};
  const float w2[9] = {-y*y-z*z, x*y, x*z, x*y, -x*x-z*z, y*z, x*z, y*z, -x*x-y*y};
  for (int index = 0; index < 9; ++index) matrix[index] = (index == 0 || index == 4 || index == 8 ? 1.0f : 0.0f) + a*w[index] + b*w2[index];
}

static bool run_case(Vba_so3_rotation_top* dut, const float rotation[3], bool expect_fail) {
  for (int index = 0; index < 3; ++index) dut->start_rotation_flat_i[index] = f2u(rotation[index]);
  dut->start_valid_i = 1; tick(dut); dut->start_valid_i = 0;
  int cycles = 0;
  while (!dut->result_valid_o && cycles++ < 300) tick(dut);
  bool pass = dut->result_valid_o && bool(dut->result_fail_o) == expect_fail;
  if (!expect_fail) {
    float expected[9];
    reference(rotation, expected);
    for (int index = 0; index < 9; ++index) {
      const float actual = u2f(dut->result_rotation_flat_o[index]);
      if (std::fabs(actual - expected[index]) > 5.0e-5f) {
        std::printf("FAIL: R[%d]=%.8f expected=%.8f\n", index, actual, expected[index]);
        pass = false;
      }
    }
    tick(dut);
    pass &= dut->result_valid_o;
  }
  dut->result_ready_i = 1; tick(dut); dut->result_ready_i = 0;
  if (!pass) std::printf("FAIL: rotation=[%g,%g,%g] fail=%d cycles=%d\n", rotation[0], rotation[1], rotation[2], int(dut->result_fail_o), cycles);
  return pass;
}

int run_test(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* dut = new Vba_so3_rotation_top;
  reset(dut);
  const float identity[3] = {0.0f, 0.0f, 0.0f};
  const float desk_camera[3] = {-0.17701466f, 0.5149315f, 0.55290824f};
  const float invalid[3] = {1.1f, 0.0f, 0.0f};
  bool pass = run_case(dut, identity, false);
  pass &= run_case(dut, desk_camera, false);
  pass &= run_case(dut, invalid, true);
  std::printf("ba_so3_rotation %s\n", pass ? "PASS" : "FAIL");
  delete dut;
  return pass ? 0 : 1;
}
