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

static uint32_t get_packed_spm_addr(uint64_t packed, int pe) {
  constexpr int kSpmAddrWidth = 14;
  return static_cast<uint32_t>((packed >> (pe * kSpmAddrWidth)) & 0x3FFFu);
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
    dut->axi_rlast_i = data.size() == 1;
    eval_low(dut);
    if ((dut->spm_wr_valid_o & (1u << 2)) && (dut->spm_wr_ready_i & (1u << 2))) {
      seen_addr[writes] = get_packed_spm_addr(dut->spm_wr_addr_o, 2);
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
  printf("  Test 2: Bursted SPM to DRAM dump with backpressure...");
  reset_dut(dut);
  drive_desc(dut, true, 1, 0x2030, 0x80, 17, 0xB2);

  std::array<uint64_t, 9> spm_data{};
  for (int beat = 0; beat < 9; ++beat) {
    spm_data[beat] = 0x0102030405060708ULL + static_cast<uint64_t>(beat);
  }
  std::array<uint32_t, 2> awaddr{};
  std::array<uint8_t, 2> awlen{};
  std::array<uint64_t, 9> wdata{};
  std::array<uint8_t, 9> wstrb{};
  std::array<bool, 9> wlast{};
  int aw_count = 0;
  int reads = 0;
  int writes = 0;
  int done = 0;
  bool stalled_w = false;
  uint64_t held_wdata = 0;
  uint8_t held_wstrb = 0;
  bool held_wlast = false;
  bool spm_request_pending = false;
  uint32_t spm_request_addr = 0;

  for (int cyc = 0; cyc < 400 && !done; ++cyc) {
    dut->axi_awready_i = (cyc & 3) != 1;
    dut->axi_wready_i = (cyc & 3) != 2;
    dut->axi_bvalid_i = 1;
    dut->spm_rd_ready_i = 0;
    const bool spm_response = spm_request_pending && (cyc & 3) != 0;
    if (spm_response) {
      const uint32_t beat = (spm_request_addr - 0x80u) / 2u;
      dut->spm_rd_ready_i = (1u << 1);
      set_packed64(dut->spm_rd_data_i, 1, spm_data[beat]);
    }
    eval_low(dut);
    const bool next_spm_request = dut->spm_rd_valid_o & (1u << 1);
    const uint32_t next_spm_addr =
        get_packed_spm_addr(dut->spm_rd_addr_o, 1);
    if (dut->axi_awvalid_o && dut->axi_awready_i) {
      if (aw_count < 2) {
        awaddr[aw_count] = dut->axi_awaddr_o;
        awlen[aw_count] = dut->axi_awlen_o;
      }
      ++aw_count;
    }
    if (stalled_w && (!dut->axi_wvalid_o || dut->axi_wdata_o != held_wdata ||
                      dut->axi_wstrb_o != held_wstrb ||
                      bool(dut->axi_wlast_o) != held_wlast)) {
      fprintf(stderr, "\n    W payload changed under backpressure");
      done = -1;
      break;
    }
    if (dut->axi_wvalid_o && dut->axi_wready_i) {
      if (writes < 9) {
        wdata[writes] = dut->axi_wdata_o;
        wstrb[writes] = dut->axi_wstrb_o;
        wlast[writes] = dut->axi_wlast_o;
      }
      writes++;
    }
    stalled_w = dut->axi_wvalid_o && !dut->axi_wready_i;
    if (stalled_w) {
      held_wdata = dut->axi_wdata_o;
      held_wstrb = dut->axi_wstrb_o;
      held_wlast = dut->axi_wlast_o;
    }
    if (dut->done_valid_o) done = 1;
    posedge(dut);
    if (spm_response && reads < 9) reads++;
    spm_request_pending = next_spm_request;
    spm_request_addr = next_spm_addr;
  }

  int pass = 1;
  if (done != 1 || dut->done_tag_o != 0xB2 || dut->done_pe_id_o != 1) {
    fprintf(stderr, "\n    dump done/tag/pe fail done=%d tag=0x%02x pe=%u", done, dut->done_tag_o, dut->done_pe_id_o);
    pass = 0;
  }
  if (reads != 9 || writes != 9 || aw_count != 2) {
    fprintf(stderr, "\n    dump reads=%d writes=%d aw=%d", reads, writes, aw_count);
    pass = 0;
  }
  if (awaddr != std::array<uint32_t, 2>{0x2030, 0x2040} ||
      awlen != std::array<uint8_t, 2>{1, 6}) {
    fprintf(stderr, "\n    dump aw=[0x%x/%u,0x%x/%u]", awaddr[0], awlen[0],
            awaddr[1], awlen[1]);
    pass = 0;
  }
  for (int beat = 0; beat < 9; ++beat) {
    if (wdata[beat] != spm_data[beat] ||
        wstrb[beat] != (beat == 8 ? 0x0F : 0xFF) ||
        wlast[beat] != (beat == 1 || beat == 8)) {
      fprintf(stderr, "\n    dump beat=%d data=0x%016llx strobe=0x%02x last=%u",
              beat, (unsigned long long)wdata[beat], wstrb[beat], wlast[beat]);
      pass = 0;
      break;
    }
  }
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
    dut->axi_rlast_i = data.size() == 1;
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
        if (get_packed_spm_addr(dut->spm_wr_addr_o, pe) != static_cast<uint32_t>(0x180 + pe * 0x10)) pass = 0;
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

static int test_multiple_outstanding_bursts(Vdma_engine_top* dut) {
  printf("  Test 6: Multiple outstanding load bursts...");
  reset_dut(dut);
  drive_desc(dut, false, 3, 0x6018, 0x200, 34, 0xF6);

  std::array<uint32_t, 3> seen_araddr{};
  std::array<uint8_t, 3> seen_arlen{};
  std::array<uint64_t, 17> seen_data{};
  int ar_count = 0;
  int r_index = 0;
  int writes = 0;
  int done = 0;
  int done_error = 0;
  bool address_mismatch = false;

  for (int cyc = 0; cyc < 300 && !done; ++cyc) {
    dut->axi_arready_i = 1;
    dut->spm_wr_ready_i = 0xF;

    // Do not return data until all three requests are accepted. This proves
    // that address issue is decoupled from the ordered response stream.
    dut->axi_rvalid_i = (ar_count == 3) && (r_index < 17);
    dut->axi_rdata_i = 0xA000000000000000ULL | static_cast<uint64_t>(r_index);
    dut->axi_rlast_i = (r_index == 4) || (r_index == 12) || (r_index == 16);

    eval_low(dut);
    const bool ar_fire = dut->axi_arvalid_o && dut->axi_arready_i;
    const bool r_fire = dut->axi_rvalid_i && dut->axi_rready_o;
    if (ar_fire && ar_count < 3) {
      seen_araddr[ar_count] = dut->axi_araddr_o;
      seen_arlen[ar_count] = dut->axi_arlen_o;
      ++ar_count;
    }
    if ((dut->spm_wr_valid_o & (1u << 3)) &&
        (dut->spm_wr_ready_i & (1u << 3))) {
      if (writes < 17) {
        seen_data[writes] = get_packed64(dut->spm_wr_data_o, 3);
        if (get_packed_spm_addr(dut->spm_wr_addr_o, 3) !=
            static_cast<uint32_t>(0x200 + 2 * writes)) {
          fprintf(stderr, "\n    burst SPM address mismatch at beat %d", writes);
          address_mismatch = true;
        }
      }
      ++writes;
    }
    if (dut->done_valid_o) {
      done = 1;
      done_error = dut->error_o;
    }
    posedge(dut);
    if (r_fire) ++r_index;
  }

  int pass = 1;
  if (address_mismatch) pass = 0;
  const std::array<uint32_t, 3> expected_araddr = {0x6018, 0x6040, 0x6080};
  const std::array<uint8_t, 3> expected_arlen = {4, 7, 3};
  if (ar_count != 3 || seen_araddr != expected_araddr || seen_arlen != expected_arlen) {
    fprintf(stderr,
            "\n    burst AR count=%d addr=[0x%x,0x%x,0x%x] len=[%u,%u,%u]",
            ar_count, seen_araddr[0], seen_araddr[1], seen_araddr[2],
            seen_arlen[0], seen_arlen[1], seen_arlen[2]);
    pass = 0;
  }
  if (!done || done_error || dut->done_tag_o != 0xF6 || dut->done_pe_id_o != 3 ||
      r_index != 17 || writes != 17) {
    fprintf(stderr,
            "\n    burst completion done=%d error=%d tag=0x%02x pe=%u r=%d writes=%d",
            done, done_error, dut->done_tag_o, dut->done_pe_id_o, r_index, writes);
    pass = 0;
  }
  for (int i = 0; i < 17; ++i) {
    const uint64_t expected = 0xA000000000000000ULL | static_cast<uint64_t>(i);
    if (seen_data[i] != expected) {
      fprintf(stderr, "\n    burst data mismatch at beat %d", i);
      pass = 0;
      break;
    }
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
  errors += test_multiple_outstanding_bursts(&dut);
  if (errors == 0) {
    printf("PASS: dma_engine unit tests\n");
  } else {
    printf("FAIL: dma_engine unit tests errors=%d\n", errors);
  }
  return errors ? 1 : 0;
}
