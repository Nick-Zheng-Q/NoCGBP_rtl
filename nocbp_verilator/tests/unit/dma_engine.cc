#include <array>
#include <cstdint>
#include <cstdio>
#include <deque>

#include "verilated.h"
#include "Vdma_engine_top.h"

static void tick(Vdma_engine_top* dut) {
  dut->clk = 0; dut->eval();
  dut->clk = 1; dut->eval();
}

static void eval_low(Vdma_engine_top* dut) {
  dut->clk = 0;
  dut->eval();
}

static void posedge(Vdma_engine_top* dut) {
  dut->clk = 1;
  dut->eval();
}


static uint64_t get_packed64(const VlWide<8>& words, int pe) {
  uint64_t lo = words[pe * 2];
  uint64_t hi = words[pe * 2 + 1];
  return lo | (hi << 32);
}

static void set_packed64(VlWide<8>& words, int pe, uint64_t value) {
  words[pe * 2] = static_cast<uint32_t>(value & 0xFFFFFFFFULL);
  words[pe * 2 + 1] = static_cast<uint32_t>(value >> 32);
}

static uint32_t get_packed18(const VlWide<3>& words, int pe) {
  const int bit = pe * 18;
  const int wi = bit / 32;
  const int off = bit % 32;
  uint64_t v = static_cast<uint64_t>(words[wi]) >> off;
  if (off > 14) v |= static_cast<uint64_t>(words[wi + 1]) << (32 - off);
  return static_cast<uint32_t>(v & 0x3FFFFu);
}

static void reset_dut(Vdma_engine_top* dut) {
  dut->rst_n = 0;
  dut->desc_valid_i = 0;
  dut->desc_direction_i = 0;
  dut->desc_pe_id_i = 0;
  dut->desc_dram_addr_i = 0;
  dut->desc_spm_addr_i = 0;
  dut->desc_length_words_i = 0;
  dut->desc_tag_i = 0;
  dut->axi_arready_i = 1;
  dut->axi_rdata_i = 0;
  dut->axi_rvalid_i = 0;
  dut->axi_rlast_i = 1;
  dut->axi_awready_i = 1;
  dut->axi_wready_i = 1;
  dut->axi_bvalid_i = 0;
  dut->spm_rd_ready_i = 0;
  dut->spm_wr_ready_i = 0xF;
  for (int wi = 0; wi < 8; ++wi) dut->spm_rd_data_i[wi] = 0;
  for (int i = 0; i < 5; ++i) tick(dut);
  dut->rst_n = 1;
  for (int i = 0; i < 2; ++i) tick(dut);
}

static void drive_desc(Vdma_engine_top* dut, bool dir, int pe, uint32_t dram, uint32_t spm, uint16_t words, uint8_t tag) {
  dut->desc_valid_i = 1;
  dut->desc_direction_i = dir ? 1 : 0;
  dut->desc_pe_id_i = pe;
  dut->desc_dram_addr_i = dram;
  dut->desc_spm_addr_i = spm;
  dut->desc_length_words_i = words;
  dut->desc_tag_i = tag;
  for (int guard = 0; guard < 100; ++guard) {
    eval_low(dut);
    if (dut->desc_ready_o) {
      posedge(dut);
      dut->desc_valid_i = 0;
      eval_low(dut);
      return;
    }
    posedge(dut);
  }
  dut->desc_valid_i = 0;
}

static int test_load_to_spm(Vdma_engine_top* dut) {
  printf("  Test 1: DRAM to SPM load...");
  reset_dut(dut);
  drive_desc(dut, false, 2, 0x1000, 0x40, 5, 0xA1);

  std::deque<uint64_t> data = {0x1111222233334444ULL, 0x5555666677778888ULL, 0x9999AAAABBBBCCCCULL};
  std::array<uint64_t, 3> seen_data{};
  std::array<uint32_t, 3> seen_addr{};
  std::array<uint8_t, 3> seen_wstrb{};
  int writes = 0;
  int done = 0;
  for (int cyc = 0; cyc < 200 && !done; ++cyc) {
    dut->axi_arready_i = 1;
    dut->axi_rvalid_i = !data.empty();
    dut->axi_rdata_i = data.empty() ? 0 : data.front();
    dut->axi_rlast_i = 1;
    eval_low(dut);
    if ((dut->spm_wr_valid_o & (1u << 2)) && (dut->spm_wr_ready_i & (1u << 2))) {
      seen_addr[writes] = get_packed18(dut->spm_wr_addr_o, 2);
      seen_data[writes] = get_packed64(dut->spm_wr_data_o, 2);
      seen_wstrb[writes] = (dut->spm_wr_wstrb_o >> (8 * 2)) & 0xFF;
      writes++;
    }
    if (dut->done_valid_o) done = 1;
    int r_fire = dut->axi_rvalid_i && dut->axi_rready_o;
    posedge(dut);
    if (r_fire && !data.empty()) data.pop_front();
  }

  int pass = 1;
  if (!done || dut->done_tag_o != 0xA1 || dut->done_pe_id_o != 2) {
    fprintf(stderr, "\n    load done/tag/pe fail done=%d tag=0x%02x pe=%u", done, dut->done_tag_o, dut->done_pe_id_o);
    pass = 0;
  }
  if (writes != 3) { fprintf(stderr, "\n    load writes=%d expected=3", writes); pass = 0; }
  if (seen_addr[0] != 0x40 || seen_addr[1] != 0x42 || seen_addr[2] != 0x44) {
    fprintf(stderr, "\n    load addr=[0x%x,0x%x,0x%x]", seen_addr[0], seen_addr[1], seen_addr[2]);
    pass = 0;
  }
  if (seen_data[0] != 0x1111222233334444ULL || seen_data[1] != 0x5555666677778888ULL || seen_data[2] != 0x9999AAAABBBBCCCCULL) {
    fprintf(stderr, "\n    load data=[0x%016llx,0x%016llx,0x%016llx]", (unsigned long long)seen_data[0], (unsigned long long)seen_data[1], (unsigned long long)seen_data[2]);
    pass = 0;
  }
  if (seen_wstrb[0] != 0xFF || seen_wstrb[1] != 0xFF || seen_wstrb[2] != 0x0F) {
    fprintf(stderr, "\n    load wstrb=[0x%02x,0x%02x,0x%02x]", seen_wstrb[0], seen_wstrb[1], seen_wstrb[2]);
    pass = 0;
  }
  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

static int test_dump_to_dram(Vdma_engine_top* dut) {
  printf("  Test 2: SPM to DRAM dump...");
  reset_dut(dut);
  drive_desc(dut, true, 1, 0x2000, 0x80, 4, 0xB2);

  std::array<uint64_t, 2> spm_data = {0x0102030405060708ULL, 0x1112131415161718ULL};
  std::array<uint32_t, 2> awaddr{};
  std::array<uint64_t, 2> wdata{};
  std::array<uint8_t, 2> wstrb{};
  int reads = 0;
  int writes = 0;
  int done = 0;

  for (int cyc = 0; cyc < 200 && !done; ++cyc) {
    dut->axi_awready_i = 1;
    dut->axi_wready_i = 1;
    dut->axi_bvalid_i = 1;
    dut->spm_rd_ready_i = 0;
    eval_low(dut);
    if ((dut->spm_rd_valid_o & (1u << 1)) && reads < 2) {
      dut->spm_rd_ready_i = (1u << 1);
      set_packed64(dut->spm_rd_data_i, 1, spm_data[reads]);
      eval_low(dut);
    }
    int rd_fire = (dut->spm_rd_valid_o & (1u << 1)) && (dut->spm_rd_ready_i & (1u << 1));
    if (dut->axi_awvalid_o && dut->axi_awready_i) {
      awaddr[writes] = dut->axi_awaddr_o;
    }
    if (dut->axi_wvalid_o && dut->axi_wready_i) {
      wdata[writes] = dut->axi_wdata_o;
      wstrb[writes] = dut->axi_wstrb_o;
      writes++;
    }
    if (dut->done_valid_o) done = 1;
    posedge(dut);
    if (rd_fire && reads < 2) reads++;
  }

  int pass = 1;
  if (!done || dut->done_tag_o != 0xB2 || dut->done_pe_id_o != 1) {
    fprintf(stderr, "\n    dump done/tag/pe fail done=%d tag=0x%02x pe=%u", done, dut->done_tag_o, dut->done_pe_id_o);
    pass = 0;
  }
  if (reads != 2 || writes != 2) { fprintf(stderr, "\n    dump reads=%d writes=%d", reads, writes); pass = 0; }
  if (awaddr[0] != 0x2000 || awaddr[1] != 0x2008) { fprintf(stderr, "\n    dump awaddr=[0x%x,0x%x]", awaddr[0], awaddr[1]); pass = 0; }
  if (wdata[0] != spm_data[0] || wdata[1] != spm_data[1]) {
    fprintf(stderr, "\n    dump wdata=[0x%016llx,0x%016llx]", (unsigned long long)wdata[0], (unsigned long long)wdata[1]);
    pass = 0;
  }
  if (wstrb[0] != 0xFF || wstrb[1] != 0xFF) { fprintf(stderr, "\n    dump wstrb=[0x%02x,0x%02x]", wstrb[0], wstrb[1]); pass = 0; }
  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

static int test_zero_length(Vdma_engine_top* dut) {
  printf("  Test 3: Zero length descriptor...");
  reset_dut(dut);
  drive_desc(dut, false, 3, 0x3000, 0x100, 0, 0xC3);
  int done = 0;
  for (int i = 0; i < 20 && !done; ++i) {
    eval_low(dut);
    if (dut->done_valid_o) done = 1;
    posedge(dut);
  }
  int pass = done && dut->done_tag_o == 0xC3 && dut->done_pe_id_o == 3;
  if (!pass) fprintf(stderr, "\n    zero done=%d tag=0x%02x pe=%u", done, dut->done_tag_o, dut->done_pe_id_o);
  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}


static int test_load_with_backpressure(Vdma_engine_top* dut) {
  printf("  Test 4: Load with AXI/SPM backpressure...");
  reset_dut(dut);
  drive_desc(dut, false, 0, 0x4000, 0x120, 3, 0xD4);

  std::deque<uint64_t> data = {0xAAAABBBBCCCCDDDDULL, 0x1111222233334444ULL};
  std::array<uint64_t, 2> seen_data{};
  std::array<uint8_t, 2> seen_wstrb{};
  int writes = 0;
  int done = 0;
  for (int cyc = 0; cyc < 200 && !done; ++cyc) {
    dut->axi_arready_i = (cyc % 3) != 0;
    dut->spm_wr_ready_i = ((cyc % 4) == 1) ? 0xE : 0xF; // sometimes PE0 not ready
    dut->axi_rvalid_i = !data.empty() && ((cyc % 5) != 2);
    dut->axi_rdata_i = data.empty() ? 0 : data.front();
    dut->axi_rlast_i = 1;
    eval_low(dut);
    if ((dut->spm_wr_valid_o & 1u) && (dut->spm_wr_ready_i & 1u)) {
      seen_data[writes] = get_packed64(dut->spm_wr_data_o, 0);
      seen_wstrb[writes] = dut->spm_wr_wstrb_o & 0xFF;
      writes++;
    }
    if (dut->done_valid_o) done = 1;
    int r_fire = dut->axi_rvalid_i && dut->axi_rready_o;
    posedge(dut);
    if (r_fire && !data.empty()) data.pop_front();
  }

  int pass = 1;
  if (!done || dut->done_tag_o != 0xD4) { fprintf(stderr, "\n    bp done=%d tag=0x%02x", done, dut->done_tag_o); pass = 0; }
  if (writes != 2) { fprintf(stderr, "\n    bp writes=%d", writes); pass = 0; }
  if (seen_data[0] != 0xAAAABBBBCCCCDDDDULL || seen_data[1] != 0x1111222233334444ULL) pass = 0;
  if (seen_wstrb[0] != 0xFF || seen_wstrb[1] != 0x0F) { fprintf(stderr, "\n    bp wstrb=[0x%02x,0x%02x]", seen_wstrb[0], seen_wstrb[1]); pass = 0; }
  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

static int test_four_pe_descriptors(Vdma_engine_top* dut) {
  printf("  Test 5: Four PE sequential descriptors...");
  reset_dut(dut);
  int pass = 1;
  for (int pe = 0; pe < 4; ++pe) {
    drive_desc(dut, false, pe, 0x5000 + pe * 0x100, 0x180 + pe * 0x10, 2, 0xE0 + pe);
    uint64_t data = 0x1000000000000000ULL | static_cast<uint64_t>(pe);
    int done = 0;
    int writes = 0;
    for (int cyc = 0; cyc < 80 && !done; ++cyc) {
      dut->axi_arready_i = 1;
      dut->spm_wr_ready_i = 0xF;
      dut->axi_rvalid_i = writes == 0;
      dut->axi_rdata_i = data;
      dut->axi_rlast_i = 1;
      eval_low(dut);
      if ((dut->spm_wr_valid_o & (1u << pe)) && (dut->spm_wr_ready_i & (1u << pe))) {
        if (get_packed18(dut->spm_wr_addr_o, pe) != static_cast<uint32_t>(0x180 + pe * 0x10)) pass = 0;
        if (get_packed64(dut->spm_wr_data_o, pe) != data) pass = 0;
        writes++;
      }
      if (dut->done_valid_o) {
        if (dut->done_tag_o != static_cast<uint8_t>(0xE0 + pe) || dut->done_pe_id_o != pe) pass = 0;
        done = 1;
      }
      int r_fire = dut->axi_rvalid_i && dut->axi_rready_o;
      posedge(dut);
      (void)r_fire;
    }
    if (!done || writes != 1) pass = 0;
  }
  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

int run_test(int, char**) {
  Verilated::traceEverOn(false);
  Vdma_engine_top dut;
  int errors = 0;
  errors += test_load_to_spm(&dut);
  errors += test_dump_to_dram(&dut);
  errors += test_zero_length(&dut);
  errors += test_load_with_backpressure(&dut);
  errors += test_four_pe_descriptors(&dut);
  if (errors == 0) {
    printf("PASS: dma_engine unit tests\n");
  } else {
    printf("FAIL: dma_engine unit tests errors=%d\n", errors);
  }
  return errors ? 1 : 0;
}
