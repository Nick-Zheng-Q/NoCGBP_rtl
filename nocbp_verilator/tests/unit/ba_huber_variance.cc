#include <cmath>
#include <cstdint>
#include <cstdio>

#include "verilated.h"
#include "Vba_huber_variance_top.h"

static uint32_t f2u(float f) { union { float f; uint32_t u; } value{f}; return value.u; }
static float u2f(uint32_t u) { union { float f; uint32_t u; } value{.u = u}; return value.f; }
static void tick(Vba_huber_variance_top* dut) { dut->clk_i = 0; dut->eval(); dut->clk_i = 1; dut->eval(); }
static void reset(Vba_huber_variance_top* dut) {
  dut->reset_i = 1; dut->start_valid_i = 0; dut->result_ready_i = 0;
  for (int i = 0; i < 3; ++i) tick(dut);
  dut->reset_i = 0; tick(dut);
}
static bool run_case(Vba_huber_variance_top* dut, float x, float y, float variance,
                     float threshold, float expected, bool robust, bool fail) {
  dut->start_residual_flat_i = uint64_t(f2u(x)) | (uint64_t(f2u(y)) << 32);
  dut->start_base_variance_i = f2u(variance);
  dut->start_threshold_i = f2u(threshold);
  dut->start_valid_i = 1;
  tick(dut);
  dut->start_valid_i = 0;
  int cycles = 0;
  while (!dut->result_valid_o && cycles < 1000) { tick(dut); ++cycles; }
  bool pass = dut->result_valid_o && bool(dut->result_fail_o) == fail && bool(dut->result_robust_o) == robust;
  if (!fail) pass = pass && std::fabs(u2f(dut->result_variance_o) - expected) <= 0.02f * (1.0f + std::fabs(expected));
  if (!pass) std::printf("FAIL: x=%g y=%g got variance=%g robust=%d fail=%d cycles=%d\n", x, y,
                          u2f(dut->result_variance_o), int(dut->result_robust_o), int(dut->result_fail_o), cycles);
  else std::printf("huber x=%g y=%g robust=%d cycles=%d\n", x, y, int(robust), cycles);
  dut->result_ready_i = 1;
  tick(dut);
  dut->result_ready_i = 0;
  return pass;
}
int run_test(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* dut = new Vba_huber_variance_top;
  reset(dut);
  bool pass = true;
  pass &= run_case(dut, 10.0f, 0.0f, 4.0f, 3.0f, 100.0f / 21.0f, true, false);
  pass &= run_case(dut, 5.0f, 0.0f, 4.0f, 3.0f, 4.0f, false, false);
  pass &= run_case(dut, 0.0f, 0.0f, 4.0f, 3.0f, 4.0f, false, false);
  pass &= run_case(dut, 1.0f, 0.0f, 0.0f, 3.0f, 0.0f, false, true);
  std::printf("ba_huber_variance %s\n", pass ? "PASS" : "FAIL");
  delete dut;
  return pass ? 0 : 1;
}
