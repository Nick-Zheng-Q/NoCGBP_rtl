#include <cstdio>
#include <cstdint>
#include <map>
#include <vector>
#include "Vglobal_region_descriptor_reader_v0_top.h"

static uint64_t g_cycle = 0;

struct Entry {
  uint8_t kind;
  uint8_t pe;
  uint8_t tag;
  uint8_t chunk;
  uint16_t words;
  uint16_t spm;
  uint32_t dram;
  uint64_t data;
  uint64_t mask;
};

static uint64_t pack_word0(const Entry& e) {
  return uint64_t(e.kind & 0x3u)
       | (uint64_t(e.pe & 0x3u) << 2)
       | (uint64_t(e.tag) << 4)
       | (uint64_t(e.chunk) << 12)
       | (uint64_t(e.words) << 20)
       | (uint64_t(e.spm) << 36);
}

static void clear_inputs(Vglobal_region_descriptor_reader_v0_top* dut) {
  dut->clear_i = 0;
  dut->start_valid_i = 0;
  dut->use_header_i = 0;
  dut->desc_base_addr_i = 0;
  dut->desc_count_i = 0;
  dut->start_pe_mask_i = 0;
  dut->start_k_local_i = 0;
  dut->axi_arready_i = 1;
  dut->axi_rdata_i = 0;
  dut->axi_rvalid_i = 0;
  dut->walker_entry_ready_i = 1;
  dut->walker_start_ready_i = 1;
  dut->walker_done_valid_i = 0;
  dut->walker_overflow_i = 0;
  dut->walker_region_error_i = 0;
}

static void tick(Vglobal_region_descriptor_reader_v0_top* dut) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  ++g_cycle;
}

static void reset(Vglobal_region_descriptor_reader_v0_top* dut) {
  dut->rst_n = 0;
  for (int i = 0; i < 5; ++i) tick(dut);
  dut->rst_n = 1;
  tick(dut);
}

static int start_reader(Vglobal_region_descriptor_reader_v0_top* dut, uint32_t base, uint16_t count, bool use_header=false) {
  dut->start_valid_i = 1;
  dut->use_header_i = use_header ? 1 : 0;
  dut->desc_base_addr_i = base;
  dut->desc_count_i = count;
  dut->start_pe_mask_i = use_header ? 0 : 0xD;
  dut->start_k_local_i = use_header ? 0 : 2;
  for (int i = 0; i < 20; ++i) {
    if (dut->start_ready_o) {
      tick(dut);
      dut->start_valid_i = 0;
      dut->use_header_i = 0;
      dut->eval();
      return 0;
    }
    tick(dut);
  }
  dut->start_valid_i = 0;
  dut->use_header_i = 0;
  std::printf("FAIL: reader start timeout\n");
  return 1;
}

static bool entry_matches(Vglobal_region_descriptor_reader_v0_top* dut, const Entry& e) {
  return dut->walker_entry_kind_o == e.kind &&
         dut->walker_entry_pe_o == e.pe &&
         dut->walker_entry_tag_o == e.tag &&
         dut->walker_entry_chunk_idx_o == e.chunk &&
         dut->walker_entry_length_words_o == e.words &&
         dut->walker_entry_spm_addr_o == e.spm &&
         dut->walker_entry_dram_addr_o == e.dram &&
         dut->walker_entry_chunk_data_o == e.data &&
         dut->walker_entry_chunk_mask_o == e.mask;
}

static int run_descriptor_case(Vglobal_region_descriptor_reader_v0_top* dut,
                               bool use_header,
                               const char* label,
                               const std::vector<Entry>* custom_entries = nullptr,
                               bool apply_backpressure = false) {
  const uint32_t base = 0x4000;
  const uint32_t header = 0x3000;
  std::vector<Entry> default_entries = {
    {0, 0, 0x80, 0, 16, 0x0200, 0x100000, 0, 0},
    {2, 1, 0x00, 3, 0,  0x0000, 0,        0x5, 0x5},
    {1, 2, 0x41, 0, 12, 0x0300, 0x200000, 0, 0},
  };
  const std::vector<Entry>& entries = custom_entries ? *custom_entries : default_entries;
  const uint16_t entry_count = uint16_t(entries.size());
  std::map<uint32_t, uint64_t> mem;
  for (uint32_t i = 0; i < entries.size(); ++i) {
    uint32_t a = base + i * 32;
    mem[a + 0] = pack_word0(entries[i]);
    mem[a + 8] = entries[i].dram;
    mem[a + 16] = entries[i].data;
    mem[a + 24] = entries[i].mask;
  }
  if (use_header) {
    mem[header + 0] = uint64_t(0x5248u) | (uint64_t(1) << 16) | (uint64_t(entry_count) << 32);
    mem[header + 8] = uint64_t(base) | (uint64_t(0xD) << 32) | (uint64_t(2) << 36);
  }

  if (start_reader(dut, use_header ? header : base, use_header ? 0 : entry_count, use_header) != 0) return 1;
  std::vector<uint32_t> expected_addrs;
  if (use_header) {
    expected_addrs.push_back(header + 0);
    expected_addrs.push_back(header + 8);
  }
  for (uint32_t i = 0; i < entries.size(); ++i) {
    const uint32_t a = base + i * 32;
    expected_addrs.push_back(a + 0);
    expected_addrs.push_back(a + 8);
    expected_addrs.push_back(a + 16);
    expected_addrs.push_back(a + 24);
  }
  size_t expected_idx = 0;
  int entry_seen = 0;
  bool start_seen = false;
  bool done_seen = false;
  bool pending_r = false;
  uint64_t pending_data = 0;

  for (int cyc = 0; cyc < 800; ++cyc) {
    if (apply_backpressure) {
      dut->axi_arready_i = ((cyc % 5) != 1) ? 1 : 0;
      dut->walker_entry_ready_i = ((cyc % 7) != 2) ? 1 : 0;
      dut->walker_start_ready_i = ((cyc % 6) != 3) ? 1 : 0;
    } else {
      dut->axi_arready_i = 1;
      dut->walker_entry_ready_i = 1;
      dut->walker_start_ready_i = 1;
    }
    dut->axi_rvalid_i = pending_r ? 1 : 0;
    dut->axi_rdata_i = pending_data;

    if (dut->walker_entry_valid_o && dut->walker_entry_ready_i) {
      if (entry_seen >= int(entries.size()) || !entry_matches(dut, entries[entry_seen])) {
        std::printf("FAIL: %s emitted entry %d mismatch kind=%u pe=%u dram=0x%x spm=0x%x words=%u data=0x%llx mask=0x%llx\n",
                    label, entry_seen, unsigned(dut->walker_entry_kind_o), unsigned(dut->walker_entry_pe_o),
                    unsigned(dut->walker_entry_dram_addr_o), unsigned(dut->walker_entry_spm_addr_o),
                    unsigned(dut->walker_entry_length_words_o),
                    (unsigned long long)dut->walker_entry_chunk_data_o,
                    (unsigned long long)dut->walker_entry_chunk_mask_o);
        return 1;
      }
      ++entry_seen;
    }

    if (dut->walker_start_valid_o && dut->walker_start_ready_i) {
      start_seen = true;
      if (dut->walker_start_pe_mask_o != 0xD || dut->walker_start_k_local_o != 2) {
        std::printf("FAIL: %s walker start payload mismatch mask=0x%x k=%u\n",
                    label, unsigned(dut->walker_start_pe_mask_o), unsigned(dut->walker_start_k_local_o));
        return 1;
      }
      tick(dut);
      pending_r = false;
      dut->axi_rvalid_i = 0;
      dut->walker_done_valid_i = 1;
      tick(dut);
      dut->walker_done_valid_i = 0;
      continue;
    }

    if (dut->done_valid_o) {
      done_seen = true;
      if (entry_seen != int(entries.size()) || !start_seen || dut->issued_entry_count_o != entry_count || dut->walker_error_o) {
        std::printf("FAIL: %s final state entries=%d start=%d issued=%u err=%u\n",
                    label, entry_seen, start_seen, unsigned(dut->issued_entry_count_o), unsigned(dut->walker_error_o));
        return 1;
      }
      tick(dut);
      break;
    }

    bool ar_fire = dut->axi_arvalid_o && dut->axi_arready_i;
    if (ar_fire) {
      if (expected_idx >= expected_addrs.size() || dut->axi_araddr_o != expected_addrs[expected_idx]) {
        const uint32_t exp = (expected_idx < expected_addrs.size()) ? expected_addrs[expected_idx] : 0xffffffffu;
        std::printf("FAIL: %s read address mismatch expected=0x%x actual=0x%x idx=%zu\n",
                    label, exp, unsigned(dut->axi_araddr_o), expected_idx);
        return 1;
      }
      pending_r = true;
      pending_data = mem[expected_addrs[expected_idx]];
      ++expected_idx;
    } else if (dut->axi_rvalid_i && dut->axi_rready_o) {
      pending_r = false;
    }

    tick(dut);
  }

  if (!done_seen) {
    std::printf("FAIL: %s reader did not complete\n", label);
    return 1;
  }
  return 0;
}

static int run_nominal(Vglobal_region_descriptor_reader_v0_top* dut) {
  return run_descriptor_case(dut, false, "flat descriptor table");
}

static int run_header(Vglobal_region_descriptor_reader_v0_top* dut) {
  dut->clear_i = 1;
  tick(dut);
  dut->clear_i = 0;
  return run_descriptor_case(dut, true, "run header");
}

static int run_region_dma_case(Vglobal_region_descriptor_reader_v0_top* dut) {
  dut->clear_i = 1;
  tick(dut);
  dut->clear_i = 0;
  std::vector<Entry> entries = {
    // Static region image load.
    {0, 0, 0x10, 0, 64, 0x0200, 0x00100000, 0, 0},
    // Explicit dynamic loads: variable eta/lambda and old opposite factor message.
    {0, 0, 0x11, 0, 2,  0x2400, 0x00300000, 0, 0},
    {0, 1, 0x12, 0, 2,  0x2848, 0x00200000, 0, 0},
    // Factor and variable bitmap chunks.
    {2, 0, 0x00, 0, 0,  0x0000, 0,          0x0000000000000003ull, 0x0000000000000003ull},
    {3, 1, 0x00, 0, 0,  0x0000, 0,          0x0000000000000005ull, 0x0000000000000005ull},
    // Explicit persistent-result stores: directed message and core variable state.
    {1, 0, 0x21, 0, 2,  0x2800, 0x00210000, 0, 0},
    {1, 1, 0x22, 0, 4,  0x2400, 0x00310000, 0, 0},
  };
  return run_descriptor_case(dut, true, "dynamic load and persistent result descriptors", &entries, true);
}

static int run_error(Vglobal_region_descriptor_reader_v0_top* dut) {
  dut->clear_i = 1;
  tick(dut);
  dut->clear_i = 0;
  if (start_reader(dut, 0x8000, 0) != 0) return 1;
  for (int cyc = 0; cyc < 80; ++cyc) {
    if (dut->walker_start_valid_o && dut->walker_start_ready_i) {
      tick(dut);
      dut->walker_region_error_i = 1;
      dut->walker_done_valid_i = 1;
      tick(dut);
      dut->walker_done_valid_i = 0;
      dut->walker_region_error_i = 0;
      continue;
    }
    if (dut->done_valid_o) {
      if (!dut->walker_error_o) {
        std::printf("FAIL: expected walker_error_o\n");
        return 1;
      }
      tick(dut);
      return 0;
    }
    tick(dut);
  }
  std::printf("FAIL: error test timeout\n");
  return 1;
}

int run_test(int, char**) {
  auto* dut = new Vglobal_region_descriptor_reader_v0_top;
  clear_inputs(dut);
  reset(dut);

  std::printf("  Test 1: DRAM descriptor beats are decoded into walker entries... ");
  if (run_nominal(dut) != 0) return 1;
  std::printf("PASS\n");

  std::printf("  Test 2: DRAM run header supplies descriptor table and start payload... ");
  if (run_header(dut) != 0) return 1;
  std::printf("PASS\n");

  std::printf("  Test 3: dynamic-load and persistent-result descriptors tolerate backpressure... ");
  if (run_region_dma_case(dut) != 0) return 1;
  std::printf("PASS\n");

  std::printf("  Test 4: downstream walker error propagates... ");
  if (run_error(dut) != 0) return 1;
  std::printf("PASS\n");

  delete dut;
  std::printf("PASS: global_region_descriptor_reader_v0 unit tests\n");
  return 0;
}
