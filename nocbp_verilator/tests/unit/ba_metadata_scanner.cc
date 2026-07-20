#include <cstdio>

#include "verilated.h"
#include "Vba_metadata_scanner_top.h"

static void tick(Vba_metadata_scanner_top* dut) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
}

static void reset(Vba_metadata_scanner_top* dut) {
  dut->rst_n = 0;
  dut->cmd_valid_i = 0;
  dut->cmd_node_id_i = 0;
  dut->adj_ready_i = 1;
  for (int i = 0; i < 3; ++i) tick(dut);
  dut->rst_n = 1;
  tick(dut);
}

static int scan_degree(Vba_metadata_scanner_top* dut, int node_id, int degree) {
  bool pass = true;
  bool info_seen = false;
  int seen = 0;

  reset(dut);
  dut->cmd_valid_i = 1;
  dut->cmd_node_id_i = node_id;
  tick(dut);
  dut->cmd_valid_i = 0;

  for (int cycle = 0; cycle < degree * 4 + 32; ++cycle) {
    dut->clk = 0;
    dut->eval();
    if (dut->info_valid_o) {
      info_seen = true;
      if (int(dut->info_adj_count_o) != degree) {
        std::printf("FAIL: node=%d info degree=%d expected=%d\n", node_id,
                    int(dut->info_adj_count_o), degree);
        pass = false;
      }
    }
    if (dut->adj_valid_o) {
      if (int(dut->adj_edge_idx_o) != seen || int(dut->adj_msg_slot_o) != seen ||
          int(dut->adj_neighbor_id_o) != seen || !dut->adj_is_local_o ||
          bool(dut->adj_last_o) != (seen == degree - 1)) {
        std::printf("FAIL: node=%d edge=%d idx=%d slot=%d neighbor=%d local=%d last=%d\n",
                    node_id, seen, int(dut->adj_edge_idx_o), int(dut->adj_msg_slot_o),
                    int(dut->adj_neighbor_id_o), int(dut->adj_is_local_o), int(dut->adj_last_o));
        pass = false;
      }
      ++seen;
    }
    dut->clk = 1;
    dut->eval();
    if (seen == degree && dut->cmd_ready_o) break;
  }

  if (!info_seen || seen != degree || !dut->cmd_ready_o) {
    std::printf("FAIL: node=%d info=%d seen=%d expected=%d ready=%d\n", node_id,
                int(info_seen), seen, degree, int(dut->cmd_ready_o));
    pass = false;
  }
  std::printf("  degree=%d %s\n", degree, pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

int run_test(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* dut = new Vba_metadata_scanner_top;
  int failures = 0;
  std::printf("BA metadata scanner high-degree tests:\n");
  failures += scan_degree(dut, 0, 0);
  failures += scan_degree(dut, 1, 8);
  failures += scan_degree(dut, 2, 287);
  failures += scan_degree(dut, 3, 2047);
  delete dut;
  return failures ? 1 : 0;
}
