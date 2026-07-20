#include <cmath>
#include <cstdint>
#include <cstdio>

#include "verilated.h"
#include "Vba_so3_point_jacobian_top.h"

static uint32_t f2u(float value) { union { float f; uint32_t u; } bits{value}; return bits.u; }
static float u2f(uint32_t value) { union { float f; uint32_t u; } bits{.u = value}; return bits.f; }
static void tick(Vba_so3_point_jacobian_top* dut) { dut->clk_i = 0; dut->eval(); dut->clk_i = 1; dut->eval(); }

static void reset(Vba_so3_point_jacobian_top* dut) {
  dut->reset_i = 1; dut->start_valid_i = 0; dut->result_ready_i = 0;
  for (int cycle = 0; cycle < 3; ++cycle) tick(dut);
  dut->reset_i = 0; tick(dut);
}

static void skew(const float in[3], float out[9]) {
  out[0] = 0; out[1] = -in[2]; out[2] = in[1];
  out[3] = in[2]; out[4] = 0; out[5] = -in[0];
  out[6] = -in[1]; out[7] = in[0]; out[8] = 0;
}
static void matmul(const float a[9], const float b[9], float out[9]) {
  for (int row = 0; row < 3; ++row)
    for (int col = 0; col < 3; ++col) {
      out[row*3+col] = 0;
      for (int k = 0; k < 3; ++k) out[row*3+col] += a[row*3+k] * b[k*3+col];
    }
}
static void reference(const float rotation[3], const float point[3], float derivative[9]) {
  const float q = rotation[0]*rotation[0] + rotation[1]*rotation[1] + rotation[2]*rotation[2];
  if (q < 1.0e-8f) { for (int index = 0; index < 9; ++index) derivative[index] = 0; return; }
  const float theta = std::sqrt(q), a = std::sin(theta)/theta, b = (1.0f-std::cos(theta))/q;
  float w[9], ps[9], w2[9], r[9], rtminus[9], term0[9], term[9], left[9];
  skew(rotation, w); skew(point, ps); matmul(w, w, w2);
  for (int index = 0; index < 9; ++index) r[index] = (index == 0 || index == 4 || index == 8 ? 1.0f : 0.0f) + a*w[index] + b*w2[index];
  for (int row = 0; row < 3; ++row)
    for (int col = 0; col < 3; ++col) rtminus[row*3+col] = r[col*3+row] - (row == col ? 1.0f : 0.0f);
  matmul(rtminus, w, term0);
  for (int row = 0; row < 3; ++row)
    for (int col = 0; col < 3; ++col) term[row*3+col] = (rotation[row]*rotation[col] + term0[row*3+col]) / q;
  matmul(r, ps, left);
  for (int index = 0; index < 9; ++index) left[index] = -left[index];
  matmul(left, term, derivative);
}

static bool run_case(Vba_so3_point_jacobian_top* dut, const float rotation[3], const float point[3], int* latency = nullptr) {
  for (int index = 0; index < 3; ++index) { dut->start_rotation_flat_i[index] = f2u(rotation[index]); dut->start_point_flat_i[index] = f2u(point[index]); }
  dut->start_valid_i = 1; tick(dut); dut->start_valid_i = 0;
  int cycles = 0; while (!dut->result_valid_o && cycles++ < 800) tick(dut);
  bool pass = dut->result_valid_o && !dut->result_fail_o;
  float expected[9]; reference(rotation, point, expected);
  for (int index = 0; index < 9; ++index) {
    const float actual = u2f(dut->result_jacobian_flat_o[index]);
    if (std::fabs(actual - expected[index]) > 0.002f) { std::printf("FAIL: dRpoint[%d]=%.7f expected=%.7f\n", index, actual, expected[index]); pass = false; }
  }
  tick(dut); pass &= dut->result_valid_o;
  dut->result_ready_i = 1; tick(dut); dut->result_ready_i = 0;
  std::printf("ba_so3_point_jacobian case cycles=%d\n", cycles);
  if (latency) *latency = cycles;
  if (!pass) std::printf("FAIL: jacobian transaction cycles=%d fail=%d\n", cycles, int(dut->result_fail_o));
  return pass;
}

int run_test(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* dut = new Vba_so3_point_jacobian_top;
  reset(dut);
  const float zero[3] = {0, 0, 0};
  const float rotation[3] = {-0.17701466f, 0.5149315f, 0.55290824f};
  const float point[3] = {0.04606426f, -0.03407480f, 0.84376311f};
  const float second_point[3] = {-0.117f, 0.082f, 1.37f};
  bool pass = run_case(dut, zero, point);
  pass &= run_case(dut, rotation, point);
  int cached_cycles = 0;
  pass &= run_case(dut, rotation, second_point, &cached_cycles);
  if (cached_cycles > 70) {
    std::printf("FAIL: cached rotation path cycles=%d expected<=70\n", cached_cycles);
    pass = false;
  }
  std::printf("ba_so3_point_jacobian %s\n", pass ? "PASS" : "FAIL");
  delete dut;
  return pass ? 0 : 1;
}
