#include <cstdint>
#include <cstdio>

#include "Vregion_transition_dma_scheduler_top.h"
#include "verilated.h"

namespace {

void tick(Vregion_transition_dma_scheduler_top* dut) {
  dut->clk_i = 0;
  dut->eval();
  dut->clk_i = 1;
  dut->eval();
}

void clear_inputs(Vregion_transition_dma_scheduler_top* dut) {
  dut->clear_i = 0;
  dut->cfg_valid_i = 0;
  dut->start_i = 0;
  dut->region_quiescent_i = 0;
  dut->node_commit_valid_i = 0;
  dut->node_commit_is_factor_i = 0;
  dut->node_commit_final_i = 0;
  dut->node_commit_writes_idle_i = 0xf;
  dut->dma_desc_ready_i = 1;
  dut->dma_done_valid_i = 0;
  dut->dma_error_i = 0;
}

void reset(Vregion_transition_dma_scheduler_top* dut) {
  clear_inputs(dut);
  dut->rst_n_i = 0;
  tick(dut);
  tick(dut);
  dut->rst_n_i = 1;
  tick(dut);
}

bool push_desc(Vregion_transition_dma_scheduler_top* dut, bool store, uint8_t trigger,
               uint8_t pe, uint16_t node, bool factor, bool second,
               uint16_t second_node, uint8_t wait_tag, uint32_t dram,
               uint16_t spm, uint16_t words, uint8_t tag) {
  dut->cfg_is_store_i = store;
  dut->cfg_trigger_i = trigger;
  dut->cfg_trigger_pe_i = pe;
  dut->cfg_trigger_node_i = node;
  dut->cfg_trigger_is_factor_i = factor;
  dut->cfg_second_node_valid_i = second;
  dut->cfg_second_trigger_pe_i = pe;
  dut->cfg_second_trigger_node_i = second_node;
  dut->cfg_second_trigger_is_factor_i = factor;
  dut->cfg_wait_store_tag_i = wait_tag;
  dut->cfg_dma_pe_i = pe;
  dut->cfg_dram_addr_i = dram;
  dut->cfg_spm_addr_i = spm;
  dut->cfg_length_words_i = words;
  dut->cfg_dma_tag_i = tag;
  dut->cfg_valid_i = 1;
  if (!dut->cfg_ready_o) return false;
  tick(dut);
  dut->cfg_valid_i = 0;
  return true;
}

void commit(Vregion_transition_dma_scheduler_top* dut, int pe, uint16_t node,
            bool factor, bool final) {
  dut->node_commit_id_i = uint64_t(node) << (pe * 11);
  dut->node_commit_valid_i = uint8_t(1u << pe);
  dut->node_commit_is_factor_i = factor ? uint8_t(1u << pe) : 0;
  dut->node_commit_final_i = final ? uint8_t(1u << pe) : 0;
  tick(dut);
  dut->node_commit_valid_i = 0;
  dut->node_commit_is_factor_i = 0;
  dut->node_commit_final_i = 0;
}

bool accept_desc(Vregion_transition_dma_scheduler_top* dut, bool direction,
                 uint8_t tag, uint8_t pe) {
  for (int cycle = 0; cycle < 80; ++cycle) {
    dut->eval();
    if (dut->dma_desc_valid_o) {
      if (dut->dma_desc_direction_o != direction || dut->dma_desc_tag_o != tag ||
          dut->dma_desc_pe_id_o != pe) {
        std::printf("FAIL: descriptor got dir=%u tag=%u pe=%u expected dir=%u tag=%u pe=%u\n",
                    unsigned(dut->dma_desc_direction_o), unsigned(dut->dma_desc_tag_o),
                    unsigned(dut->dma_desc_pe_id_o), unsigned(direction), unsigned(tag),
                    unsigned(pe));
        return false;
      }
      tick(dut);
      return true;
    }
    tick(dut);
  }
  std::printf("FAIL: descriptor timeout tag=%u\n", unsigned(tag));
  return false;
}

void complete_dma(Vregion_transition_dma_scheduler_top* dut, uint8_t tag, uint8_t pe) {
  dut->dma_done_tag_i = tag;
  dut->dma_done_pe_id_i = pe;
  dut->dma_done_valid_i = 1;
  tick(dut);
  dut->dma_done_valid_i = 0;
}

}  // namespace

int run_test(int, char**) {
  auto* dut = new Vregion_transition_dma_scheduler_top;
  reset(dut);

  bool pass = true;
  pass &= push_desc(dut, true, 1, 1, 140, false, false, 0, 0, 0x1000, 0x200, 60, 10);
  pass &= push_desc(dut, false, 2, 1, 2, false, false, 0, 10, 0x2000, 0x200, 60, 11);
  pass &= push_desc(dut, true, 1, 2, 520, true, true, 521, 0, 0x3000, 0x400, 72, 12);
  pass &= push_desc(dut, false, 3, 0, 0, false, false, 0, 0, 0x4000, 0x600, 16, 13);
  pass &= push_desc(dut, true, 3, 0, 0, false, false, 0, 0, 0x5000, 0x700, 32, 14);
  if (!pass || dut->configured_count_o != 5) {
    std::printf("FAIL: descriptor configuration\n");
    return 1;
  }

  dut->start_i = 1;
  tick(dut);
  dut->start_i = 0;
  commit(dut, 1, 140, false, false);
  for (int i = 0; i < 12; ++i) tick(dut);
  if (dut->dma_desc_valid_o) {
    std::printf("FAIL: non-final completion released store\n");
    return 1;
  }

  dut->node_commit_writes_idle_i = 0xd;
  commit(dut, 1, 140, false, true);
  for (int i = 0; i < 12; ++i) tick(dut);
  if (dut->dma_desc_valid_o) {
    std::printf("FAIL: pending SPM write released store\n");
    return 1;
  }
  dut->node_commit_writes_idle_i = 0xf;
  pass &= accept_desc(dut, true, 10, 1);
  complete_dma(dut, 10, 1);
  for (int i = 0; i < 12; ++i) tick(dut);
  if (dut->dma_desc_valid_o) {
    std::printf("FAIL: factor-phase trigger released before phase completion\n");
    return 1;
  }
  commit(dut, 1, 600, true, true);
  for (int i = 0; i < 12; ++i) tick(dut);
  if (dut->dma_desc_valid_o) {
    std::printf("FAIL: first factor commit released counted store\n");
    return 1;
  }
  commit(dut, 1, 601, true, true);
  pass &= accept_desc(dut, false, 11, 1);
  complete_dma(dut, 11, 1);

  commit(dut, 2, 520, true, true);
  for (int i = 0; i < 12; ++i) tick(dut);
  if (dut->dma_desc_valid_o) {
    std::printf("FAIL: first directed factor released physical store\n");
    return 1;
  }
  commit(dut, 2, 521, true, true);
  pass &= accept_desc(dut, true, 12, 2);
  complete_dma(dut, 12, 2);

  dut->region_quiescent_i = 1;
  pass &= accept_desc(dut, true, 14, 0);
  complete_dma(dut, 14, 0);
  pass &= accept_desc(dut, false, 13, 0);
  complete_dma(dut, 13, 0);
  for (int i = 0; i < 12 && !dut->done_o; ++i) tick(dut);

  if (!pass || dut->error_o || dut->completed_count_o != 5) {
    std::printf("FAIL: final status error=%u completed=%u\n", unsigned(dut->error_o),
                unsigned(dut->completed_count_o));
    return 1;
  }
  std::printf("PASS: region transition DMA scheduler\n");
  delete dut;
  return 0;
}
