// node_scheduler.cc
// Unit test for node_scheduler after replacing the old 2048-bit bitmap
// with a small explicit-work FIFO and compact var/factor bitmaps.

#include <cstdio>
#include <cstdlib>
#include <cstdint>

#include "verilated.h"
#include "Vnode_scheduler_top.h"

static constexpr int VAR_BASE = 128;
static constexpr int FAC_BASE = 512;

static void eval_fall(Vnode_scheduler_top* dut) {
  dut->clk = 0;
  dut->eval();
}

static void tick(Vnode_scheduler_top* dut) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
}

static void reset_dut(Vnode_scheduler_top* dut, int cycles = 3) {
  dut->rst_n = 0;
  dut->phase_factor_first_i = 1;
  dut->phase_switch_i = 0;
  dut->affected_valid_i = 0;
  dut->affected_local_id_i = 0;
  dut->affected_is_factor_i = 0;
  dut->affected_force_fifo_i = 0;
  dut->bitmap_wr_valid_i = 0;
  dut->bitmap_wr_is_factor_i = 0;
  dut->bitmap_wr_next_i = 0;
  dut->bitmap_wr_chunk_idx_i = 0;
  dut->bitmap_wr_data_i = 0;
  dut->bitmap_wr_mask_i = 0;
  dut->sched_ready_i = 0;
  for (int i = 0; i < cycles; ++i) tick(dut);
  dut->rst_n = 1;
  tick(dut);
}

static void push_explicit(Vnode_scheduler_top* dut, int node_id, bool is_factor) {
  dut->affected_valid_i = 1;
  dut->affected_local_id_i = node_id;
  dut->affected_is_factor_i = is_factor ? 1 : 0;
  dut->affected_force_fifo_i = 1;
  tick(dut);
  dut->affected_valid_i = 0;
  dut->affected_force_fifo_i = 0;
  tick(dut);
}

static void write_bitmap(Vnode_scheduler_top* dut, bool is_factor, bool next,
                         int chunk, uint64_t data, uint64_t mask) {
  dut->bitmap_wr_valid_i = 1;
  dut->bitmap_wr_is_factor_i = is_factor ? 1 : 0;
  dut->bitmap_wr_next_i = next ? 1 : 0;
  dut->bitmap_wr_chunk_idx_i = chunk;
  dut->bitmap_wr_data_i = data;
  dut->bitmap_wr_mask_i = mask;
  tick(dut);
  dut->bitmap_wr_valid_i = 0;
  tick(dut);
}


static int wait_sched(Vnode_scheduler_top* dut, int node_id, int is_factor, int max_cycles = 700) {
  for (int i = 0; i < max_cycles; ++i) {
    eval_fall(dut);
    if (dut->sched_valid_o && dut->sched_node_id_o == node_id && dut->sched_is_factor_o == is_factor) return 1;
    tick(dut);
  }
  eval_fall(dut);
  return dut->sched_valid_o && dut->sched_node_id_o == node_id && dut->sched_is_factor_o == is_factor;
}

static int wait_no_sched(Vnode_scheduler_top* dut, int max_cycles = 1600) {
  for (int i = 0; i < max_cycles; ++i) {
    eval_fall(dut);
    if (!dut->sched_valid_o && dut->no_schedulable_nodes_o) return 1;
    tick(dut);
  }
  eval_fall(dut);
  return !dut->sched_valid_o && dut->no_schedulable_nodes_o;
}

static void phase_switch_to(Vnode_scheduler_top* dut, bool old_factor_first, bool new_factor_first) {
  dut->phase_factor_first_i = old_factor_first ? 1 : 0;
  dut->phase_switch_i = 1;
  tick(dut);
  dut->phase_switch_i = 0;
  dut->phase_factor_first_i = new_factor_first ? 1 : 0;
  tick(dut);
}

static int test_explicit_fifo_order(Vnode_scheduler_top* dut) {
  printf("  Test Case 1: Explicit FIFO order...");
  reset_dut(dut);
  int pass = 1;
  push_explicit(dut, 7, true);
  push_explicit(dut, 3, false);
  eval_fall(dut);
  if (!dut->sched_valid_o || dut->sched_node_id_o != 7 || !dut->sched_is_factor_o) {
    fprintf(stderr, "\n    FAIL first explicit: valid=%d id=%d is_factor=%d", dut->sched_valid_o, dut->sched_node_id_o, dut->sched_is_factor_o);
    pass = 0;
  }
  dut->sched_ready_i = 1;
  tick(dut);
  eval_fall(dut);
  if (!dut->sched_valid_o || dut->sched_node_id_o != 3 || dut->sched_is_factor_o) {
    fprintf(stderr, "\n    FAIL second explicit: valid=%d id=%d is_factor=%d", dut->sched_valid_o, dut->sched_node_id_o, dut->sched_is_factor_o);
    pass = 0;
  }
  tick(dut);
  eval_fall(dut);
  if (!wait_no_sched(dut)) {
    fprintf(stderr, "\n    FAIL exhausted explicit queue");
    pass = 0;
  }
  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

static int test_factor_bitmap_current(Vnode_scheduler_top* dut) {
  printf("  Test Case 2: Factor current bitmap...");
  reset_dut(dut);
  int pass = 1;
  write_bitmap(dut, true, false, 0, 0x7, 0x7); // factor slots 0,1,2 -> ids 512,513,514
  dut->phase_factor_first_i = 1;
  int first = -1;
  for (int i = 0; i < 700; ++i) {
    eval_fall(dut);
    if (dut->sched_valid_o && dut->sched_is_factor_o && dut->sched_node_id_o >= FAC_BASE && dut->sched_node_id_o <= FAC_BASE + 2) { first = dut->sched_node_id_o; break; }
    tick(dut);
  }
  if (first < 0) {
    fprintf(stderr, "\n    FAIL factor first id=%d", dut->sched_node_id_o);
    pass = 0;
  }
  dut->sched_ready_i = 1;
  tick(dut);
  int second = -1;
  for (int i = 0; i < 700; ++i) {
    eval_fall(dut);
    if (dut->sched_valid_o && dut->sched_is_factor_o && dut->sched_node_id_o >= FAC_BASE && dut->sched_node_id_o <= FAC_BASE + 2 && dut->sched_node_id_o != first) { second = dut->sched_node_id_o; break; }
    tick(dut);
  }
  if (second < 0) {
    fprintf(stderr, "\n    FAIL factor second id=%d", dut->sched_node_id_o);
    pass = 0;
  }
  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

static int test_var_next_after_phase_switch(Vnode_scheduler_top* dut) {
  printf("  Test Case 3: Variable next bitmap after phase switch...");
  reset_dut(dut);
  int pass = 1;
  dut->phase_factor_first_i = 1;
  write_bitmap(dut, false, true, 0, 0x3, 0x3); // var slots 0,1 -> ids 128,129 next phase
  for (int i = 0; i < 80; ++i) tick(dut);
  eval_fall(dut);
  if (dut->sched_valid_o && !dut->sched_is_factor_o) {
    fprintf(stderr, "\n    FAIL var-next scheduled in factor phase");
    pass = 0;
  }
  phase_switch_to(dut, true, false);
  if (!wait_sched(dut, VAR_BASE, 0)) {
    fprintf(stderr, "\n    FAIL var after switch valid=%d id=%d is_factor=%d", dut->sched_valid_o, dut->sched_node_id_o, dut->sched_is_factor_o);
    pass = 0;
  }
  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

static int test_affected_compact_paths(Vnode_scheduler_top* dut) {
  printf("  Test Case 4: Affected compact paths...");
  reset_dut(dut);
  int pass = 1;
  dut->phase_factor_first_i = 0;
  dut->affected_valid_i = 1;
  dut->affected_local_id_i = VAR_BASE + 5;
  dut->affected_is_factor_i = 0;
  dut->affected_force_fifo_i = 0;
  tick(dut);
  dut->affected_valid_i = 0;
  if (!wait_sched(dut, VAR_BASE + 5, 0)) {
    fprintf(stderr, "\n    FAIL affected var id=%d", dut->sched_node_id_o);
    pass = 0;
  }

  reset_dut(dut);
  dut->phase_factor_first_i = 1;
  dut->affected_valid_i = 1;
  dut->affected_local_id_i = FAC_BASE + 4;
  dut->affected_is_factor_i = 1;
  dut->affected_force_fifo_i = 0;
  tick(dut);
  dut->affected_valid_i = 0;
  if (!wait_sched(dut, FAC_BASE + 4, 1)) {
    fprintf(stderr, "\n    FAIL affected factor id=%d", dut->sched_node_id_o);
    pass = 0;
  }
  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

int run_test(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* dut = new Vnode_scheduler_top;

  int failures = 0;
  printf("node_scheduler unit tests:\n");
  failures += test_explicit_fifo_order(dut);
  failures += test_factor_bitmap_current(dut);
  failures += test_var_next_after_phase_switch(dut);
  failures += test_affected_compact_paths(dut);

  if (failures == 0) {
    printf("\nAll 4 tests PASSED\n");
  } else {
    printf("\n%d of 4 tests FAILED\n", failures);
  }

  delete dut;
  return failures ? 1 : 0;
}
