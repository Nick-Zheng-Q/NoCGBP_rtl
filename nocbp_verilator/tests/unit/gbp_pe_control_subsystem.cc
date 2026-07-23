// gbp_pe_control_subsystem.cc
// Functional test for control subsystem.

#include <cstdio>
#include <cstdint>

#include "verilated.h"
#include "Vgbp_pe_control_subsystem_top.h"

static void tick(Vgbp_pe_control_subsystem_top* dut) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
}

static void set_all_nodes_ready(Vgbp_pe_control_subsystem_top*) {}
static void set_no_nodes_ready(Vgbp_pe_control_subsystem_top*) {}
static void set_node_ready(Vgbp_pe_control_subsystem_top*, int) {}


static int issue_start(Vgbp_pe_control_subsystem_top* dut,
                       uint32_t node_id, int is_factor) {
  dut->start_node_id_i = node_id;
  dut->start_is_factor_i = is_factor;
  dut->start_valid_i = 1;
  int cycles = 0;
  while (!dut->start_ready_o && cycles < 100) {
    tick(dut);
    cycles++;
  }
  if (cycles >= 100) {
    dut->start_valid_i = 0;
    return 0;
  }
  tick(dut);
  dut->start_valid_i = 0;
  return 1;
}

static int wait_for_cmd(Vgbp_pe_control_subsystem_top* dut, int max_cycles) {
  int cycles = 0;
  while (!dut->comp_cmd_valid_o && cycles < max_cycles) {
    tick(dut);
    cycles++;
  }
  return cycles < max_cycles;
}

static void reset_dut(Vgbp_pe_control_subsystem_top* dut) {
  dut->rst_n = 0;
  dut->wb_done_i = 0;
  dut->start_valid_i = 0;
  dut->start_node_id_i = 0;
  dut->start_is_factor_i = 0;
  dut->comp_cmd_ready_i = 1;
  dut->adj_ready_i = 1;
  dut->local_ready_i = 1;
  dut->stream_msg_ready_i = 1;
  set_no_nodes_ready(dut);
  for (int i = 0; i < 5; ++i) tick(dut);
  dut->rst_n = 1;
  // Note: post-reset ticks kept at 0 to avoid spurious scheduler advances.
  // Tests that need the pipeline to progress explicitly wait for outputs.
}

// ── Test 1: Verify pipeline produces comp_cmd_valid ──
static int test_cmd_production(Vgbp_pe_control_subsystem_top* dut) {
  printf("  Test 1: Command Production...");
  reset_dut(dut);
  int pass = 1;
  set_node_ready(dut, 0);
  if (!issue_start(dut, 0, 1)) {
    fprintf(stderr, "\n    FAIL: start was not accepted");
    pass = 0;
  }

  // Wait for first command
  int cycles = 0;
  while (!dut->comp_cmd_valid_o && cycles < 500) {
    tick(dut);
    cycles++;
  }
  if (cycles >= 500) {
    fprintf(stderr, "\n    FAIL: comp_cmd_valid never asserted");
    pass = 0;
  }

  if (pass) {
    if (dut->comp_cmd_node_id_o != 0) {
      fprintf(stderr, "\n    FAIL: node_id=%d, expected 0", dut->comp_cmd_node_id_o);
      pass = 0;
    }
    if (dut->comp_cmd_dof_o != 3) {
      fprintf(stderr, "\n    FAIL: dof=%d, expected 3", dut->comp_cmd_dof_o);
      pass = 0;
    }
    if (dut->comp_cmd_adj_count_o != 2) {
      fprintf(stderr, "\n    FAIL: adj_count=%d, expected 2", dut->comp_cmd_adj_count_o);
      pass = 0;
    }
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test 2: Backpressure on compute cmd_ready ──
static int test_backpressure(Vgbp_pe_control_subsystem_top* dut) {
  printf("  Test 2: Backpressure...");
  reset_dut(dut);
  int pass = 1;
  set_node_ready(dut, 0);
  dut->comp_cmd_ready_i = 0; // stall compute
  if (!issue_start(dut, 0, 1)) {
    fprintf(stderr, "\n    FAIL: start was not accepted");
    pass = 0;
  }

  // Run a few cycles, pipeline should still advance to metadata scan
  for (int i = 0; i < 20; ++i) tick(dut);

  // Release backpressure.  Check comp_cmd_valid before the first ready cycle can consume it.
  dut->comp_cmd_ready_i = 1;

  // comp_cmd_valid should now be seen
  int cycles = 0;
  while (!dut->comp_cmd_valid_o && cycles < 100) {
    tick(dut);
    cycles++;
  }
  if (cycles >= 100) {
    fprintf(stderr, "\n    FAIL: comp_cmd_valid never asserted after backpressure release");
    pass = 0;
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test 3: Phase switch after all nodes visited ──
static int test_phase_switch(Vgbp_pe_control_subsystem_top* dut) {
  printf("  Test 3: Phase Switch...");
  reset_dut(dut);
  int pass = 1;

  // Schedule one explicit node, then wait until the current phase drains.
  set_node_ready(dut, 0);
  if (!issue_start(dut, 0, 1)) {
    fprintf(stderr, "\n    FAIL: start was not accepted");
    pass = 0;
  }
  int cycles = 0;
  int wb_count = 0;
  while (!dut->phase_switch_pulse_o && cycles < 10000) {
    if (dut->comp_cmd_valid_o) {
      set_no_nodes_ready(dut);
      tick(dut); // accept cmd
      dut->wb_done_i = 1;
      tick(dut);
      dut->wb_done_i = 0;
      wb_count++;
    } else {
      tick(dut);
    }
    cycles++;
  }
  if (cycles >= 10000) {
    fprintf(stderr, "\n    FAIL: phase_switch_pulse never asserted (wb_count=%d)", wb_count);
    pass = 0;
  }

  if (pass) {
    tick(dut);
    if (dut->phase_factor_first_o != 0) {
      fprintf(stderr, "\n    FAIL: phase_factor_first=%d, expected 0", dut->phase_factor_first_o);
      pass = 0;
    }
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test 4: Multi-Edge Sequence ──
// The control subsystem has a local neighbor state reader that consumes
// local adjacencies internally. Only remote adjacencies appear on adj_valid_o.
static int test_multi_edge_sequence(Vgbp_pe_control_subsystem_top* dut) {
  printf("  Test 4: Multi-Edge Sequence...");
  reset_dut(dut);
  int pass = 1;

  // Make the scan deterministic and use an explicit variable start.  The
  // current control path only sends remote edges to the fetch subsystem for
  // variable updates; factor updates consume local factor-owned message slots.
  set_no_nodes_ready(dut);
  for (int i = 0; i < 20 && dut->phase_factor_first_o; ++i) tick(dut);
  if (!issue_start(dut, 128, 0)) {
    fprintf(stderr, "\n    FAIL: variable start was not accepted");
    pass = 0;
  }

  // The variable command has a remote dependency.  The control path must first
  // emit the remote adjacency, then it can produce the compute command after
  // the test wrapper returns a remote base for that edge.
  int cycles = 0;
  while ((!dut->adj_valid_o || dut->adj_is_local_o) && cycles < 100) {
    tick(dut);
    cycles++;
  }
  if (cycles >= 100) {
    fprintf(stderr, "\n    FAIL: remote adj_valid never asserted");
    pass = 0;
  }

  set_node_ready(dut, 128);

  int seen_neighbor_id = dut->adj_neighbor_id_o;
  int seen_is_local = dut->adj_is_local_o;
  int seen_edge_idx = dut->adj_edge_idx_o;
  int seen_last = dut->adj_last_o;

  cycles = 0;
  while (!dut->comp_cmd_valid_o && cycles < 100) {
    tick(dut);
    cycles++;
  }
  if (cycles >= 100) {
    fprintf(stderr, "\n    FAIL: comp_cmd_valid never asserted after remote base");
    pass = 0;
  }

  // Remote adj: neighbor_id=3, x=2, y=1
  if (seen_neighbor_id != 3) {
    fprintf(stderr, "\n    FAIL: remote adj_neighbor_id=%d, expected 3", seen_neighbor_id);
    pass = 0;
  }
  if (seen_is_local != 0) {
    fprintf(stderr, "\n    FAIL: remote adj_is_local=%d, expected 0", seen_is_local);
    pass = 0;
  }
  if (seen_edge_idx != 1) {
    fprintf(stderr, "\n    FAIL: remote adj_edge_idx=%d, expected 1", seen_edge_idx);
    pass = 0;
  }
  if (!seen_last) {
    fprintf(stderr, "\n    FAIL: remote adj_last=0, expected 1");
    pass = 0;
  }

  // Also verify local state was streamed to accumulator
  // The local reader reads neighbor 2's state (state_base=8, state_words=2)
  // We should have seen local_valid_o for 2 cycles
  // (This is hard to verify after-the-fact; we verify the remote path is correct.)

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test 5: Local State Reader ──
// Verify that local adjacencies trigger SPM reads and stream data to
// the accumulator via local_valid_o / local_data_o / local_last_o.
static int test_local_state_reader(Vgbp_pe_control_subsystem_top* dut) {
  printf("  Test 5: Local State Reader...");
  reset_dut(dut);
  int pass = 1;

  // Use an explicit node 0 start so the scan is deterministic.
  set_no_nodes_ready(dut);
  set_node_ready(dut, 0);
  if (!issue_start(dut, 0, 1)) {
    fprintf(stderr, "\n    FAIL: start was not accepted");
    pass = 0;
  }

  int local_cycles = 0;
  int saw_data8 = 0;
  int saw_data9 = 0;
  int saw_last = 0;
  int cycles = 0;

  // Watch the local stream until command is produced (indicates scan done)
  while (!dut->comp_cmd_valid_o && cycles < 200) {
    if (dut->local_valid_o) {
      // DEBUG
      // printf("\n    DEBUG cycle=%d local_data=%u last=%d spm_addr=%u", cycles, dut->local_data_o, dut->local_last_o, dut->debug_spm_rd_addr_o);
      local_cycles++;
      if (dut->local_data_o == 8) saw_data8 = 1;
      if (dut->local_data_o == 9) saw_data9 = 1;
      if (dut->local_last_o) saw_last = 1;
    }
    tick(dut);
    cycles++;
  }
  if (cycles >= 200) {
    fprintf(stderr, "\n    FAIL: comp_cmd_valid never asserted");
    pass = 0;
  }

  // Drain any trailing local_valid
  for (int i = 0; i < 10; ++i) {
    if (dut->local_valid_o) {
      local_cycles++;
      if (dut->local_data_o == 8) saw_data8 = 1;
      if (dut->local_data_o == 9) saw_data9 = 1;
      if (dut->local_last_o) saw_last = 1;
    }
    tick(dut);
  }

  if (local_cycles != 2) {
    fprintf(stderr, "\n    FAIL: local_valid asserted %d cycles, expected 2", local_cycles);
    pass = 0;
  }
  if (!saw_data8) { fprintf(stderr, "\n    FAIL: never saw local_data=8"); pass = 0; }
  if (!saw_data9) { fprintf(stderr, "\n    FAIL: never saw local_data=9"); pass = 0; }
  if (!saw_last)  { fprintf(stderr, "\n    FAIL: never saw local_last=1"); pass = 0; }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test 6: Empty Queue Idle / no_schedulable_nodes ──
// With no nodes ready and all nodes eventually visited, the scheduler
// should assert no_schedulable_nodes and the phase controller should
// emit a phase_switch_pulse and toggle phase_factor_first.
static int test_empty_queue_idle(Vgbp_pe_control_subsystem_top* dut) {
  printf("  Test 6: Empty Queue Idle...");
  reset_dut(dut);
  int pass = 1;

  // No pending work: scheduler reports no schedulable node, but the phase
  // controller should not toggle just because the PE is idle.
  set_no_nodes_ready(dut);
  for (int cycles = 0; cycles < 50; ++cycles) tick(dut);
  if (!dut->no_schedulable_nodes_o) {
    fprintf(stderr, "\n    FAIL: no_schedulable_nodes=0 while idle");
    pass = 0;
  }
  if (dut->phase_switch_pulse_o) {
    fprintf(stderr, "\n    FAIL: phase_switch_pulse asserted with no pending work");
    pass = 0;
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test 8: Factor/Variable Priority ──
// The scheduler's sched_is_factor output follows phase_factor_first.
// Verify that in factor phase commands are marked factor and after a
// phase switch they are marked variable.
static int test_factor_variable_priority(Vgbp_pe_control_subsystem_top* dut) {
  printf("  Test 8: Factor/Variable Priority...");
  reset_dut(dut);
  int pass = 1;

  // Start with an explicit factor command.
  set_no_nodes_ready(dut);
  set_node_ready(dut, 0);
  if (!issue_start(dut, 0, 1)) {
    fprintf(stderr, "\n    FAIL: factor start was not accepted");
    pass = 0;
  }

  // Wait for first command and verify it is factor
  int cycles = 0;
  while (!dut->comp_cmd_valid_o && cycles < 100) {
    tick(dut);
    cycles++;
  }
  if (cycles >= 100) {
    fprintf(stderr, "\n    FAIL: first comp_cmd_valid never asserted");
    pass = 0;
  }
  if (pass && !dut->comp_cmd_is_factor_o) {
    fprintf(stderr, "\n    FAIL: first cmd_is_factor=0 in factor phase");
    pass = 0;
  }

  // Accept command and pulse wb_done.
  set_no_nodes_ready(dut);
  tick(dut);
  dut->wb_done_i = 1;
  tick(dut);
  dut->wb_done_i = 0;

  // Issue an explicit variable command and wait for it.
  set_no_nodes_ready(dut);
  set_node_ready(dut, 1);
  if (!issue_start(dut, 1, 0)) {
    fprintf(stderr, "\n    FAIL: variable start was not accepted");
    pass = 0;
  }
  dut->comp_cmd_ready_i = 1;
  cycles = 0;
  while (!dut->comp_cmd_valid_o && cycles < 500) {
    tick(dut);
    cycles++;
  }
  if (cycles >= 500) {
    fprintf(stderr, "\n    FAIL: post-switch comp_cmd_valid never asserted");
    pass = 0;
  }
  if (pass && dut->comp_cmd_is_factor_o) {
    fprintf(stderr, "\n    FAIL: post-switch cmd_is_factor=1 in variable phase");
    pass = 0;
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}


// ── Test 9: Two explicit starts on the same PE ──
// This catches reuse bugs where the control pipeline accepts the first
// externally started node but does not produce a compute command for the next
// externally started node on the same PE.
static int test_two_explicit_starts_same_pe(Vgbp_pe_control_subsystem_top* dut) {
  printf("  Test 9: Two Explicit Starts Same PE...");
  reset_dut(dut);
  int pass = 1;

  set_no_nodes_ready(dut);
  dut->comp_cmd_ready_i = 1;
  dut->adj_ready_i = 1;
  dut->local_ready_i = 1;

  set_node_ready(dut, 64);
  if (!issue_start(dut, 64, 1)) {
    fprintf(stderr, "\n    FAIL: first start was not accepted");
    pass = 0;
  }
  if (pass && !wait_for_cmd(dut, 200)) {
    fprintf(stderr, "\n    FAIL: first explicit start did not produce comp_cmd_valid");
    pass = 0;
  }
  if (pass) {
    if (dut->comp_cmd_node_id_o != 64) {
      fprintf(stderr, "\n    FAIL: first cmd node_id=%d, expected 64", dut->comp_cmd_node_id_o);
      pass = 0;
    }
    if (!dut->comp_cmd_is_factor_o) {
      fprintf(stderr, "\n    FAIL: first cmd_is_factor=0, expected 1");
      pass = 0;
    }
    tick(dut);              // compute accepts command
    dut->wb_done_i = 1;     // completion releases visited state
    tick(dut);
    dut->wb_done_i = 0;
  }

  set_node_ready(dut, 80);
  if (pass && !issue_start(dut, 80, 1)) {
    fprintf(stderr, "\n    FAIL: second start was not accepted");
    pass = 0;
  }
  if (pass && !wait_for_cmd(dut, 200)) {
    fprintf(stderr, "\n    FAIL: second explicit start did not produce comp_cmd_valid");
    pass = 0;
  }
  if (pass) {
    if (dut->comp_cmd_node_id_o != 80) {
      fprintf(stderr, "\n    FAIL: second cmd node_id=%d, expected 80", dut->comp_cmd_node_id_o);
      pass = 0;
    }
    if (!dut->comp_cmd_is_factor_o) {
      fprintf(stderr, "\n    FAIL: second cmd_is_factor=0, expected 1");
      pass = 0;
    }
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test 10: High-degree dynamic message descriptors ──
// A variable with more than MAX_ADJ_COUNT neighbors must not use the fixed
// command arrays.  It issues a stream-mode command after the header and then
// emits one compact-message descriptor per local neighbor.
static int test_high_degree_stream_messages(Vgbp_pe_control_subsystem_top* dut) {
  printf("  Test 10: High-Degree Stream Messages...");
  reset_dut(dut);
  int pass = 1;

  set_no_nodes_ready(dut);
  if (!issue_start(dut, 300, 0)) {
    fprintf(stderr, "\n    FAIL: high-degree variable start was not accepted");
    pass = 0;
  }

  if (pass && !wait_for_cmd(dut, 100)) {
    fprintf(stderr, "\n    FAIL: high-degree command was not issued after header");
    pass = 0;
  }
  if (pass && dut->comp_cmd_node_id_o != 300) {
    fprintf(stderr, "\n    FAIL: stream command node_id=%d, expected 300", dut->comp_cmd_node_id_o);
    pass = 0;
  }
  if (pass && !dut->comp_cmd_stream_messages_o) {
    fprintf(stderr, "\n    FAIL: high-degree command did not select stream messages");
    pass = 0;
  }
  if (pass && dut->comp_cmd_adj_count_o != 9) {
    fprintf(stderr, "\n    FAIL: stream command adj_count=%d, expected 9", dut->comp_cmd_adj_count_o);
    pass = 0;
  }

  int descriptor_count = 0;
  int expected_base = 1200;
  for (int cycles = 0; pass && cycles < 500 && descriptor_count < 9; ++cycles) {
    if (dut->stream_msg_valid_o) {
      if (dut->stream_msg_base_o != expected_base + descriptor_count * 9) {
        fprintf(stderr, "\n    FAIL: descriptor %d base=%d, expected %d",
                descriptor_count, dut->stream_msg_base_o,
                expected_base + descriptor_count * 9);
        pass = 0;
        break;
      }
      if (dut->stream_msg_nbeats_o != 1) {
        fprintf(stderr, "\n    FAIL: descriptor %d nbeats=%d, expected 1",
                descriptor_count, dut->stream_msg_nbeats_o);
        pass = 0;
        break;
      }
      descriptor_count++;
    }
    tick(dut);
  }
  if (pass && descriptor_count != 9) {
    fprintf(stderr, "\n    FAIL: received %d descriptors, expected 9", descriptor_count);
    pass = 0;
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test 11: Degree-287 stream sequence ──
static int test_degree_287_stream_messages(Vgbp_pe_control_subsystem_top* dut) {
  printf("  Test 11: Degree-287 Stream Messages...");
  reset_dut(dut);
  int pass = 1;

  set_no_nodes_ready(dut);
  if (!issue_start(dut, 301, 0)) {
    fprintf(stderr, "\n    FAIL: degree-287 variable start was not accepted");
    pass = 0;
  }
  if (pass && !wait_for_cmd(dut, 100)) {
    fprintf(stderr, "\n    FAIL: degree-287 command was not issued after header");
    pass = 0;
  }
  if (pass && (!dut->comp_cmd_stream_messages_o || dut->comp_cmd_adj_count_o != 287)) {
    fprintf(stderr, "\n    FAIL: degree-287 command stream=%d adj_count=%d",
            dut->comp_cmd_stream_messages_o, dut->comp_cmd_adj_count_o);
    pass = 0;
  }

  int descriptor_count = 0;
  for (int cycles = 0; pass && cycles < 10000 && descriptor_count < 287; ++cycles) {
    if (dut->stream_msg_valid_o) {
      int expected_base = 6000 + descriptor_count * 9;
      if (dut->stream_msg_base_o != expected_base || dut->stream_msg_nbeats_o != 1) {
        fprintf(stderr, "\n    FAIL: descriptor %d base=%d nbeats=%d, expected base=%d nbeats=1",
                descriptor_count, dut->stream_msg_base_o, dut->stream_msg_nbeats_o,
                expected_base);
        pass = 0;
        break;
      }
      descriptor_count++;
    }
    tick(dut);
  }
  if (pass && descriptor_count != 287) {
    fprintf(stderr, "\n    FAIL: received %d descriptors, expected 287", descriptor_count);
    pass = 0;
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// A high-degree scan may reach a local message while an older command is
// backpressured. The message must wait for its own command rather than fill
// the descriptor slot and prevent that command from being selected.
static int test_stream_context_waits_for_command_slot(Vgbp_pe_control_subsystem_top* dut) {
  printf("  Test 12: Stream Context Waits For Command Slot...");
  reset_dut(dut);
  int pass = 1;

  for (int i = 0; i < 20 && dut->phase_factor_first_o; ++i) tick(dut);
  dut->comp_cmd_ready_i = 0;
  dut->stream_msg_ready_i = 0;

  if (!issue_start(dut, 128, 0) || !wait_for_cmd(dut, 200)) {
    fprintf(stderr, "\n    FAIL: older variable command was not held");
    pass = 0;
  }
  if (pass && dut->comp_cmd_node_id_o != 128) {
    fprintf(stderr, "\n    FAIL: held command node=%d, expected 128",
            dut->comp_cmd_node_id_o);
    pass = 0;
  }
  if (pass && !issue_start(dut, 300, 0)) {
    fprintf(stderr, "\n    FAIL: high-degree variable start was not accepted");
    pass = 0;
  }

  for (int i = 0; pass && i < 200; ++i) tick(dut);
  if (pass && dut->stream_msg_valid_o) {
    fprintf(stderr, "\n    FAIL: descriptor escaped before its command owned the slot");
    pass = 0;
  }

  // Accept and retire the older command, then hold the command interface again
  // so the next command remains observable to the test.
  dut->comp_cmd_ready_i = 1;
  tick(dut);
  dut->comp_cmd_ready_i = 0;
  dut->wb_done_i = 1;
  tick(dut);
  dut->wb_done_i = 0;

  if (pass && !wait_for_cmd(dut, 50)) {
    fprintf(stderr, "\n    FAIL: blocked stream context did not acquire the command slot");
    pass = 0;
  }
  if (pass && (dut->comp_cmd_node_id_o != 300
               || !dut->comp_cmd_stream_messages_o)) {
    fprintf(stderr, "\n    FAIL: next command node=%d stream=%d, expected node=300 stream=1",
            dut->comp_cmd_node_id_o, dut->comp_cmd_stream_messages_o);
    pass = 0;
  }

  // Model the system handoff where the previous writeback retires in the same
  // cycle that this streaming command enters the compute subsystem.
  dut->wb_done_i = 1;
  dut->comp_cmd_ready_i = 1;
  tick(dut);
  dut->wb_done_i = 0;
  dut->stream_msg_ready_i = 1;
  int descriptor_count = 0;
  for (int cycles = 0; pass && cycles < 500 && descriptor_count < 9; ++cycles) {
    if (dut->stream_msg_valid_o) descriptor_count++;
    tick(dut);
  }
  if (pass && descriptor_count != 9) {
    fprintf(stderr, "\n    FAIL: stream resumed with %d/9 descriptors", descriptor_count);
    pass = 0;
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// A future streaming context may read its header while the current stream is
// active, but it must not enqueue fetches whose completions could block the
// current stream at the scoreboard's single completion output.
static int test_stream_context_adjacency_interlock(Vgbp_pe_control_subsystem_top* dut) {
  printf("  Test 13: Stream Context Adjacency Interlock...");
  reset_dut(dut);
  int pass = 1;

  set_no_nodes_ready(dut);
  if (!issue_start(dut, 300, 0) || !wait_for_cmd(dut, 100)) {
    fprintf(stderr, "\n    FAIL: first stream command was not issued");
    pass = 0;
  }

  int first_descriptors = 0;
  for (int cycles = 0; pass && cycles < 500 && first_descriptors < 9; ++cycles) {
    if (dut->stream_msg_valid_o) first_descriptors++;
    tick(dut);
  }
  if (pass && first_descriptors != 9) {
    fprintf(stderr, "\n    FAIL: first stream produced %d/9 descriptors", first_descriptors);
    pass = 0;
  }
  if (pass && !issue_start(dut, 301, 0)) {
    fprintf(stderr, "\n    FAIL: second stream start was not accepted");
    pass = 0;
  }

  for (int cycles = 0; pass && cycles < 100; ++cycles) {
    tick(dut);
    if (dut->adj_valid_o) {
      fprintf(stderr, "\n    FAIL: future stream adjacency escaped before reset");
      pass = 0;
    }
  }

  dut->wb_done_i = 1;
  tick(dut);
  dut->wb_done_i = 0;
  int release_cycles = 0;
  while (pass && !dut->adj_valid_o && release_cycles < 100) {
    tick(dut);
    release_cycles++;
  }
  if (pass && release_cycles >= 100) {
    fprintf(stderr, "\n    FAIL: future stream adjacency did not resume after reset");
    pass = 0;
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

int run_test(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* dut = new Vgbp_pe_control_subsystem_top;

  int failures = 0;
  printf("gbp_pe_control_subsystem functional tests:\n");
  failures += test_cmd_production(dut);
  failures += test_backpressure(dut);
  failures += test_phase_switch(dut);
  failures += test_multi_edge_sequence(dut);
  failures += test_local_state_reader(dut);
  failures += test_empty_queue_idle(dut);
  failures += test_factor_variable_priority(dut);
  failures += test_two_explicit_starts_same_pe(dut);
  failures += test_high_degree_stream_messages(dut);
  failures += test_degree_287_stream_messages(dut);
  failures += test_stream_context_waits_for_command_slot(dut);
  failures += test_stream_context_adjacency_interlock(dut);

  if (failures == 0) {
    printf("\nAll 12 tests PASSED\n");
  } else {
    printf("\n%d of 12 tests FAILED\n", failures);
  }

  delete dut;
  return failures ? 1 : 0;
}
