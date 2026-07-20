#include <cmath>
#include <cstdint>
#include <cstdio>

#include "verilated.h"
#include "Vba_relinearize_policy_top.h"

static uint32_t f2u(float value) {
  union { float f; uint32_t u; } bits{value};
  return bits.u;
}

static float u2f(uint32_t value) {
  union { float f; uint32_t u; } bits{.u = value};
  return bits.f;
}

static void tick(Vba_relinearize_policy_top* dut) {
  dut->clk_i = 0; dut->eval();
  dut->clk_i = 1; dut->eval();
}

static bool transact(Vba_relinearize_policy_top* dut, bool cache_valid,
                     uint32_t iters, float displacement,
                     bool expected_relinearize) {
  for (int i = 0; i < 9; ++i) {
    dut->start_current_state_flat_i[i] = f2u(i == 0 ? displacement : 0.0f);
    dut->start_linpoint_flat_i[i] = f2u(0.0f);
  }
  dut->start_cache_valid_i = cache_valid;
  dut->start_iters_since_relin_i = iters;
  dut->start_valid_i = 1;
  tick(dut);
  dut->start_valid_i = 0;
  int cycles = 0;
  while (!dut->result_valid_o && cycles++ < 200) tick(dut);
  const bool pass = dut->result_valid_o && !dut->result_fail_o
                 && bool(dut->result_relinearize_o) == expected_relinearize;
  std::printf("cache=%d iters=%u displacement=%g norm_sq=%g relin=%d %s\n",
              cache_valid, iters, displacement, u2f(dut->result_norm_sq_o),
              dut->result_relinearize_o, pass ? "PASS" : "FAIL");
  dut->result_ready_i = 1;
  tick(dut);
  dut->result_ready_i = 0;
  return pass;
}

int run_test(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* dut = new Vba_relinearize_policy_top;
  dut->reset_i = 1;
  dut->start_valid_i = 0;
  dut->result_ready_i = 0;
  for (int i = 0; i < 3; ++i) tick(dut);
  dut->reset_i = 0;
  tick(dut);

  bool pass = true;
  pass &= transact(dut, false, 0, 0.0f, true);
  pass &= transact(dut, true, 7, 0.1f, false);
  pass &= transact(dut, true, 8, 0.005f, false);
  pass &= transact(dut, true, 8, 0.02f, true);
  pass &= transact(dut, true, 8, 2.0f, false);
  delete dut;
  return pass ? 0 : 1;
}
