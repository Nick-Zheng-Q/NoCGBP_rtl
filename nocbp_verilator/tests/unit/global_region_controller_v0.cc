#include <cstdio>
#include <cstdint>
#include "Vglobal_region_controller_v0_top.h"

static uint64_t g_cycle = 0;

struct Chunk {
  bool is_factor;
  uint8_t pe;
  uint8_t idx;
  uint64_t data;
};

static void clear_inputs(Vglobal_region_controller_v0_top* dut) {
  dut->clear_i = 0;
  dut->host_chunk_valid_i = 0;
  dut->host_chunk_is_factor_i = 0;
  dut->host_chunk_pe_i = 0;
  dut->host_chunk_idx_i = 0;
  dut->host_chunk_data_i = 0;
  dut->host_chunk_mask_i = 0;
  dut->start_valid_i = 0;
  dut->start_pe_mask_i = 0;
  dut->start_k_local_i = 0;
  dut->start_do_dma_load_i = 0;
  dut->start_do_dma_store_i = 0;
  dut->gs_start_ready_i = 1;
  dut->gs_done_valid_i = 0;
  dut->gs_mismatch_i = 0;
  dut->gs_overflow_i = 0;
  dut->sys_bitmap_wr_ready_i = 0xF;
  dut->sys_region_done_i = 0;
  dut->sys_region_quiescent_i = 0;
}

static void tick(Vglobal_region_controller_v0_top* dut) {
  dut->clk = 0; dut->eval();
  dut->clk = 1; dut->eval();
  ++g_cycle;
}

static void reset(Vglobal_region_controller_v0_top* dut) {
  dut->rst_n = 0;
  for (int i = 0; i < 5; ++i) tick(dut);
  dut->rst_n = 1;
  tick(dut);
}

static int push_chunk(Vglobal_region_controller_v0_top* dut, const Chunk& c) {
  dut->host_chunk_valid_i = 1;
  dut->host_chunk_is_factor_i = c.is_factor ? 1 : 0;
  dut->host_chunk_pe_i = c.pe;
  dut->host_chunk_idx_i = c.idx;
  dut->host_chunk_data_i = c.data;
  dut->host_chunk_mask_i = c.data;
  for (int i = 0; i < 20; ++i) {
    if (dut->host_chunk_ready_o) {
      tick(dut);
      dut->host_chunk_valid_i = 0;
      return 0;
    }
    tick(dut);
  }
  dut->host_chunk_valid_i = 0;
  std::printf("FAIL: bitmap chunk push timeout\n");
  return 1;
}

static int start_region(Vglobal_region_controller_v0_top* dut,
                        bool do_load,
                        bool do_store) {
  dut->start_valid_i = 1;
  dut->start_pe_mask_i = 0xF;
  dut->start_k_local_i = 1;
  dut->start_do_dma_load_i = do_load ? 1 : 0;
  dut->start_do_dma_store_i = do_store ? 1 : 0;
  for (int i = 0; i < 20; ++i) {
    if (dut->start_ready_o) {
      tick(dut);
      dut->start_valid_i = 0;
      return 0;
    }
    tick(dut);
  }
  dut->start_valid_i = 0;
  std::printf("FAIL: region start timeout\n");
  return 1;
}

static int run_one_region(Vglobal_region_controller_v0_top* dut,
                          bool do_load,
                          bool do_store) {
  if (start_region(dut, do_load, do_store) != 0) return 1;

  bool load_seen = false;
  bool store_seen = false;
  bool clear_seen = false;
  bool start_seen = false;
  int factor_chunks = 0;
  int var_chunks = 0;

  for (int cyc = 0; cyc < 300; ++cyc) {
    if (std::getenv("NOCBP_GRC_DEBUG")) std::printf("cyc %d gs_v=%u gs_dir=%u clr=%x bm_v=%x bm_f=%x st=%x done=%u busy=%u\n", cyc, unsigned(dut->gs_start_valid_o), unsigned(dut->gs_start_direction_o), unsigned(dut->sys_region_clear_o), unsigned(dut->sys_bitmap_wr_valid_o), unsigned(dut->sys_bitmap_wr_is_factor_o), unsigned(dut->sys_region_start_o), unsigned(dut->done_valid_o), unsigned(dut->busy_o));
    if (dut->done_valid_o) {
      if (do_load && !load_seen) {
        std::printf("FAIL: region completed without DMA load start\n");
        return 1;
      }
      if (do_store && !store_seen) {
        std::printf("FAIL: region completed without DMA store start\n");
        return 1;
      }
      if (!clear_seen || !start_seen || factor_chunks != 2 || var_chunks != 2) {
        std::printf("FAIL: sequence clear=%d start=%d factor_chunks=%d var_chunks=%d\n",
                    clear_seen, start_seen, factor_chunks, var_chunks);
        return 1;
      }
      tick(dut);
      return 0;
    }
    dut->gs_done_valid_i = 0;
    if (dut->gs_start_valid_o && dut->gs_start_ready_i) {
      if (dut->gs_start_direction_o == 0) {
        load_seen = true;
      } else {
        store_seen = true;
      }
      tick(dut);
      dut->gs_done_valid_i = 1;
      tick(dut);
      continue;
    }

    if (dut->sys_region_clear_o == 0xF) clear_seen = true;

    if (dut->sys_bitmap_wr_valid_o != 0) {
      if (dut->sys_bitmap_wr_is_factor_o != 0) {
        ++factor_chunks;
        if ((dut->sys_bitmap_wr_valid_o & dut->sys_bitmap_wr_is_factor_o) != dut->sys_bitmap_wr_valid_o) {
          std::printf("FAIL: factor bitmap valid/is_factor mismatch valid=0x%x is_factor=0x%x\n",
                      unsigned(dut->sys_bitmap_wr_valid_o), unsigned(dut->sys_bitmap_wr_is_factor_o));
          return 1;
        }
      } else {
        ++var_chunks;
      }
    }

    if (dut->sys_region_start_o == 0xF) {
      start_seen = true;
      dut->sys_region_done_i = 0xF;
      dut->sys_region_quiescent_i = 0xF;
    }

    tick(dut);

  }

  std::printf("FAIL: region controller timeout\n");
  return 1;
}

int run_test(int, char**) {
  auto* dut = new Vglobal_region_controller_v0_top;
  clear_inputs(dut);
  reset(dut);

  Chunk chunks[] = {
    {true,  1, 0, 0x0000000000000003ull},
    {false, 2, 0, 0x0000000000000004ull},
    {true,  0, 1, 0x0000000000000008ull},
    {false, 3, 1, 0x0000000000000010ull},
  };
  for (const auto& c : chunks) {
    if (push_chunk(dut, c) != 0) return 1;
  }

  std::printf("  Test 1: DMA load -> region -> DMA store sequence... ");
  if (run_one_region(dut, true, true) != 0) return 1;
  std::printf("PASS\n");

  std::printf("  Test 2: clear returns controller to empty idle state... ");
  dut->clear_i = 1;
  tick(dut);
  dut->clear_i = 0;
  if (!dut->host_chunk_ready_o || !dut->start_ready_o || dut->done_valid_o) {
    std::printf("FAIL\n");
    return 1;
  }
  std::printf("PASS\n");

  delete dut;
  std::printf("PASS: global_region_controller_v0 unit tests\n");
  return 0;
}
