#include <cstdio>
#include <cstdint>
#include "Vglobal_region_read_arbiter_v0_top.h"

static uint64_t g_cycle = 0;

static void clear_inputs(Vglobal_region_read_arbiter_v0_top* dut) {
  dut->reader_enable_i = 0;
  dut->reader_araddr_i = 0;
  dut->reader_arvalid_i = 0;
  dut->reader_rready_i = 0;
  dut->dma_araddr_i = 0;
  dut->dma_arlen_i = 0;
  dut->dma_arsize_i = 0;
  dut->dma_arvalid_i = 0;
  dut->dma_rready_i = 0;
  dut->mem_arready_i = 0;
  dut->mem_rdata_i = 0;
  dut->mem_rvalid_i = 0;
  dut->mem_rlast_i = 0;
}

static void eval(Vglobal_region_read_arbiter_v0_top* dut) { dut->eval(); }

static void tick(Vglobal_region_read_arbiter_v0_top* dut) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  ++g_cycle;
}

static void reset(Vglobal_region_read_arbiter_v0_top* dut) {
  dut->rst_n = 0;
  for (int i = 0; i < 4; ++i) tick(dut);
  dut->rst_n = 1;
  tick(dut);
}

static int expect(bool cond, const char* msg) {
  if (!cond) {
    std::printf("FAIL: %s\n", msg);
    return 1;
  }
  return 0;
}

static int test_dma_passthrough(Vglobal_region_read_arbiter_v0_top* dut) {
  clear_inputs(dut);
  dut->dma_araddr_i = 0x1000;
  dut->dma_arlen_i = 7;
  dut->dma_arsize_i = 3;
  dut->dma_arvalid_i = 1;
  dut->mem_arready_i = 1;
  eval(dut);
  if (expect(dut->mem_arvalid_o, "DMA AR not forwarded") != 0) return 1;
  if (expect(dut->mem_araddr_o == 0x1000, "DMA AR addr mismatch") != 0) return 1;
  if (expect(dut->mem_arlen_o == 7, "DMA AR len mismatch") != 0) return 1;
  if (expect(dut->dma_arready_o, "DMA AR ready not returned") != 0) return 1;
  if (expect(!dut->reader_arready_o, "reader AR ready asserted during DMA") != 0) return 1;

  dut->mem_rvalid_i = 1;
  dut->mem_rdata_i = 0x1122334455667788ull;
  dut->mem_rlast_i = 1;
  dut->dma_rready_i = 1;
  eval(dut);
  if (expect(dut->dma_rvalid_o, "DMA R valid not forwarded") != 0) return 1;
  if (expect(dut->dma_rdata_o == 0x1122334455667788ull, "DMA R data mismatch") != 0) return 1;
  if (expect(dut->dma_rlast_o, "DMA R last not forwarded") != 0) return 1;
  if (expect(dut->mem_rready_o, "DMA R ready not forwarded") != 0) return 1;
  if (expect(!dut->reader_rvalid_o, "reader R valid asserted during DMA") != 0) return 1;
  tick(dut);
  return 0;
}

static int test_reader_priority_and_hold(Vglobal_region_read_arbiter_v0_top* dut) {
  clear_inputs(dut);
  dut->reader_enable_i = 1;
  dut->reader_araddr_i = 0x2000;
  dut->reader_arvalid_i = 1;
  dut->dma_araddr_i = 0x3000;
  dut->dma_arlen_i = 4;
  dut->dma_arsize_i = 3;
  dut->dma_arvalid_i = 1;
  dut->mem_arready_i = 1;
  eval(dut);
  if (expect(dut->mem_arvalid_o, "reader AR not forwarded") != 0) return 1;
  if (expect(dut->mem_araddr_o == 0x2000, "reader priority AR addr mismatch") != 0) return 1;
  if (expect(dut->mem_arlen_o == 0, "reader AR len should be zero") != 0) return 1;
  if (expect(dut->reader_arready_o, "reader AR ready not returned") != 0) return 1;
  if (expect(!dut->dma_arready_o, "DMA AR ready asserted while reader has priority") != 0) return 1;
  tick(dut);

  dut->reader_arvalid_i = 0;
  dut->mem_arready_i = 1;
  dut->mem_rvalid_i = 1;
  dut->mem_rdata_i = 0x8877665544332211ull;
  dut->mem_rlast_i = 1;
  dut->reader_rready_i = 0;
  dut->dma_arvalid_i = 1;
  eval(dut);
  if (expect(dut->reader_rvalid_o, "reader R valid not held for response") != 0) return 1;
  if (expect(dut->reader_rdata_o == 0x8877665544332211ull, "reader R data mismatch") != 0) return 1;
  if (expect(!dut->dma_rvalid_o, "DMA R valid asserted while reader response pending") != 0) return 1;
  if (expect(!dut->dma_arready_o, "DMA AR ready asserted while reader response pending") != 0) return 1;
  if (expect(!dut->mem_rready_o, "mem R ready asserted before reader ready") != 0) return 1;

  dut->reader_rready_i = 1;
  eval(dut);
  if (expect(dut->mem_rready_o, "reader R ready not forwarded") != 0) return 1;
  tick(dut);

  dut->reader_rready_i = 0;
  dut->mem_rvalid_i = 0;
  dut->dma_arvalid_i = 1;
  dut->dma_araddr_i = 0x3000;
  dut->mem_arready_i = 1;
  eval(dut);
  if (expect(dut->dma_arready_o, "DMA did not regain channel after reader response") != 0) return 1;
  if (expect(dut->mem_araddr_o == 0x3000, "DMA addr mismatch after reader response") != 0) return 1;
  tick(dut);
  return 0;
}

static int test_reader_disable_releases_channel(Vglobal_region_read_arbiter_v0_top* dut) {
  clear_inputs(dut);
  dut->reader_enable_i = 1;
  dut->reader_arvalid_i = 1;
  dut->reader_araddr_i = 0x4000;
  dut->mem_arready_i = 1;
  eval(dut);
  if (expect(dut->reader_arready_o, "reader initial AR not accepted") != 0) return 1;
  tick(dut);

  dut->reader_arvalid_i = 0;
  dut->reader_enable_i = 0;
  dut->dma_arvalid_i = 1;
  dut->dma_araddr_i = 0x5000;
  dut->dma_arlen_i = 1;
  dut->dma_arsize_i = 3;
  dut->mem_arready_i = 1;
  eval(dut);
  if (expect(dut->dma_arready_o, "DMA not released when reader disabled") != 0) return 1;
  if (expect(dut->mem_araddr_o == 0x5000, "DMA addr mismatch after reader disable") != 0) return 1;
  tick(dut);
  return 0;
}

int run_test(int, char**) {
  auto* dut = new Vglobal_region_read_arbiter_v0_top;
  clear_inputs(dut);
  reset(dut);

  std::printf("  Test 1: DMA pass-through when reader is disabled... ");
  if (test_dma_passthrough(dut) != 0) return 1;
  std::printf("PASS\n");

  std::printf("  Test 2: reader priority and response hold... ");
  if (test_reader_priority_and_hold(dut) != 0) return 1;
  std::printf("PASS\n");

  std::printf("  Test 3: disabling reader releases channel... ");
  if (test_reader_disable_releases_channel(dut) != 0) return 1;
  std::printf("PASS\n");

  delete dut;
  std::printf("PASS: global_region_read_arbiter_v0 unit tests\n");
  return 0;
}
