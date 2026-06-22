#include <cstdio>
#include <cstdint>
#include <vector>
#include <deque>
#include "Vglobal_scheduler_dma_v0_top.h"

static uint64_t g_cycle = 0;

struct Desc {
  bool dir;
  uint8_t pe;
  uint32_t dram;
  uint32_t spm;
  uint16_t words;
  uint8_t tag;
};

static void clear_inputs(Vglobal_scheduler_dma_v0_top* dut) {
  dut->clear_i = 0;
  dut->host_desc_valid_i = 0;
  dut->host_desc_direction_i = 0;
  dut->host_desc_pe_id_i = 0;
  dut->host_desc_dram_addr_i = 0;
  dut->host_desc_spm_addr_i = 0;
  dut->host_desc_length_words_i = 0;
  dut->host_desc_tag_i = 0;
  dut->start_valid_i = 0;
  dut->start_direction_i = 0;
  dut->dma_desc_ready_i = 1;
  dut->dma_done_valid_i = 0;
  dut->dma_done_tag_i = 0;
  dut->dma_done_pe_id_i = 0;
  dut->dma_error_i = 0;
}

static void tick(Vglobal_scheduler_dma_v0_top* dut) {
  dut->clk = 0; dut->eval();
  dut->clk = 1; dut->eval();
  ++g_cycle;
}

static void reset(Vglobal_scheduler_dma_v0_top* dut) {
  dut->rst_n = 0;
  for (int i = 0; i < 5; ++i) tick(dut);
  dut->rst_n = 1;
  tick(dut);
}

static int push_desc(Vglobal_scheduler_dma_v0_top* dut, const Desc& d) {
  dut->host_desc_valid_i = 1;
  dut->host_desc_direction_i = d.dir ? 1 : 0;
  dut->host_desc_pe_id_i = d.pe;
  dut->host_desc_dram_addr_i = d.dram;
  dut->host_desc_spm_addr_i = d.spm;
  dut->host_desc_length_words_i = d.words;
  dut->host_desc_tag_i = d.tag;
  for (int i = 0; i < 20; ++i) {
    if (dut->host_desc_ready_o) {
      tick(dut);
      dut->host_desc_valid_i = 0;
      return 0;
    }
    tick(dut);
  }
  dut->host_desc_valid_i = 0;
  std::printf("FAIL: descriptor push timeout\n");
  return 1;
}

static int start_run(Vglobal_scheduler_dma_v0_top* dut, bool dir) {
  dut->start_valid_i = 1;
  dut->start_direction_i = dir ? 1 : 0;
  for (int i = 0; i < 20; ++i) {
    if (dut->start_ready_o) {
      tick(dut);
      dut->start_valid_i = 0;
      return 0;
    }
    tick(dut);
  }
  dut->start_valid_i = 0;
  std::printf("FAIL: start timeout\n");
  return 1;
}

static int run_and_check(Vglobal_scheduler_dma_v0_top* dut, bool dir, const std::vector<Desc>& expected) {
  std::deque<Desc> pending(expected.begin(), expected.end());
  bool done_pending = false;
  Desc done_desc{};
  if (start_run(dut, dir) != 0) return 1;
  for (int cyc = 0; cyc < 200; ++cyc) {
    dut->dma_done_valid_i = done_pending ? 1 : 0;
    dut->dma_done_tag_i = done_pending ? done_desc.tag : 0;
    dut->dma_done_pe_id_i = done_pending ? done_desc.pe : 0;
    done_pending = false;
    if (dut->dma_desc_valid_o && dut->dma_desc_ready_i) {
      if (pending.empty()) {
        std::printf("FAIL: unexpected DMA descriptor dir=%u pe=%u tag=0x%02x\n",
                    unsigned(dut->dma_desc_direction_o), unsigned(dut->dma_desc_pe_id_o),
                    unsigned(dut->dma_desc_tag_o));
        return 1;
      }
      Desc exp = pending.front();
      pending.pop_front();
      if (dut->dma_desc_direction_o != unsigned(exp.dir) ||
          dut->dma_desc_pe_id_o != exp.pe ||
          dut->dma_desc_dram_addr_o != exp.dram ||
          dut->dma_desc_spm_addr_o != exp.spm ||
          dut->dma_desc_length_words_o != exp.words ||
          dut->dma_desc_tag_o != exp.tag) {
        std::printf("FAIL: descriptor mismatch got dir=%u pe=%u dram=0x%x spm=0x%x words=%u tag=0x%02x\n",
                    unsigned(dut->dma_desc_direction_o), unsigned(dut->dma_desc_pe_id_o),
                    unsigned(dut->dma_desc_dram_addr_o), unsigned(dut->dma_desc_spm_addr_o),
                    unsigned(dut->dma_desc_length_words_o), unsigned(dut->dma_desc_tag_o));
        return 1;
      }
      done_pending = true;
      done_desc = exp;
    }
    tick(dut);
    if (dut->done_valid_o) {
      if (!pending.empty()) {
        std::printf("FAIL: done with %zu descriptors still pending\n", pending.size());
        return 1;
      }
      if (dut->issued_desc_count_o != expected.size()) {
        std::printf("FAIL: issued count got=%u expected=%zu\n", unsigned(dut->issued_desc_count_o), expected.size());
        return 1;
      }
      tick(dut);
      return 0;
    }
  }
  std::printf("FAIL: run timeout\n");
  return 1;
}

int run_test(int, char**) {
  auto* dut = new Vglobal_scheduler_dma_v0_top;
  clear_inputs(dut);
  reset(dut);

  std::vector<Desc> all = {
    {false, 0, 0x1000, 0x010, 8, 0x80},
    {true,  1, 0x2000, 0x020, 6, 0xC1},
    {false, 2, 0x3000, 0x030, 4, 0x82},
    {true,  3, 0x4000, 0x040, 2, 0xC3},
  };
  for (const auto& d : all) if (push_desc(dut, d) != 0) return 1;
  if (dut->loaded_desc_count_o != all.size()) {
    std::printf("FAIL: loaded count got=%u expected=%zu\n", unsigned(dut->loaded_desc_count_o), all.size());
    return 1;
  }

  std::printf("  Test 1: issue load descriptors only... ");
  if (run_and_check(dut, false, {all[0], all[2]}) != 0) return 1;
  std::printf("PASS\n");

  std::printf("  Test 2: issue dump descriptors only... ");
  if (run_and_check(dut, true, {all[1], all[3]}) != 0) return 1;
  std::printf("PASS\n");

  std::printf("  Test 3: clear descriptor table... ");
  dut->clear_i = 1;
  tick(dut);
  dut->clear_i = 0;
  if (dut->loaded_desc_count_o != 0) {
    std::printf("FAIL\n");
    return 1;
  }
  std::printf("PASS\n");

  delete dut;
  std::printf("PASS: global_scheduler_dma_v0 unit tests\n");
  return 0;
}
