// scoreboard_prefetcher.cc
// Unit test for scoreboard_prefetcher
// Test cases from docs/gbp_pe/verification/unit_tests/04_scoreboard_prefetcher.md
//
// NOTE: Updated for v2/v3 RTL where remote edges are auto-NOTIFIED on
// registration (adj_valid_i). rx_notif is only needed for race-case edges
// that were still IDLE when adj_valid arrived.

#include <cstdio>
#include <cstdlib>
#include "verilated.h"
#include "Vscoreboard_prefetcher_top.h"

static void tick(Vscoreboard_prefetcher_top* d) { d->clk=0; d->eval(); d->clk=1; d->eval(); }
static void eval_fall(Vscoreboard_prefetcher_top* d) { d->clk=0; d->eval(); }

static void reset_dut(Vscoreboard_prefetcher_top* d) {
  d->rst_n=0; d->rx_notif_valid_i=0; d->rx_notif_source_node_id_i=0;
  d->rx_notif_is_factor_i=0; d->rx_notif_source_x_i=0; d->rx_notif_source_y_i=0;
  d->fetch_req_ready_i=1; d->complete_valid_i=0; d->complete_txn_id_i=0;
  d->complete_node_id_i=0; d->complete_consumer_node_id_i=0;
  d->staging_reserve_ready_i=1; d->staging_batch_closed_i=0;
  d->remote_message_ready_i=1;
  d->adj_valid_i=0; d->adj_neighbor_id_i=0; d->adj_neighbor_x_i=0;
  d->adj_neighbor_y_i=0; d->adj_is_local_i=0; d->adj_last_i=0;
  d->adj_edge_idx_i=0; d->adj_current_node_id_i=0;
  d->reset_valid_i=0; d->reset_node_id_i=0; d->reset_is_factor_i=0;
  for(int i=0;i<5;i++) tick(d); d->rst_n=1; for(int i=0;i<3;i++) tick(d);
}

static void reg_edge(Vscoreboard_prefetcher_top* d, uint16_t cur, uint16_t nbr,
                      uint8_t nx, uint8_t ny, int local, int idx, int last) {
  int old_ready = d->fetch_req_ready_i;
  d->fetch_req_ready_i = 0;  // prevent premature fetch issue during registration
  d->adj_valid_i=1; d->adj_current_node_id_i=cur; d->adj_neighbor_id_i=nbr;
  d->adj_neighbor_x_i=nx; d->adj_neighbor_y_i=ny; d->adj_is_local_i=local;
  d->adj_edge_idx_i=idx; d->adj_last_i=last; tick(d);
  d->adj_valid_i=0; tick(d);
  d->fetch_req_ready_i = old_ready;
}

static void send_notif(Vscoreboard_prefetcher_top* d, uint16_t src, uint8_t sx, uint8_t sy) {
  d->rx_notif_valid_i=1; d->rx_notif_source_node_id_i=src;
  d->rx_notif_source_x_i=sx; d->rx_notif_source_y_i=sy;
  d->fetch_req_ready_i=0; tick(d); d->rx_notif_valid_i=0;
  for(int i=0;i<5;i++) tick(d); d->fetch_req_ready_i=1;
}

static int consume_fetch(Vscoreboard_prefetcher_top* d) {
  d->fetch_req_ready_i=1;
  for(int i=0;i<10;i++) {
    eval_fall(d);
    if(d->fetch_req_valid_o) {
      int t=d->fetch_req_txn_id_o;
      tick(d);
      d->fetch_req_ready_i=0;
      for(int j=0;j<3;j++) tick(d);
      return t;
    }
    tick(d);
  }
  d->fetch_req_ready_i=0; return -1;
}

static int consume_fetch_with_staging_base(Vscoreboard_prefetcher_top* d, int* staging_base) {
  d->fetch_req_ready_i=1;
  for(int i=0;i<10;i++) {
    eval_fall(d);
    if(d->fetch_req_valid_o) {
      int t=d->fetch_req_txn_id_o;
      *staging_base=d->staging_reserve_base_o;
      if(d->staging_reserve_txn_id_o != t) return -1;
      tick(d); d->fetch_req_ready_i=0; for(int j=0;j<3;j++) tick(d);
      return t;
    }
    tick(d);
  }
  d->fetch_req_ready_i=0;
  return -1;
}

static void complete_fetch(Vscoreboard_prefetcher_top* d, int txn, uint16_t consumer_node) {
  d->complete_valid_i=1; d->complete_txn_id_i=txn; d->complete_consumer_node_id_i=consumer_node; tick(d);
  d->complete_valid_i=0; d->complete_consumer_node_id_i=0; for(int i=0;i<3;i++) tick(d);
}

#define READY(n) ((d->node_ready_o >> (n)) & 1)

static int test_single_edge(Vscoreboard_prefetcher_top* d) {
  printf("  Test Case 1: Single Edge Lifecycle...");
  reset_dut(d); int pass=1;
  reg_edge(d, 20, 0x10, 2, 1, 0, 0, 1);
  send_notif(d, 0x10, 2, 1);
  int txn=consume_fetch(d);
  if(txn<0) { fprintf(stderr,"\n    FAIL: no fetch"); pass=0; }
  eval_fall(d);
  if(d->scoreboard_occupancy_o!=1) { fprintf(stderr,"\n    FAIL: occ=%d exp 1",d->scoreboard_occupancy_o); pass=0; }
  complete_fetch(d, txn, 20);
  eval_fall(d);
  if(d->scoreboard_occupancy_o!=0) { fprintf(stderr,"\n    FAIL: occ=%d exp 0",d->scoreboard_occupancy_o); pass=0; }
  printf("%s\n",pass?"PASS":"FAIL"); return pass?0:1;
}

static int test_node_readiness(Vscoreboard_prefetcher_top* d) {
  printf("  Test Case 2: Multiple Edges, Node Readiness...");
  reset_dut(d); int pass=1;
  reg_edge(d, 20, 0x10, 2, 1, 0, 0, 0);
  reg_edge(d, 20, 0x11, 3, 2, 0, 1, 1);
  eval_fall(d);
  if(READY(20)) { fprintf(stderr,"\n    FAIL: node_ready[20]=1 before notif"); pass=0; }
  // In v2/v3, remote edges are auto-NOTIFIED on registration.
  // consume_fetch advances all pending edges to IN_FLIGHT.
  int t0=consume_fetch(d); if(t0<0) { fprintf(stderr,"\n    FAIL: no fetch e0"); pass=0; }
  complete_fetch(d, t0, 20);
  eval_fall(d);
  if(READY(20)) { fprintf(stderr,"\n    FAIL: node_ready[20]=1 before second fetch completes"); pass=0; }
  int t1=consume_fetch(d); if(t1<0) { fprintf(stderr,"\n    FAIL: no fetch e1"); pass=0; }
  complete_fetch(d, t1, 20);
  eval_fall(d);
  if(!READY(20)) { fprintf(stderr,"\n    FAIL: node_ready[20]=0 after both complete"); pass=0; }
  printf("%s\n",pass?"PASS":"FAIL"); return pass?0:1;
}

static int test_local_edge(Vscoreboard_prefetcher_top* d) {
  printf("  Test Case 3: Local Edge Immediate Ready...");
  reset_dut(d); int pass=1;
  reg_edge(d, 20, 0x10, 1, 0, 1, 0, 0);
  reg_edge(d, 20, 0x11, 3, 2, 0, 1, 1);
  eval_fall(d);
  if(READY(20)) { fprintf(stderr,"\n    FAIL: node_ready[20]=1 with remote IDLE"); pass=0; }
  send_notif(d, 0x11, 3, 2);
  int t=consume_fetch(d); if(t>=0) complete_fetch(d, t, 20);
  eval_fall(d);
  if(!READY(20)) { fprintf(stderr,"\n    FAIL: node_ready[20]=0 after both ready"); pass=0; }
  printf("%s\n",pass?"PASS":"FAIL"); return pass?0:1;
}

static int test_duplicate_notification(Vscoreboard_prefetcher_top* d) {
  printf("  Test Case 4: Duplicate Notification...");
  reset_dut(d); int pass = 1;
  reg_edge(d, 30, 0x20, 2, 1, 0, 0, 1);
  // First notification (no-op in v2/v3; edge already NOTIFIED)
  send_notif(d, 0x20, 2, 1);
  int t0 = consume_fetch(d);
  if (t0 < 0) { fprintf(stderr, "\n    FAIL: no fetch on first notif"); pass = 0; }
  // Duplicate notification for same edge
  send_notif(d, 0x20, 2, 1);
  // Should not issue another fetch because edge is already IN_FLIGHT
  d->fetch_req_ready_i = 1;
  for (int i = 0; i < 10; i++) {
    eval_fall(d);
    if (d->fetch_req_valid_o) {
      fprintf(stderr, "\n    FAIL: duplicate notif issued extra fetch"); pass = 0; break;
    }
    tick(d);
  }
  complete_fetch(d, t0, 30);
  eval_fall(d);
  if (d->scoreboard_occupancy_o != 0) {
    fprintf(stderr, "\n    FAIL: occ=%d exp 0", d->scoreboard_occupancy_o); pass = 0;
  }
  if (!READY(30)) { fprintf(stderr, "\n    FAIL: node_ready[30]=0 after complete"); pass = 0; }
  printf("%s\n", pass ? "PASS" : "FAIL"); return pass ? 0 : 1;
}

static int test_out_of_order_complete(Vscoreboard_prefetcher_top* d) {
  printf("  Test Case 5: Concurrent Sources, Out-of-Order Completion...");
  reset_dut(d); int pass = 1;
  // Two edges for node 40
  reg_edge(d, 40, 0x30, 1, 0, 0, 0, 0);
  reg_edge(d, 40, 0x31, 2, 0, 0, 1, 1);
  // In v2/v3, remote edges are auto-NOTIFIED on registration.
  // consume_fetch advances all pending edges to IN_FLIGHT.
  int t0 = consume_fetch(d);
  if (t0 < 0) { fprintf(stderr, "\n    FAIL: no fetch"); pass = 0; }
  int t1 = consume_fetch(d);
  if (t1 < 0 || t1 == t0) { fprintf(stderr, "\n    FAIL: no concurrent second fetch"); pass = 0; }
  eval_fall(d);
  if (d->scoreboard_occupancy_o != 2) {
    fprintf(stderr, "\n    FAIL: occ=%d exp 2", d->scoreboard_occupancy_o); pass = 0;
  }
  complete_fetch(d, t1, 40);
  eval_fall(d);
  if (READY(40)) { fprintf(stderr, "\n    FAIL: node_ready[40]=1 after newer txn completed first"); pass = 0; }
  if (d->scoreboard_occupancy_o != 1) {
    fprintf(stderr, "\n    FAIL: occ=%d exp 1 after newer txn", d->scoreboard_occupancy_o); pass = 0;
  }
  complete_fetch(d, t0, 40);
  eval_fall(d);
  if (!READY(40)) { fprintf(stderr, "\n    FAIL: node_ready[40]=0 after both done"); pass = 0; }
  printf("%s\n", pass ? "PASS" : "FAIL"); return pass ? 0 : 1;
}

static int test_same_source_parallelism(Vscoreboard_prefetcher_top* d) {
  printf("  Test Case 10: Same Source Parallelism...");
  reset_dut(d); int pass = 1;
  reg_edge(d, 52, 0x70, 3, 2, 0, 0, 0);
  reg_edge(d, 52, 0x71, 3, 2, 0, 1, 1);
  int t0 = consume_fetch(d);
  if (t0 < 0) { fprintf(stderr, "\n    FAIL: no first fetch"); pass = 0; }
  int t1 = consume_fetch(d);
  if (t1 < 0 || t1 == t0) {
    fprintf(stderr, "\n    FAIL: second same-source fetch did not issue in parallel"); pass = 0;
  }
  eval_fall(d);
  if (d->scoreboard_occupancy_o != 2) {
    fprintf(stderr, "\n    FAIL: occ=%d exp 2", d->scoreboard_occupancy_o); pass = 0;
  }
  complete_fetch(d, t1, 52);
  eval_fall(d);
  if (READY(52)) {
    fprintf(stderr, "\n    FAIL: node became ready after one of two completions"); pass = 0;
  }
  complete_fetch(d, t0, 52);
  eval_fall(d);
  if (!READY(52) || d->scoreboard_occupancy_o != 0) {
    fprintf(stderr, "\n    FAIL: final ready=%d occ=%d", READY(52), d->scoreboard_occupancy_o); pass = 0;
  }
  printf("%s\n", pass ? "PASS" : "FAIL"); return pass ? 0 : 1;
}

static int test_remote_message_fifo(Vscoreboard_prefetcher_top* d) {
  printf("  Test Case 12: Remote Message FIFO Backpressure...");
  reset_dut(d); int pass = 1;
  reg_edge(d, 54, 0x74, 1, 1, 0, 0, 0);
  reg_edge(d, 55, 0x75, 2, 2, 0, 0, 1);
  int t0 = consume_fetch(d);
  int t1 = consume_fetch(d);
  if (t0 < 0 || t1 < 0) { fprintf(stderr, "\n    FAIL: missing fetches"); pass = 0; }
  d->remote_message_ready_i = 0;
  complete_fetch(d, t0, 54);
  complete_fetch(d, t1, 55);
  eval_fall(d);
  if (!d->remote_message_valid_o || d->remote_message_consumer_node_id_o != 54) {
    fprintf(stderr, "\n    FAIL: first notification missing or reordered"); pass = 0;
  }
  d->remote_message_ready_i = 1;
  tick(d); eval_fall(d);
  if (!d->remote_message_valid_o || d->remote_message_consumer_node_id_o != 55) {
    fprintf(stderr, "\n    FAIL: second notification was not retained"); pass = 0;
  }
  tick(d); eval_fall(d);
  if (d->remote_message_valid_o) {
    fprintf(stderr, "\n    FAIL: notification FIFO did not drain"); pass = 0;
  }
  printf("%s\n", pass ? "PASS" : "FAIL"); return pass ? 0 : 1;
}

static int test_duplicate_completion_ignored(Vscoreboard_prefetcher_top* d) {
  printf("  Test Case 11: Duplicate Completion Ignored...");
  reset_dut(d); int pass = 1;
  reg_edge(d, 53, 0x72, 1, 1, 0, 0, 0);
  reg_edge(d, 53, 0x73, 2, 2, 0, 1, 1);
  int t0 = consume_fetch(d), t1 = consume_fetch(d);
  complete_fetch(d, t0, 53);
  complete_fetch(d, t0, 53);
  eval_fall(d);
  if (d->scoreboard_occupancy_o != 1 || READY(53)) {
    fprintf(stderr, "\n    FAIL: duplicate changed occ=%d ready=%d", d->scoreboard_occupancy_o, READY(53)); pass = 0;
  }
  complete_fetch(d, t1, 53);
  eval_fall(d);
  if (d->scoreboard_occupancy_o != 0 || !READY(53)) {
    fprintf(stderr, "\n    FAIL: final occ=%d ready=%d", d->scoreboard_occupancy_o, READY(53)); pass = 0;
  }
  printf("%s\n", pass ? "PASS" : "FAIL"); return pass ? 0 : 1;
}

static int test_reset_inflight(Vscoreboard_prefetcher_top* d) {
  printf("  Test Case 6: Reset During In-Flight...");
  reset_dut(d); int pass = 1;
  reg_edge(d, 50, 0x40, 3, 1, 0, 0, 1);
  send_notif(d, 0x40, 3, 1);
  int t = consume_fetch(d);
  if (t < 0) { fprintf(stderr, "\n    FAIL: no fetch"); pass = 0; }
  eval_fall(d);
  if (d->scoreboard_occupancy_o != 1) {
    fprintf(stderr, "\n    FAIL: occ=%d exp 1", d->scoreboard_occupancy_o); pass = 0;
  }
  // Reset the node
  d->reset_valid_i = 1; d->reset_node_id_i = 50; d->reset_is_factor_i = 0;
  tick(d); d->reset_valid_i = 0;
  for (int i = 0; i < 3; i++) tick(d);
  eval_fall(d);
  // Reset removes the consumer context but cannot cancel a NoC response that
  // may already be in flight. Keep the physical slot occupied until that
  // response completes, otherwise a later request could overwrite its data.
  if (d->scoreboard_occupancy_o != 1) {
    fprintf(stderr, "\n    FAIL: occ=%d exp 1 while stale response drains", d->scoreboard_occupancy_o); pass = 0;
  }
  if (READY(50)) { fprintf(stderr, "\n    FAIL: node_ready[50]=1 after reset"); pass = 0; }
  complete_fetch(d, t, 50);
  eval_fall(d);
  if (d->scoreboard_occupancy_o != 0) {
    fprintf(stderr, "\n    FAIL: occ=%d exp 0 after stale completion", d->scoreboard_occupancy_o); pass = 0;
  }
  printf("%s\n", pass ? "PASS" : "FAIL"); return pass ? 0 : 1;
}

static int test_serialized_fetches(Vscoreboard_prefetcher_top* d) {
  printf("  Test Case 7: Serialized Fetches...");
  reset_dut(d); int pass = 1;
  for (int i = 0; i < 4; i++) {
    reg_edge(d, 60, 0x50 + i, 1, 0, 0, i, i == 3);
  }
  for (int i = 0; i < 4; i++) {
    int t = consume_fetch(d);
    if (t < 0) { fprintf(stderr, "\n    FAIL: no fetch for edge %d", i); pass = 0; break; }
    eval_fall(d);
    if (d->scoreboard_occupancy_o != 1) {
      fprintf(stderr, "\n    FAIL: occ=%d exp 1 while fetch in flight", d->scoreboard_occupancy_o); pass = 0;
    }
    complete_fetch(d, t, 60);
  }
  eval_fall(d);
  if (!READY(60)) { fprintf(stderr, "\n    FAIL: node_ready[60]=0 after serialized fetches"); pass = 0; }
  if (d->scoreboard_occupancy_o != 0) { fprintf(stderr, "\n    FAIL: occ=%d exp 0", d->scoreboard_occupancy_o); pass = 0; }
  printf("%s\n", pass ? "PASS" : "FAIL"); return pass ? 0 : 1;
}

static int test_adj_ready_basic(Vscoreboard_prefetcher_top* d) {
  printf("  Test Case 8: Adj Ready Basic...");
  reset_dut(d); int pass = 1;
  eval_fall(d);
  if (!d->adj_ready_o) { fprintf(stderr, "\n    FAIL: adj_ready=0 after reset"); pass = 0; }

  // The input buffer may accept one adjacency while staging is closed, but it
  // must not process that adjacency until staging reopens.
  d->staging_batch_closed_i = 1;
  d->adj_valid_i = 1;
  d->adj_current_node_id_i = 20;
  d->adj_neighbor_id_i = 21;
  d->adj_is_local_i = 1;
  d->adj_last_i = 1;
  tick(d);
  d->adj_valid_i = 0;
  eval_fall(d);
  if (d->adj_ready_o) { fprintf(stderr, "\n    FAIL: adj_ready=1 after closed-cycle buffer fill"); pass = 0; }
  if (READY(20)) { fprintf(stderr, "\n    FAIL: node_ready[20]=1 while staging batch closed"); pass = 0; }

  d->staging_batch_closed_i = 0;
  tick(d);
  eval_fall(d);
  if (!d->adj_ready_o) { fprintf(stderr, "\n    FAIL: adj_ready=0 after buffered edge processed"); pass = 0; }
  if (!READY(20)) { fprintf(stderr, "\n    FAIL: node_ready[20]=0 after staging reopened"); pass = 0; }
  printf("%s\n", pass ? "PASS" : "FAIL"); return pass ? 0 : 1;
}

static int test_staging_slot_wrap(Vscoreboard_prefetcher_top* d) {
  printf("  Test Case 9: staging slot wrap after 32 transactions...");
  reset_dut(d); int pass = 1;
  for (int i = 0; i < 33; i++) {
    reg_edge(d, 61, 0x80 + i, 1, 0, 0, i, i == 32);
  }
  for (int i = 0; i < 33; i++) {
    int staging_base = -1;
    int t = consume_fetch_with_staging_base(d, &staging_base);
    if (t < 0) {
      fprintf(stderr, "\n    FAIL: no fetch for transaction %d", i); pass = 0; break;
    }
    int expected_base = 0x3BC0 + ((t & 31) * 34);
    if (staging_base != expected_base) {
      fprintf(stderr, "\n    FAIL: txn %d base=0x%x expected 0x%x", t, staging_base, expected_base);
      pass = 0;
    }
    if (i == 32 && (t != 32 || staging_base != 0x3BC0)) {
      fprintf(stderr, "\n    FAIL: txn 32 did not reuse physical slot 0"); pass = 0;
    }
    complete_fetch(d, t, 61);
  }
  eval_fall(d);
  if (!READY(61)) { fprintf(stderr, "\n    FAIL: node_ready[61]=0 after all fetches"); pass = 0; }
  if (d->scoreboard_occupancy_o != 0) {
    fprintf(stderr, "\n    FAIL: occ=%d exp 0", d->scoreboard_occupancy_o); pass = 0;
  }
  printf("%s\n", pass ? "PASS" : "FAIL"); return pass ? 0 : 1;
}

int run_test(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* d = new Vscoreboard_prefetcher_top;
  int f = 0;
  printf("scoreboard_prefetcher unit tests:\n");
  f += test_single_edge(d);
  f += test_node_readiness(d);
  f += test_local_edge(d);
  f += test_duplicate_notification(d);
  f += test_out_of_order_complete(d);
  f += test_reset_inflight(d);
  f += test_serialized_fetches(d);
  f += test_adj_ready_basic(d);
  f += test_staging_slot_wrap(d);
  f += test_same_source_parallelism(d);
  f += test_duplicate_completion_ignored(d);
  f += test_remote_message_fifo(d);
  printf(f ? "\n%d of 12 tests FAILED\n" : "\nAll 12 tests PASSED\n", f);
  delete d; return f ? 1 : 0;
}
