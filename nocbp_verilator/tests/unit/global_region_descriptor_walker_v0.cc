#include <cstdio>
#include <cstdint>
#include "Vglobal_region_descriptor_walker_v0_top.h"

static uint64_t g_cycle = 0;

static constexpr uint8_t ENTRY_LOAD_DMA = 0;
static constexpr uint8_t ENTRY_STORE_DMA = 1;
static constexpr uint8_t ENTRY_FACTOR_BITMAP = 2;
static constexpr uint8_t ENTRY_VAR_BITMAP = 3;

struct Entry {
  uint8_t kind;
  uint8_t pe;
  uint32_t dram;
  uint16_t spm;
  uint16_t words;
  uint8_t tag;
  uint8_t chunk;
  uint64_t data;
};

static void clear_inputs(Vglobal_region_descriptor_walker_v0_top* dut) {
  dut->clear_i = 0;
  dut->host_entry_valid_i = 0;
  dut->host_entry_kind_i = 0;
  dut->host_entry_pe_i = 0;
  dut->host_entry_dram_addr_i = 0;
  dut->host_entry_spm_addr_i = 0;
  dut->host_entry_length_words_i = 0;
  dut->host_entry_tag_i = 0;
  dut->host_entry_chunk_idx_i = 0;
  dut->host_entry_chunk_data_i = 0;
  dut->host_entry_chunk_mask_i = 0;
  dut->start_valid_i = 0;
  dut->start_pe_mask_i = 0;
  dut->start_k_local_i = 0;
  dut->gs_desc_ready_i = 1;
  dut->grc_chunk_ready_i = 1;
  dut->grc_start_ready_i = 1;
  dut->grc_done_valid_i = 0;
  dut->grc_overflow_i = 0;
  dut->grc_dma_error_i = 0;
}

static void tick(Vglobal_region_descriptor_walker_v0_top* dut) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  ++g_cycle;
}

static void reset(Vglobal_region_descriptor_walker_v0_top* dut) {
  dut->rst_n = 0;
  for (int i = 0; i < 5; ++i) tick(dut);
  dut->rst_n = 1;
  tick(dut);
}

static int push_entry(Vglobal_region_descriptor_walker_v0_top* dut, const Entry& e) {
  dut->host_entry_valid_i = 1;
  dut->host_entry_kind_i = e.kind;
  dut->host_entry_pe_i = e.pe;
  dut->host_entry_dram_addr_i = e.dram;
  dut->host_entry_spm_addr_i = e.spm;
  dut->host_entry_length_words_i = e.words;
  dut->host_entry_tag_i = e.tag;
  dut->host_entry_chunk_idx_i = e.chunk;
  dut->host_entry_chunk_data_i = e.data;
  dut->host_entry_chunk_mask_i = e.data;
  for (int i = 0; i < 20; ++i) {
    if (dut->host_entry_ready_o) {
      tick(dut);
      dut->host_entry_valid_i = 0;
      dut->eval();
      return 0;
    }
    tick(dut);
  }
  dut->host_entry_valid_i = 0;
  std::printf("FAIL: descriptor entry push timeout kind=%u pe=%u\n", e.kind, e.pe);
  return 1;
}

static int start_walk(Vglobal_region_descriptor_walker_v0_top* dut) {
  dut->start_valid_i = 1;
  dut->start_pe_mask_i = 0xB;
  dut->start_k_local_i = 3;
  for (int i = 0; i < 20; ++i) {
    if (dut->start_ready_o) {
      tick(dut);
      dut->start_valid_i = 0;
      dut->eval();
      return 0;
    }
    tick(dut);
  }
  dut->start_valid_i = 0;
  std::printf("FAIL: walker start timeout\n");
  return 1;
}

static int run_nominal(Vglobal_region_descriptor_walker_v0_top* dut) {
  Entry entries[] = {
    {ENTRY_LOAD_DMA,      0, 0x1000, 0x0200, 16, 0x80, 0, 0},
    {ENTRY_FACTOR_BITMAP, 1, 0,      0,      0,  0,    2, 0x0000000000000005ull},
    {ENTRY_STORE_DMA,     2, 0x2000, 0x0300, 12, 0x41, 0, 0},
    {ENTRY_VAR_BITMAP,    3, 0,      0,      0,  0,    1, 0x0000000000000008ull},
    {ENTRY_FACTOR_BITMAP, 0, 0,      0,      0,  0,    0, 0x0000000000000003ull},
  };
  for (const auto& e : entries) {
    if (push_entry(dut, e) != 0) return 1;
  }
  if (dut->loaded_entry_count_o != 5) {
    std::printf("FAIL: loaded entry count expected 5 actual %u\n", unsigned(dut->loaded_entry_count_o));
    return 1;
  }
  if (start_walk(dut) != 0) return 1;

  bool gs_clear_seen = false;
  bool grc_clear_seen = false;
  int dma_seen = 0;
  int chunk_seen = 0;
  bool start_seen = false;
  bool done_seen = false;

  for (int cyc = 0; cyc < 200; ++cyc) {
    if (dut->gs_dma_clear_o) gs_clear_seen = true;
    if (dut->grc_clear_o) grc_clear_seen = true;

    if (dut->gs_desc_valid_o && dut->gs_desc_ready_i) {
      if (dma_seen == 0) {
        if (dut->gs_desc_direction_o != 0 || dut->gs_desc_pe_id_o != 0 ||
            dut->gs_desc_dram_addr_o != 0x1000 || dut->gs_desc_spm_addr_o != 0x0200 ||
            dut->gs_desc_length_words_o != 16 || dut->gs_desc_tag_o != 0x80) {
          std::printf("FAIL: first DMA descriptor mismatch\n");
          return 1;
        }
      } else if (dma_seen == 1) {
        if (dut->gs_desc_direction_o != 1 || dut->gs_desc_pe_id_o != 2 ||
            dut->gs_desc_dram_addr_o != 0x2000 || dut->gs_desc_spm_addr_o != 0x0300 ||
            dut->gs_desc_length_words_o != 12 || dut->gs_desc_tag_o != 0x41) {
          std::printf("FAIL: second DMA descriptor mismatch\n");
          return 1;
        }
      } else {
        std::printf("FAIL: unexpected extra DMA descriptor\n");
        return 1;
      }
      ++dma_seen;
    }

    if (dut->grc_chunk_valid_o && dut->grc_chunk_ready_i) {
      if (chunk_seen == 0) {
        if (!dut->grc_chunk_is_factor_o || dut->grc_chunk_pe_o != 1 ||
            dut->grc_chunk_idx_o != 2 || dut->grc_chunk_data_o != 0x5ull) {
          std::printf("FAIL: first bitmap chunk mismatch\n");
          return 1;
        }
      } else if (chunk_seen == 1) {
        if (dut->grc_chunk_is_factor_o || dut->grc_chunk_pe_o != 3 ||
            dut->grc_chunk_idx_o != 1 || dut->grc_chunk_data_o != 0x8ull) {
          std::printf("FAIL: second bitmap chunk mismatch\n");
          return 1;
        }
      } else if (chunk_seen == 2) {
        if (!dut->grc_chunk_is_factor_o || dut->grc_chunk_pe_o != 0 ||
            dut->grc_chunk_idx_o != 0 || dut->grc_chunk_data_o != 0x3ull) {
          std::printf("FAIL: third bitmap chunk mismatch\n");
          return 1;
        }
      } else {
        std::printf("FAIL: unexpected extra bitmap chunk\n");
        return 1;
      }
      ++chunk_seen;
    }

    if (dut->grc_start_valid_o && dut->grc_start_ready_i) {
      start_seen = true;
      if (dut->grc_start_pe_mask_o != 0xB || dut->grc_start_k_local_o != 3 ||
          !dut->grc_start_do_dma_load_o || !dut->grc_start_do_dma_store_o) {
        std::printf("FAIL: GRC start payload mismatch mask=0x%x k=%u load=%u store=%u\n",
                    unsigned(dut->grc_start_pe_mask_o), unsigned(dut->grc_start_k_local_o),
                    unsigned(dut->grc_start_do_dma_load_o), unsigned(dut->grc_start_do_dma_store_o));
        return 1;
      }
      tick(dut);
      dut->grc_done_valid_i = 1;
      tick(dut);
      dut->grc_done_valid_i = 0;
      continue;
    }

    if (dut->done_valid_o) {
      done_seen = true;
      if (!gs_clear_seen || !grc_clear_seen || dma_seen != 2 || chunk_seen != 3 || !start_seen) {
        std::printf("FAIL: incomplete sequence gs_clear=%d grc_clear=%d dma=%d chunks=%d start=%d\n",
                    gs_clear_seen, grc_clear_seen, dma_seen, chunk_seen, start_seen);
        return 1;
      }
      if (dut->region_error_o) {
        std::printf("FAIL: unexpected region_error_o\n");
        return 1;
      }
      tick(dut);
      break;
    }

    tick(dut);
  }

  if (!done_seen) {
    std::printf("FAIL: walker did not complete\n");
    return 1;
  }
  return 0;
}

static int run_error_propagation(Vglobal_region_descriptor_walker_v0_top* dut) {
  dut->clear_i = 1;
  tick(dut);
  dut->clear_i = 0;
  Entry e{ENTRY_FACTOR_BITMAP, 0, 0, 0, 0, 0, 0, 0x1ull};
  if (push_entry(dut, e) != 0) return 1;
  if (start_walk(dut) != 0) return 1;
  for (int cyc = 0; cyc < 100; ++cyc) {
    if (dut->grc_start_valid_o && dut->grc_start_ready_i) {
      tick(dut);
      dut->grc_overflow_i = 1;
      dut->grc_done_valid_i = 1;
      tick(dut);
      dut->grc_done_valid_i = 0;
      dut->grc_overflow_i = 0;
      continue;
    }
    if (dut->done_valid_o) {
      if (!dut->region_error_o) {
        std::printf("FAIL: expected propagated region_error_o\n");
        return 1;
      }
      tick(dut);
      return 0;
    }
    tick(dut);
  }
  std::printf("FAIL: error propagation test timeout\n");
  return 1;
}

int run_test(int, char**) {
  auto* dut = new Vglobal_region_descriptor_walker_v0_top;
  clear_inputs(dut);
  reset(dut);

  std::printf("  Test 1: descriptor table drives DMA descriptors, bitmap chunks, and GRC start... ");
  if (run_nominal(dut) != 0) return 1;
  std::printf("PASS\n");

  std::printf("  Test 2: GRC error propagates to walker status... ");
  if (run_error_propagation(dut) != 0) return 1;
  std::printf("PASS\n");

  delete dut;
  std::printf("PASS: global_region_descriptor_walker_v0 unit tests\n");
  return 0;
}
