#include <cstdio>
#include <cstdint>
#include <vector>
#include "Vglobal_region_run_list_controller_v0_top.h"

static uint64_t g_cycle = 0;

static void clear_inputs(Vglobal_region_run_list_controller_v0_top* dut) {
  dut->clear_i = 0;
  dut->host_region_valid_i = 0;
  dut->host_region_header_addr_i = 0;
  dut->start_valid_i = 0;
  dut->start_region_count_i = 0;
  dut->grdr_start_ready_i = 1;
  dut->grdr_done_valid_i = 0;
  dut->grdr_overflow_i = 0;
  dut->grdr_walker_error_i = 0;
}

static void tick(Vglobal_region_run_list_controller_v0_top* dut) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  ++g_cycle;
}

static void reset(Vglobal_region_run_list_controller_v0_top* dut) {
  dut->rst_n = 0;
  for (int i = 0; i < 5; ++i) tick(dut);
  dut->rst_n = 1;
  tick(dut);
}

static int push_region(Vglobal_region_run_list_controller_v0_top* dut, uint32_t addr) {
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
  dut->host_region_valid_i = 0;
  std::printf("FAIL: push region timeout addr=0x%x\n", addr);
  return 1;
}

static int start_run(Vglobal_region_run_list_controller_v0_top* dut, uint8_t count) {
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
  dut->start_valid_i = 0;
  std::printf("FAIL: start timeout\n");
  return 1;
}

static int run_nominal(Vglobal_region_run_list_controller_v0_top* dut) {
  const std::vector<uint32_t> addrs = {0x3000, 0x4000, 0x5000};
  for (uint32_t a : addrs) {
    if (push_region(dut, a) != 0) return 1;
  }
  if (dut->loaded_region_count_o != addrs.size()) {
    std::printf("FAIL: loaded count expected=%zu actual=%u\n", addrs.size(), unsigned(dut->loaded_region_count_o));
    return 1;
  }
  if (start_run(dut, uint8_t(addrs.size())) != 0) return 1;

  int seen = 0;
  bool done_seen = false;
  bool pending_done = false;
  for (int cyc = 0; cyc < 200; ++cyc) {
    dut->grdr_start_ready_i = ((cyc % 4) == 1) ? 0 : 1;
    dut->grdr_done_valid_i = pending_done ? 1 : 0;

    if (dut->grdr_start_valid_o && dut->grdr_start_ready_i) {
      if (seen >= int(addrs.size())) {
        std::printf("FAIL: extra reader start\n");
        return 1;
      }
      if (!dut->grdr_use_header_o || dut->grdr_desc_base_addr_o != addrs[seen] ||
          dut->grdr_desc_count_o != 0 || dut->grdr_start_pe_mask_o != 0 ||
          dut->grdr_start_k_local_o != 0) {
        std::printf("FAIL: reader start %d mismatch use_header=%u addr=0x%x count=%u mask=0x%x k=%u\n",
                    seen, unsigned(dut->grdr_use_header_o), unsigned(dut->grdr_desc_base_addr_o),
                    unsigned(dut->grdr_desc_count_o), unsigned(dut->grdr_start_pe_mask_o),
                    unsigned(dut->grdr_start_k_local_o));
        return 1;
      }
      ++seen;
      pending_done = true;
    } else if (dut->grdr_done_valid_i) {
      pending_done = false;
    }

    if (dut->done_valid_o) {
      done_seen = true;
      if (seen != int(addrs.size()) || dut->issued_region_count_o != addrs.size() ||
          dut->reader_error_o || dut->overflow_o) {
        std::printf("FAIL: final state seen=%d issued=%u err=%u overflow=%u\n",
                    seen, unsigned(dut->issued_region_count_o), unsigned(dut->reader_error_o),
                    unsigned(dut->overflow_o));
        return 1;
      }
      tick(dut);
      break;
    }
    tick(dut);
  }
  if (!done_seen) {
    std::printf("FAIL: run did not complete\n");
    return 1;
  }
  return 0;
}

static int run_error_cases(Vglobal_region_run_list_controller_v0_top* dut) {
  dut->clear_i = 1;
  tick(dut);
  dut->clear_i = 0;

  if (push_region(dut, 0x8000) != 0) return 1;
  if (start_run(dut, 2) != 0) return 1;
  for (int i = 0; i < 20; ++i) {
    if (dut->done_valid_o) {
      if (!dut->overflow_o || dut->reader_error_o || dut->issued_region_count_o != 0) {
        std::printf("FAIL: expected start_count overflow overflow=%u err=%u issued=%u\n",
                    unsigned(dut->overflow_o), unsigned(dut->reader_error_o), unsigned(dut->issued_region_count_o));
        return 1;
      }
      break;
    }
    tick(dut);
  }

  dut->clear_i = 1;
  tick(dut);
  dut->clear_i = 0;
  if (push_region(dut, 0x9000) != 0) return 1;
  if (start_run(dut, 1) != 0) return 1;
  for (int cyc = 0; cyc < 80; ++cyc) {
    if (dut->grdr_start_valid_o && dut->grdr_start_ready_i) {
      tick(dut);
      dut->grdr_walker_error_i = 1;
      dut->grdr_done_valid_i = 1;
      tick(dut);
      dut->grdr_done_valid_i = 0;
      dut->grdr_walker_error_i = 0;
      continue;
    }
    if (dut->done_valid_o) {
      if (!dut->reader_error_o || dut->overflow_o || dut->issued_region_count_o != 1) {
        std::printf("FAIL: expected propagated reader error err=%u overflow=%u issued=%u\n",
                    unsigned(dut->reader_error_o), unsigned(dut->overflow_o), unsigned(dut->issued_region_count_o));
        return 1;
      }
      tick(dut);
      return 0;
    }
    tick(dut);
  }
  std::printf("FAIL: reader error case timeout\n");
  return 1;
}

int run_test(int, char**) {
  auto* dut = new Vglobal_region_run_list_controller_v0_top;
  clear_inputs(dut);
  reset(dut);

  std::printf("  Test 1: run-header address list starts descriptor reader in order... ");
  if (run_nominal(dut) != 0) return 1;
  std::printf("PASS\n");

  std::printf("  Test 2: invalid count and reader errors are reported... ");
  if (run_error_cases(dut) != 0) return 1;
  std::printf("PASS\n");

  delete dut;
  std::printf("PASS: global_region_run_list_controller_v0 unit tests\n");
  return 0;
}
