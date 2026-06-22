#include <array>
#include <cstdint>
#include <cstdio>
#include <deque>

#include "verilated.h"
#include "Vdma_memory_tile_top.h"

static void eval_low(Vdma_memory_tile_top* dut) { dut->clk = 0; dut->eval(); }
static void posedge(Vdma_memory_tile_top* dut) { dut->clk = 1; dut->eval(); }
static void tick(Vdma_memory_tile_top* dut) { eval_low(dut); posedge(dut); }

static uint64_t get_packed64(const VlWide<8>& words, int pe) {
  return static_cast<uint64_t>(words[pe * 2]) | (static_cast<uint64_t>(words[pe * 2 + 1]) << 32);
}
static void set_packed64(VlWide<8>& words, int pe, uint64_t value) {
  words[pe * 2] = static_cast<uint32_t>(value);
  words[pe * 2 + 1] = static_cast<uint32_t>(value >> 32);
}
static void set_packed18(VlWide<3>& words, int pe, uint32_t value) {
  const int bit = pe * 18;
  const int wi = bit / 32;
  const int off = bit % 32;
  const uint64_t mask = 0x3FFFFULL;
  uint64_t cur = words[wi];
  if (off > 14) cur |= static_cast<uint64_t>(words[wi + 1]) << 32;
  cur &= ~(mask << off);
  cur |= (static_cast<uint64_t>(value & 0x3FFFFu) << off);
  words[wi] = static_cast<uint32_t>(cur);
  if (off > 14) words[wi + 1] = static_cast<uint32_t>(cur >> 32);
}

static void clear_inputs(Vdma_memory_tile_top* dut) {
  dut->desc_valid_i = 0;
  dut->desc_direction_i = 0;
  dut->desc_pe_id_i = 0;
  dut->desc_dram_addr_i = 0;
  dut->desc_spm_addr_i = 0;
  dut->desc_length_words_i = 0;
  dut->desc_tag_i = 0;
  dut->axi_arready_i = 1;
  dut->axi_rvalid_i = 0;
  dut->axi_rdata_i = 0;
  dut->axi_rlast_i = 1;
  dut->axi_awready_i = 1;
  dut->axi_wready_i = 1;
  dut->axi_bvalid_i = 1;
  dut->dbg_rd_valid_i = 0;
  dut->dbg_wr_valid_i = 0;
  for (int i = 0; i < 3; ++i) { dut->dbg_rd_addr_i[i] = 0; dut->dbg_wr_addr_i[i] = 0; }
  for (int i = 0; i < 8; ++i) { dut->dbg_rd_data_o[i] = 0; dut->dbg_wr_data_i[i] = 0; }
  dut->dbg_wr_wstrb_i = 0;
}

static void reset_dut(Vdma_memory_tile_top* dut) {
  dut->rst_n = 0;
  clear_inputs(dut);
  for (int i = 0; i < 5; ++i) tick(dut);
  dut->rst_n = 1;
  for (int i = 0; i < 2; ++i) tick(dut);
}

static void drive_desc(Vdma_memory_tile_top* dut, bool dir, int pe, uint32_t dram, uint32_t spm, uint16_t words, uint8_t tag) {
  dut->desc_valid_i = 1;
  dut->desc_direction_i = dir;
  dut->desc_pe_id_i = pe;
  dut->desc_dram_addr_i = dram;
  dut->desc_spm_addr_i = spm;
  dut->desc_length_words_i = words;
  dut->desc_tag_i = tag;
  for (int i = 0; i < 100; ++i) {
    eval_low(dut);
    if (dut->desc_ready_o) { posedge(dut); dut->desc_valid_i = 0; eval_low(dut); return; }
    posedge(dut);
  }
}

static uint64_t debug_read(Vdma_memory_tile_top* dut, int pe, uint32_t addr) {
  dut->dbg_rd_valid_i = (1u << pe);
  set_packed18(dut->dbg_rd_addr_i, pe, addr);
  eval_low(dut);
  posedge(dut);
  dut->dbg_rd_valid_i = 0;
  eval_low(dut);
  posedge(dut);
  eval_low(dut);
  return get_packed64(dut->dbg_rd_data_o, pe);
}

static void debug_write(Vdma_memory_tile_top* dut, int pe, uint32_t addr, uint64_t data) {
  dut->dbg_wr_valid_i = (1u << pe);
  set_packed18(dut->dbg_wr_addr_i, pe, addr);
  set_packed64(dut->dbg_wr_data_i, pe, data);
  dut->dbg_wr_wstrb_i = (0xFFu << (8 * pe));
  eval_low(dut);
  posedge(dut);
  dut->dbg_wr_valid_i = 0;
  eval_low(dut);
}

static int test_dma_load_into_real_spm(Vdma_memory_tile_top* dut) {
  printf("  Test 1: DMA load into PE2 SPM...");
  reset_dut(dut);
  drive_desc(dut, false, 2, 0x1000, 0x40, 4, 0x51);
  std::deque<uint64_t> data = {0x123456789ABCDEF0ULL, 0x0BADF00DCAFEBEEFULL};
  int done = 0;
  for (int cyc = 0; cyc < 200 && !done; ++cyc) {
    dut->axi_arready_i = 1;
    dut->axi_rvalid_i = !data.empty();
    dut->axi_rdata_i = data.empty() ? 0 : data.front();
    eval_low(dut);
    if (dut->done_valid_o) done = 1;
    int r_fire = dut->axi_rvalid_i && dut->axi_rready_o;
    posedge(dut);
    if (r_fire && !data.empty()) data.pop_front();
  }
  uint64_t a = debug_read(dut, 2, 0x40);
  uint64_t b = debug_read(dut, 2, 0x42);
  int pass = done && a == 0x123456789ABCDEF0ULL && b == 0x0BADF00DCAFEBEEFULL;
  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

static int test_dma_dump_from_real_spm(Vdma_memory_tile_top* dut) {
  printf("  Test 2: DMA dump from PE3 SPM...");
  reset_dut(dut);
  debug_write(dut, 3, 0x60, 0xAAAAAAAA55555555ULL);
  debug_write(dut, 3, 0x62, 0x1122334455667788ULL);
  drive_desc(dut, true, 3, 0x2000, 0x60, 4, 0x62);
  std::array<uint64_t, 2> seen{};
  std::array<uint32_t, 2> aw{};
  int writes = 0;
  int done = 0;
  for (int cyc = 0; cyc < 200 && !done; ++cyc) {
    dut->axi_awready_i = 1;
    dut->axi_wready_i = 1;
    dut->axi_bvalid_i = 1;
    eval_low(dut);
    if (dut->axi_awvalid_o && dut->axi_awready_i) aw[writes] = dut->axi_awaddr_o;
    if (dut->axi_wvalid_o && dut->axi_wready_i) seen[writes++] = dut->axi_wdata_o;
    if (dut->done_valid_o) done = 1;
    posedge(dut);
  }
  int pass = done && writes == 2 && aw[0] == 0x2000 && aw[1] == 0x2008 &&
             seen[0] == 0xAAAAAAAA55555555ULL && seen[1] == 0x1122334455667788ULL;
  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

int run_test(int, char**) {
  Vdma_memory_tile_top dut;
  int errors = 0;
  errors += test_dma_load_into_real_spm(&dut);
  errors += test_dma_dump_from_real_spm(&dut);
  if (errors == 0) printf("PASS: dma_memory_tile tests\n");
  else printf("FAIL: dma_memory_tile errors=%d\n", errors);
  return errors ? 1 : 0;
}
