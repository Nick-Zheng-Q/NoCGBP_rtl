#include <cstdio>
#include "verilated.h"
#include "Vba_reverse_index_lookup_top.h"

static void tick(Vba_reverse_index_lookup_top* dut) {
  dut->clk = 0; dut->eval(); dut->clk = 1; dut->eval();
}

int run_test(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* dut = new Vba_reverse_index_lookup_top;
  dut->rst_n = 0; dut->lookup_valid_i = 0; dut->affected_ready_i = 1;
  dut->source_x_i = 2; dut->source_y_i = 3; dut->source_node_id_i = 77; dut->source_is_factor_i = 1;
  for (int i = 0; i < 3; ++i) tick(dut);
  dut->rst_n = 1;
  dut->lookup_valid_i = 1;
  tick(dut);
  dut->lookup_valid_i = 0;
  int seen = 0;
  bool pass = true;
  for (int cycle = 0; cycle < 40; ++cycle) {
    dut->clk = 0; dut->eval();
    if (dut->error_valid_o) { std::printf("FAIL: unexpected lookup error\n"); pass = false; }
    if (dut->affected_valid_o) {
      int expected_id = seen == 0 ? 31 : 32;
      int expected_edge = seen == 0 ? 7 : 8;
      if (int(dut->affected_local_id_o) != expected_id || int(dut->affected_edge_idx_o) != expected_edge) {
        std::printf("FAIL: result %d id=%d edge=%d\n", seen, int(dut->affected_local_id_o), int(dut->affected_edge_idx_o));
        pass = false;
      }
      ++seen;
    }
    dut->clk = 1; dut->eval();
    if (seen == 2 && dut->lookup_ready_o) break;
  }
  if (seen != 2 || !dut->lookup_ready_o) { std::printf("FAIL: seen=%d ready=%d\n", seen, int(dut->lookup_ready_o)); pass = false; }

  // A different source coordinate must not alias the stored (2,3,77,factor) key.
  dut->source_y_i = 4;
  dut->lookup_valid_i = 1;
  tick(dut);
  dut->lookup_valid_i = 0;
  bool saw_error = false;
  for (int cycle = 0; cycle < 16; ++cycle) {
    dut->clk = 0; dut->eval();
    saw_error |= dut->error_valid_o;
    if (dut->affected_valid_o) {
      std::printf("FAIL: mismatched coordinate produced an affected entry\n");
      pass = false;
    }
    dut->clk = 1; dut->eval();
    if (saw_error && dut->lookup_ready_o) break;
  }
  if (!saw_error || !dut->lookup_ready_o) {
    std::printf("FAIL: coordinate mismatch did not terminate as an error\n");
    pass = false;
  }
  std::printf("ba_reverse_index_lookup %s\n", pass ? "PASS" : "FAIL");
  delete dut;
  return pass ? 0 : 1;
}
