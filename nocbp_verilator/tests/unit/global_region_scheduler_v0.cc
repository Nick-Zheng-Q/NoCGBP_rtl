#include <cstdio>
#include <cstdint>
#include "Vglobal_region_scheduler_v0_top.h"

static uint64_t g_cycle = 0;

static void clear_inputs(Vglobal_region_scheduler_v0_top* dut) {
  dut->clear_i = 0;
  dut->host_region_valid_i = 0;
  dut->host_region_header_addr_i = 0;
  dut->start_valid_i = 0;
  dut->start_region_count_i = 0;
  dut->axi_arready_i = 1;
  dut->axi_rvalid_i = 0;
  dut->axi_rdata_i = 0;
  dut->dma_desc_ready_i = 1;
  dut->dma_done_valid_i = 0;
  dut->dma_done_tag_i = 0;
  dut->dma_done_pe_id_i = 0;
  dut->dma_error_i = 0;
  dut->sys_bitmap_wr_ready_i = 0xf;
  dut->sys_region_done_i = 0;
  dut->sys_region_quiescent_i = 0;
}

static uint64_t read_data(uint32_t addr) {
  if (addr == 0x100) {
    // [15:0] magic 'RH', [31:16] version 1, [47:32] desc_count 0.
    return (uint64_t(0) << 32) | (uint64_t(1) << 16) | uint64_t(0x5248);
  }
  if (addr == 0x108) {
    // [31:0] descriptor base, [35:32] PE mask, [43:36] k_local.
    return uint64_t(0x200) | (uint64_t(0x1) << 32) | (uint64_t(0x1) << 36);
  }
  if (addr == 0x300) {
    // Same run header, but with two descriptor entries at 0x400.
    return (uint64_t(2) << 32) | (uint64_t(1) << 16) | uint64_t(0x5248);
  }
  if (addr == 0x308) {
    return uint64_t(0x400) | (uint64_t(0x1) << 32) | (uint64_t(0x2) << 36);
  }
  if (addr == 0x400) {
    // Descriptor 0 word 0: kind=load, pe=0, tag=0x5, len=4, spm=0x20.
    return uint64_t(0)
         | (uint64_t(0) << 2)
         | (uint64_t(0x5) << 4)
         | (uint64_t(0) << 12)
         | (uint64_t(4) << 20)
         | (uint64_t(0x20) << 36);
  }
  if (addr == 0x408) return uint64_t(0x8000);
  if (addr == 0x410) return 0;
  if (addr == 0x418) return 0;
  if (addr == 0x420) {
    // Descriptor 1 word 0: kind=variable bitmap, pe=0, chunk=2.
    return uint64_t(3)
         | (uint64_t(0) << 2)
         | (uint64_t(0) << 4)
         | (uint64_t(2) << 12)
         | (uint64_t(0) << 20)
         | (uint64_t(0) << 36);
  }
  if (addr == 0x428) return 0;
  if (addr == 0x430) return uint64_t(0x3);
  if (addr == 0x438) return uint64_t(0x3);
  std::printf("FAIL: unexpected AXI read addr=0x%08x at cycle=%llu\n",
              addr, (unsigned long long)g_cycle);
  return 0;
}

static void tick(Vglobal_region_scheduler_v0_top* dut) {
  static bool pending_r = false;
  static uint64_t pending_data = 0;
  static bool pending_dma_done = false;
  static uint8_t pending_dma_tag = 0;
  static uint8_t pending_dma_pe = 0;

  dut->clk = 0;
  dut->dma_done_valid_i = pending_dma_done ? 1 : 0;
  dut->dma_done_tag_i = pending_dma_tag;
  dut->dma_done_pe_id_i = pending_dma_pe;
  dut->eval();

  dut->axi_rvalid_i = pending_r ? 1 : 0;
  dut->axi_rdata_i = pending_r ? pending_data : 0;

  bool consume_r = pending_r && dut->axi_rready_o;
  bool accept_ar = dut->axi_arvalid_o && dut->axi_arready_i;
  uint64_t accepted_ar_data = accept_ar ? read_data(dut->axi_araddr_o) : 0;
  bool consume_dma_done = pending_dma_done;
  bool accept_dma_desc = dut->dma_desc_valid_o && dut->dma_desc_ready_i;
  uint8_t accepted_dma_tag = dut->dma_desc_tag_o;
  uint8_t accepted_dma_pe = dut->dma_desc_pe_id_o;

  if (dut->sys_region_start_o & 0x1) {
    dut->sys_region_done_i = 0x1;
    dut->sys_region_quiescent_i = 0x1;
  }

  dut->clk = 1;
  dut->eval();

  if (consume_r) {
    pending_r = false;
  }
  if (accept_ar) {
    pending_r = true;
    pending_data = accepted_ar_data;
  }
  if (consume_dma_done) {
    pending_dma_done = false;
  }
  if (accept_dma_desc) {
    pending_dma_done = true;
    pending_dma_tag = accepted_dma_tag;
    pending_dma_pe = accepted_dma_pe;
  }

  ++g_cycle;
}

static void reset(Vglobal_region_scheduler_v0_top* dut) {
  dut->rst_n = 0;
  clear_inputs(dut);
  for (int i = 0; i < 5; ++i) tick(dut);
  dut->rst_n = 1;
  tick(dut);
}

static int push_region(Vglobal_region_scheduler_v0_top* dut, uint32_t addr) {
  dut->host_region_valid_i = 1;
  dut->host_region_header_addr_i = addr;
  for (int i = 0; i < 20; ++i) {
    if (dut->host_region_ready_o) {
      tick(dut);
      dut->host_region_valid_i = 0;
      dut->host_region_header_addr_i = 0;
      dut->eval();
      return 0;
    }
    tick(dut);
  }
  std::printf("FAIL: region header push timeout\n");
  return 1;
}

static int start_run(Vglobal_region_scheduler_v0_top* dut, uint8_t count) {
  dut->start_valid_i = 1;
  dut->start_region_count_i = count;
  for (int i = 0; i < 20; ++i) {
    if (dut->start_ready_o) {
      tick(dut);
      dut->start_valid_i = 0;
      dut->start_region_count_i = 0;
      dut->eval();
      return 0;
    }
    tick(dut);
  }
  std::printf("FAIL: scheduler start timeout\n");
  return 1;
}

static int run_case(Vglobal_region_scheduler_v0_top* dut,
                    uint32_t header_addr,
                    bool expect_dma,
                    bool expect_bitmap) {
  if (push_region(dut, header_addr)) return 1;
  if (start_run(dut, 1)) return 1;

  bool saw_region_clear = false;
  bool saw_region_start = false;
  bool saw_dma = false;
  bool saw_bitmap = false;
  for (int i = 0; i < 200; ++i) {
    if (dut->dma_desc_valid_o) {
      saw_dma = true;
      if (!expect_dma) {
      std::printf("FAIL: no DMA descriptor expected for empty descriptor table\n");
      return 1;
      }
      if (dut->dma_desc_direction_o != 0 || dut->dma_desc_pe_id_o != 0 ||
          dut->dma_desc_dram_addr_o != 0x8000 || dut->dma_desc_spm_addr_o != 0x20 ||
          dut->dma_desc_length_words_o != 4 || dut->dma_desc_tag_o != 0x5) {
        std::printf("FAIL: bad DMA descriptor dir=%u pe=%u dram=0x%x spm=0x%x len=%u tag=0x%x\n",
                    unsigned(dut->dma_desc_direction_o), unsigned(dut->dma_desc_pe_id_o),
                    unsigned(dut->dma_desc_dram_addr_o), unsigned(dut->dma_desc_spm_addr_o),
                    unsigned(dut->dma_desc_length_words_o), unsigned(dut->dma_desc_tag_o));
        return 1;
      }
    }
    if (dut->sys_bitmap_wr_valid_o & 0x1) {
      saw_bitmap = true;
      if (!expect_bitmap) {
        std::printf("FAIL: no bitmap write expected for empty descriptor table\n");
        return 1;
      }
      if (dut->sys_bitmap_wr_is_factor_o != 0 || dut->sys_bitmap_wr_chunk_idx_pe0_o != 2 ||
          dut->sys_bitmap_wr_data_pe0_o != 0x3 || dut->sys_bitmap_wr_mask_pe0_o != 0x3) {
        std::printf("FAIL: bad bitmap write is_factor=0x%x chunk=%u data=0x%llx mask=0x%llx\n",
                    unsigned(dut->sys_bitmap_wr_is_factor_o),
                    unsigned(dut->sys_bitmap_wr_chunk_idx_pe0_o),
                    (unsigned long long)dut->sys_bitmap_wr_data_pe0_o,
                    (unsigned long long)dut->sys_bitmap_wr_mask_pe0_o);
        return 1;
      }
    }
    if (dut->sys_region_clear_o & 0x1) saw_region_clear = true;
    if (dut->sys_region_start_o & 0x1) saw_region_start = true;
    if (dut->done_valid_o) break;
    tick(dut);
  }

  if (!dut->done_valid_o) {
    std::printf("FAIL: scheduler did not finish\n");
    return 1;
  }
  if (!saw_region_clear || !saw_region_start) {
    std::printf("FAIL: missing region clear/start clear=%d start=%d\n",
                int(saw_region_clear), int(saw_region_start));
    return 1;
  }
  if (saw_dma != expect_dma || saw_bitmap != expect_bitmap) {
    std::printf("FAIL: unexpected descriptor activity saw_dma=%d expect_dma=%d saw_bitmap=%d expect_bitmap=%d\n",
                int(saw_dma), int(expect_dma), int(saw_bitmap), int(expect_bitmap));
    return 1;
  }
  if (dut->overflow_o || dut->error_o) {
    std::printf("FAIL: unexpected overflow/error overflow=%d error=%d\n",
                int(dut->overflow_o), int(dut->error_o));
    return 1;
  }
  if (dut->issued_region_count_o != 1 || dut->loaded_region_count_o != 1) {
    std::printf("FAIL: bad region counts loaded=%u issued=%u\n",
                unsigned(dut->loaded_region_count_o), unsigned(dut->issued_region_count_o));
    return 1;
  }

  return 0;
}

int run_test(int, char**) {
  auto* dut = new Vglobal_region_scheduler_v0_top;

  reset(dut);
  if (run_case(dut, 0x100, false, false)) return 1;

  reset(dut);
  if (run_case(dut, 0x300, true, true)) return 1;

  std::printf("PASS: global_region_scheduler_v0 integrated smoke\n");
  return 0;
}
