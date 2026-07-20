#include <cstdio>

#include "verilated.h"
#include "Vcompleted_node_walker_top.h"

static void tick(Vcompleted_node_walker_top* dut) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
}

static void reset(Vcompleted_node_walker_top* dut) {
  dut->rst_n = 0;
  dut->done_valid_i = 0;
  dut->done_node_id_i = 0;
  dut->done_is_factor_i = 0;
  dut->done_generation_i = 0;
  dut->notif_ready_i = 1;
  for (int i = 0; i < 3; ++i) tick(dut);
  dut->rst_n = 1;
  tick(dut);
}

int run_test(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* dut = new Vcompleted_node_walker_top;
  bool pass = true;
  int seen = 0;
  reset(dut);

  // Drive more completions than the physical FIFO can hold. Zero-degree nodes
  // retire without notifications, so this isolates queue capacity and drain.
  int submitted = 0;
  int max_count = 0;
  bool saw_backpressure = false;
  for (int cycle = 0; cycle < 1000 && submitted < 64; ++cycle) {
    dut->done_valid_i = 1;
    dut->done_node_id_i = 100 + submitted;
    dut->done_is_factor_i = submitted & 1;
    dut->done_generation_i = submitted;
    dut->clk = 0;
    dut->eval();
    if (dut->done_ready_o) ++submitted;
    else saw_backpressure = true;
    if (int(dut->fifo_count_o) > max_count) max_count = dut->fifo_count_o;
    dut->clk = 1;
    dut->eval();
  }
  dut->done_valid_i = 0;
  for (int cycle = 0; cycle < 1000 && !dut->idle_o; ++cycle) tick(dut);
  if (submitted != 64 || !saw_backpressure || max_count != 16 || !dut->idle_o) {
    std::printf("FAIL: fifo submitted=%d max=%d backpressure=%d idle=%d\n", submitted,
                max_count, int(saw_backpressure), int(dut->idle_o));
    pass = false;
  }

  dut->done_valid_i = 1;
  dut->done_node_id_i = 17;
  dut->done_is_factor_i = 1;
  dut->done_generation_i = 9;
  tick(dut);
  dut->done_valid_i = 0;

  for (int cycle = 0; cycle < 2000; ++cycle) {
    dut->notif_ready_i = (cycle % 3) != 1;
    dut->clk = 0;
    dut->eval();
    if (dut->notif_valid_o) {
      if (int(dut->notif_source_node_id_o) != 17 || !dut->notif_source_is_factor_o ||
          int(dut->notif_generation_o) != 9 || int(dut->notif_edge_idx_o) != seen ||
          int(dut->notif_target_node_id_o) != seen) {
        std::printf("FAIL: edge=%d src=%d factor=%d gen=%d idx=%d target=%d\n", seen,
                    int(dut->notif_source_node_id_o), int(dut->notif_source_is_factor_o),
                    int(dut->notif_generation_o), int(dut->notif_edge_idx_o),
                    int(dut->notif_target_node_id_o));
        pass = false;
      }
      if (dut->notif_ready_i) ++seen;
    }
    dut->clk = 1;
    dut->eval();
    if (seen == 287 && dut->idle_o) break;
  }
  if (seen != 287 || !dut->idle_o) {
    std::printf("FAIL: seen=%d idle=%d\n", seen, int(dut->idle_o));
    pass = false;
  }
  std::printf("completed_node_walker %s\n", pass ? "PASS" : "FAIL");
  delete dut;
  return pass ? 0 : 1;
}
