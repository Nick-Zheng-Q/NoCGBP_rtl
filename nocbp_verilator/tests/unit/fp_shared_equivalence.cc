#include <array>
#include <cstdint>
#include <cstdio>
#include <random>
#include <vector>

#include "verilated.h"
#include "Vfp_shared_equivalence_top.h"

static int errors = 0;
static int checks = 0;

static uint32_t f2u(float value) {
  union {
    float f;
    uint32_t u;
  } bits{value};
  return bits.u;
}

static void tick(Vfp_shared_equivalence_top* dut) {
  dut->clk_i = 0;
  dut->eval();
  dut->clk_i = 1;
  dut->eval();
}

static void reset(Vfp_shared_equivalence_top* dut) {
  dut->reset_i = 1;
  dut->v_i = 0;
  for (int cycle = 0; cycle < 5; ++cycle) tick(dut);
  dut->reset_i = 0;
  for (int cycle = 0; cycle < 2; ++cycle) tick(dut);
}

struct Result {
  uint32_t add_ref = 0;
  uint32_t add_fma = 0;
  uint32_t mul_ref = 0;
  uint32_t mul_fma = 0;
};

static Result run_one(Vfp_shared_equivalence_top* dut, uint32_t a,
                      uint32_t b, bool sub) {
  reset(dut);
  dut->a_i = a;
  dut->b_i = b;
  dut->sub_i = sub;
  dut->v_i = 1;
  tick(dut);
  dut->v_i = 0;

  Result result;
  bool got_add_ref = false;
  bool got_add_fma = false;
  bool got_mul_ref = false;
  bool got_mul_fma = false;
  for (int cycle = 0; cycle < 12; ++cycle) {
    tick(dut);
    if (dut->add_ref_v_o) {
      result.add_ref = dut->add_ref_z_o;
      got_add_ref = true;
    }
    if (dut->add_fma_v_o) {
      result.add_fma = dut->add_fma_z_o;
      got_add_fma = true;
    }
    if (dut->mul_ref_v_o) {
      result.mul_ref = dut->mul_ref_z_o;
      got_mul_ref = true;
    }
    if (dut->mul_fma_v_o) {
      result.mul_fma = dut->mul_fma_z_o;
      got_mul_fma = true;
    }
  }
  if (!(got_add_ref && got_add_fma && got_mul_ref && got_mul_fma)) {
    std::fprintf(stderr, "missing response a=%08x b=%08x sub=%d\n", a, b, sub);
    ++errors;
  }
  return result;
}

static void compare_case(Vfp_shared_equivalence_top* dut, uint32_t a,
                         uint32_t b, bool sub, bool require_exact,
                         int& add_mismatches, int& mul_mismatches) {
  const Result result = run_one(dut, a, b, sub);
  ++checks;
  if (result.add_ref != result.add_fma) {
    ++add_mismatches;
    if ((require_exact && errors < 20) || (!require_exact && add_mismatches <= 10)) {
      std::fprintf(stderr,
                   "add mismatch a=%08x b=%08x sub=%d ref=%08x fma=%08x\n",
                   a, b, sub, result.add_ref, result.add_fma);
    }
    errors += require_exact;
  }
  ++checks;
  if (result.mul_ref != result.mul_fma) {
    ++mul_mismatches;
    if ((require_exact && errors < 20) || (!require_exact && mul_mismatches <= 10)) {
      std::fprintf(stderr,
                   "mul mismatch a=%08x b=%08x ref=%08x fma=%08x\n",
                   a, b, result.mul_ref, result.mul_fma);
    }
    errors += require_exact;
  }
}

int run_test(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* dut = new Vfp_shared_equivalence_top;

  int normal_add_mismatches = 0;
  int normal_mul_mismatches = 0;
  std::mt19937 rng(0x475042u);
  std::uniform_real_distribution<float> dist(-1000.0f, 1000.0f);
  for (int index = 0; index < 2000; ++index) {
    const uint32_t a = f2u(dist(rng));
    const uint32_t b = f2u(dist(rng));
    compare_case(dut, a, b, false, true,
                 normal_add_mismatches, normal_mul_mismatches);
    compare_case(dut, a, b, true, true,
                 normal_add_mismatches, normal_mul_mismatches);
  }

  const std::array<uint32_t, 10> corner_values = {
      0x00000000u, 0x80000000u, 0x00000001u, 0x007fffffu, 0x00800000u,
      0x3f800000u, 0xbf800000u, 0x7f800000u, 0xff800000u, 0x7fc00000u};
  int corner_add_mismatches = 0;
  int corner_mul_mismatches = 0;
  for (uint32_t a : corner_values) {
    for (uint32_t b : corner_values) {
      compare_case(dut, a, b, false, false,
                   corner_add_mismatches, corner_mul_mismatches);
      compare_case(dut, a, b, true, false,
                   corner_add_mismatches, corner_mul_mismatches);
    }
  }

  std::printf("normal finite: add/sub mismatches=%d mul mismatches=%d\n",
              normal_add_mismatches, normal_mul_mismatches);
  std::printf("corner values: add/sub mismatches=%d mul mismatches=%d\n",
              corner_add_mismatches, corner_mul_mismatches);
  std::printf("checks=%d required_errors=%d\n", checks, errors);

  delete dut;
  return errors == 0 ? 0 : 1;
}
