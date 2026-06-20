// response_collector.cc
// Unit test for response_collector
// Test cases from docs/gbp_pe/verification/unit_tests/07_response_collector.md

#include <cstdio>
#include <cstdlib>

#include "verilated.h"
#include "Vresponse_collector_top.h"

static void tick(Vresponse_collector_top* dut) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
}

static void eval_fall(Vresponse_collector_top* dut) {
  dut->clk = 0;
  dut->eval();
}

static void reset_dut(Vresponse_collector_top* dut) {
  dut->rst_n = 0;
  dut->rx_valid_i = 0;
  dut->rx_is_factor_i = 0;
  dut->rx_state_words_i = 0;
  dut->rx_data_i = 0;
  dut->rx_data_valid_i = 0;
  dut->rx_last_i = 0;
  dut->rx_done_valid_i = 0;
  dut->rx_txn_id_i = 0;
  dut->rx_node_id_i = 0;
  dut->rx_consumer_node_id_i = 0;
  dut->remote_ready_i = 1;
  dut->staging_wr_ready_i = 1;
  dut->staging_reserve_valid_i = 0;
  dut->staging_reserve_words_i = 0;
  dut->staging_batch_done_i = 0;
  for (int i = 0; i < 5; ++i) tick(dut);
  dut->rst_n = 1;
  for (int i = 0; i < 3; ++i) tick(dut);
}

static int wait_complete(Vresponse_collector_top* dut, int max_cycles = 20) {
  for (int i = 0; i < max_cycles; ++i) {
    eval_fall(dut);
    if (dut->complete_valid_o) return 1;
    tick(dut);
  }
  return 0;
}

static int wait_staging_write(Vresponse_collector_top* dut, uint32_t* addr, int max_cycles = 20) {
  for (int i = 0; i < max_cycles; ++i) {
    eval_fall(dut);
    if (dut->staging_wr_valid_o) {
      *addr = dut->staging_wr_addr_o;
      return 1;
    }
    tick(dut);
  }
  return 0;
}

static void send_done(Vresponse_collector_top* dut, uint32_t node_id,
                      uint32_t consumer_node_id, uint32_t txn_id) {
  dut->rx_valid_i = 1;
  dut->rx_data_valid_i = 0;
  dut->rx_last_i = 0;
  dut->rx_done_valid_i = 1;
  dut->rx_node_id_i = node_id;
  dut->rx_consumer_node_id_i = consumer_node_id;
  dut->rx_txn_id_i = txn_id;
  tick(dut);
  dut->rx_valid_i = 0;
  dut->rx_done_valid_i = 0;
}

// ── Test Case 1: Normal Response Collection ──
static int test_normal(Vresponse_collector_top* dut) {
  printf("  Test Case 1: Normal Response Collection...");
  reset_dut(dut);
  int pass = 1;

  // Metadata
  dut->rx_valid_i = 1;
  dut->rx_is_factor_i = 0;
  dut->rx_state_words_i = 2;
  tick(dut);

  // Data word 0
  dut->rx_data_valid_i = 1;
  dut->rx_data_i = 0xAAAA;
  dut->rx_last_i = 0;
  eval_fall(dut);
  if (!dut->remote_valid_o || dut->remote_data_o != 0xAAAA) {
    fprintf(stderr, "\n    FAIL: data word 0 mismatch");
    pass = 0;
  }
  if (dut->remote_last_o) {
    fprintf(stderr, "\n    FAIL: remote_last=1 on word 0");
    pass = 0;
  }
  tick(dut);

  // Data word 1 (last)
  dut->rx_data_i = 0xBBBB;
  dut->rx_last_i = 1;
  eval_fall(dut);
  if (!dut->remote_valid_o || dut->remote_data_o != 0xBBBB) {
    fprintf(stderr, "\n    FAIL: data word 1 mismatch");
    pass = 0;
  }
  if (!dut->remote_last_o) {
    fprintf(stderr, "\n    FAIL: remote_last=0 on last word");
    pass = 0;
  }
  tick(dut);

  // Done.  Completion is delayed until the assembled beat has drained to SPM.
  send_done(dut, 0x10, 0x20, 0x03);
  if (!wait_complete(dut)) {
    fprintf(stderr, "\n    FAIL: complete_valid=0");
    pass = 0;
  }
  eval_fall(dut);
  if (!dut->complete_valid_o) {
    fprintf(stderr, "\n    FAIL: complete_valid=0");
    pass = 0;
  }
  if (dut->complete_txn_id_o != 0x03) {
    fprintf(stderr, "\n    FAIL: complete_txn_id=0x%x, expected 0x03", dut->complete_txn_id_o);
    pass = 0;
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test Case 2: Backpressure ──
static int test_backpressure(Vresponse_collector_top* dut) {
  printf("  Test Case 2: Backpressure...");
  reset_dut(dut);
  int pass = 1;

  // Metadata
  dut->rx_valid_i = 1;
  dut->rx_state_words_i = 1;
  tick(dut);

  // Data with remote_ready=0
  dut->remote_ready_i = 0;
  dut->rx_data_valid_i = 1;
  dut->rx_data_i = 0xCCCC;
  dut->rx_last_i = 1;
  eval_fall(dut);

  // remote_valid should still be asserted (pass-through)
  if (!dut->remote_valid_o) {
    fprintf(stderr, "\n    FAIL: remote_valid=0 with backpressure");
    pass = 0;
  }

  // rx_ready should always be 1
  if (!dut->rx_ready_o) {
    fprintf(stderr, "\n    FAIL: rx_ready=0");
    pass = 0;
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test Case 3: complete_node_id and complete_consumer_node_id ──
static int test_complete_ids(Vresponse_collector_top* dut) {
  printf("  Test Case 3: complete_node_id passthrough...");
  reset_dut(dut);
  int pass = 1;

  dut->rx_valid_i = 1;
  dut->rx_state_words_i = 2;
  dut->rx_node_id_i = 0x123;
  dut->rx_consumer_node_id_i = 0x2AB;  // 10-bit max
  tick(dut);

  dut->rx_valid_i = 0;
  dut->rx_data_valid_i = 1;
  dut->rx_data_i = 0xAAAA;
  dut->rx_last_i = 0;
  tick(dut);

  dut->rx_data_i = 0xBBBB;
  dut->rx_last_i = 1;
  tick(dut);

  dut->rx_data_valid_i = 0;
  send_done(dut, 0x123, 0x2AB, 0x05);
  if (!wait_complete(dut)) {
    fprintf(stderr, "\n    FAIL: complete_valid=0");
    pass = 0;
  }
  eval_fall(dut);

  if (!dut->complete_valid_o) {
    fprintf(stderr, "\n    FAIL: complete_valid=0");
    pass = 0;
  }
  if (dut->complete_node_id_o != 0x123) {
    fprintf(stderr, "\n    FAIL: complete_node_id=0x%x, expected 0x123", dut->complete_node_id_o);
    pass = 0;
  }
  if (dut->complete_consumer_node_id_o != 0x2AB) {
    fprintf(stderr, "\n    FAIL: complete_consumer_node_id=0x%x, expected 0x2AB", dut->complete_consumer_node_id_o);
    pass = 0;
  }
  if (dut->complete_txn_id_o != 0x05) {
    fprintf(stderr, "\n    FAIL: complete_txn_id=0x%x, expected 0x05", dut->complete_txn_id_o);
    pass = 0;
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test Case 4: STAGING write address tracking ──
static int test_staging_addr(Vresponse_collector_top* dut) {
  printf("  Test Case 4: STAGING write address...");
  reset_dut(dut);
  int pass = 1;

  // Reserve space
  dut->staging_reserve_valid_i = 1;
  dut->staging_reserve_words_i = 4;
  tick(dut);
  dut->staging_reserve_valid_i = 0;

  // Metadata for txn 0
  dut->rx_valid_i = 1;
  dut->rx_state_words_i = 4;
  tick(dut);
  dut->rx_valid_i = 1;

  // 4 data words = 2 beats
  dut->rx_data_valid_i = 1;
  dut->rx_data_i = 0x1111;
  dut->rx_last_i = 0;
  tick(dut);
  dut->rx_data_i = 0x2222;
  tick(dut);

  // After 2 words, staging_wr_valid should assert for beat 0 at addr 0
  // Continue with last 2 words
  dut->rx_data_i = 0x3333;
  tick(dut);
  dut->rx_data_i = 0x4444;
  dut->rx_last_i = 1;
  tick(dut);

  // Data is buffered until DONE supplies the consumer node id.  Use consumer 0
  // so the destination base is REMOTE_MSG_WORD_OFFSET=2.
  send_done(dut, 0x44, 0, 0x08);
  uint32_t addr0 = 0, addr1 = 0;
  if (!wait_staging_write(dut, &addr0)) {
    fprintf(stderr, "\n    FAIL: staging_wr_valid=0 after done for beat 0");
    pass = 0;
  }
  tick(dut);
  if (!wait_staging_write(dut, &addr1)) {
    fprintf(stderr, "\n    FAIL: staging_wr_valid=0 after done for beat 1");
    pass = 0;
  }
  if (addr0 != 2) {
    fprintf(stderr, "\n    FAIL: staging_wr_addr0=0x%x, expected 2", addr0);
    pass = 0;
  }
  if (addr1 != 4) {
    fprintf(stderr, "\n    FAIL: staging_wr_addr1=0x%x, expected 4", addr1);
    pass = 0;
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test Case 5: Odd word count (partial beat) ──
static int test_odd_words(Vresponse_collector_top* dut) {
  printf("  Test Case 5: Odd word count (partial beat)...");
  reset_dut(dut);
  int pass = 1;

  dut->staging_reserve_valid_i = 1;
  dut->staging_reserve_words_i = 3;
  tick(dut);
  dut->staging_reserve_valid_i = 0;

  dut->rx_valid_i = 1;
  dut->rx_state_words_i = 3;
  tick(dut);
  dut->rx_valid_i = 1;

  // Word 0
  dut->rx_data_valid_i = 1;
  dut->rx_data_i = 0xA1B2;
  dut->rx_last_i = 0;
  tick(dut);

  // Word 1
  dut->rx_data_i = 0xC3D4;
  tick(dut);

  // Word 2 (last, odd)
  dut->rx_data_i = 0xE5F6;
  dut->rx_last_i = 1;
  tick(dut);

  // Odd word count produces a full beat at base+0 and a partial beat at
  // base+2 after DONE selects the consumer destination.
  send_done(dut, 0x55, 0, 0x09);
  uint32_t odd_addr0 = 0, odd_addr1 = 0;
  if (!wait_staging_write(dut, &odd_addr0)) {
    fprintf(stderr, "\n    FAIL: staging_wr_valid=0 after odd done beat 0");
    pass = 0;
  }
  tick(dut);
  if (!wait_staging_write(dut, &odd_addr1)) {
    fprintf(stderr, "\n    FAIL: staging_wr_valid=0 after odd done partial beat");
    pass = 0;
  }
  if (odd_addr0 != 2 || odd_addr1 != 4) {
    fprintf(stderr, "\n    FAIL: odd addrs=(0x%x,0x%x), expected (2,4)", odd_addr0, odd_addr1);
    pass = 0;
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test Case 6: batch_done resets staging bump ──
static int test_batch_done(Vresponse_collector_top* dut) {
  printf("  Test Case 6: batch_done reset...");
  reset_dut(dut);
  int pass = 1;

  // Reserve and process one transaction
  dut->staging_reserve_valid_i = 1;
  dut->staging_reserve_words_i = 2;
  tick(dut);
  dut->staging_reserve_valid_i = 0;

  dut->rx_valid_i = 1;
  dut->rx_state_words_i = 2;
  tick(dut);
  dut->rx_valid_i = 1;

  dut->rx_data_valid_i = 1;
  dut->rx_data_i = 0x1111;
  dut->rx_last_i = 0;
  tick(dut);
  dut->rx_data_i = 0x2222;
  dut->rx_last_i = 1;
  tick(dut);
  dut->rx_data_valid_i = 0;

  send_done(dut, 0x66, 0, 0x0A);
  wait_complete(dut);

  // Assert batch_done
  dut->staging_batch_done_i = 1;
  tick(dut);
  dut->staging_batch_done_i = 0;

  // Next reservation should start at addr 0 again
  dut->staging_reserve_valid_i = 1;
  dut->staging_reserve_words_i = 2;
  tick(dut);
  dut->staging_reserve_valid_i = 0;

  dut->rx_valid_i = 1;
  dut->rx_state_words_i = 2;
  tick(dut);
  dut->rx_valid_i = 1;

  dut->rx_data_valid_i = 1;
  dut->rx_data_i = 0x3333;
  dut->rx_last_i = 0;
  tick(dut);
  dut->rx_data_i = 0x4444;
  dut->rx_last_i = 1;
  tick(dut);

  send_done(dut, 0x67, 0, 0x0B);
  uint32_t post_addr = 0;
  if (!wait_staging_write(dut, &post_addr)) {
    fprintf(stderr, "\n    FAIL: staging_wr_valid=0 after post-batch data");
    pass = 0;
  }
  if (post_addr != 2) {
    fprintf(stderr, "\n    FAIL: post-batch addr=0x%x, expected 2", post_addr);
    pass = 0;
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test Case 7: Maximum-width node IDs on completion ──
static int test_complete_ids_max(Vresponse_collector_top* dut) {
  printf("  Test Case 7: complete_node_id max values...");
  reset_dut(dut);
  int pass = 1;

  dut->rx_valid_i = 1;
  dut->rx_state_words_i = 1;
  dut->rx_node_id_i = 0x3FF;
  dut->rx_consumer_node_id_i = 0x3FF;
  tick(dut);
  dut->rx_valid_i = 1;

  dut->rx_data_valid_i = 1;
  dut->rx_data_i = 0xDEAD;
  dut->rx_last_i = 1;
  tick(dut);
  dut->rx_data_valid_i = 0;

  send_done(dut, 0x3FF, 0x3FF, 0x3F);
  if (!wait_complete(dut)) {
    fprintf(stderr, "\n    FAIL: complete_valid=0");
    pass = 0;
  }
  eval_fall(dut);

  if (!dut->complete_valid_o) {
    fprintf(stderr, "\n    FAIL: complete_valid=0");
    pass = 0;
  }
  if (dut->complete_node_id_o != 0x3FF) {
    fprintf(stderr, "\n    FAIL: complete_node_id=0x%x, expected 0x3FF", dut->complete_node_id_o);
    pass = 0;
  }
  if (dut->complete_consumer_node_id_o != 0x3FF) {
    fprintf(stderr, "\n    FAIL: complete_consumer_node_id=0x%x, expected 0x3FF", dut->complete_consumer_node_id_o);
    pass = 0;
  }
  if (dut->complete_txn_id_o != 0x3F) {
    fprintf(stderr, "\n    FAIL: complete_txn_id=0x%x, expected 0x3F", dut->complete_txn_id_o);
    pass = 0;
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test Case 8: complete_node_id/consumer_node_id across consecutive responses ──
static int test_complete_ids_consecutive(Vresponse_collector_top* dut) {
  printf("  Test Case 8: complete_node_id across consecutive responses...");
  reset_dut(dut);
  int pass = 1;

  // Transaction A
  dut->staging_reserve_valid_i = 1;
  dut->staging_reserve_words_i = 2;
  tick(dut);
  dut->staging_reserve_valid_i = 0;

  dut->rx_valid_i = 1;
  dut->rx_state_words_i = 2;
  dut->rx_node_id_i = 0x111;
  dut->rx_consumer_node_id_i = 0x222;
  tick(dut);
  dut->rx_valid_i = 1;

  dut->rx_data_valid_i = 1;
  dut->rx_data_i = 0xAAAA;
  dut->rx_last_i = 0;
  tick(dut);
  dut->rx_data_i = 0xBBBB;
  dut->rx_last_i = 1;
  tick(dut);
  dut->rx_data_valid_i = 0;

  send_done(dut, 0x111, 0x222, 0x01);
  if (!wait_complete(dut)) {
    fprintf(stderr, "\n    FAIL: txn A complete_valid=0");
    pass = 0;
  }
  eval_fall(dut);
  if (!dut->complete_valid_o) {
    fprintf(stderr, "\n    FAIL: txn A complete_valid=0");
    pass = 0;
  }
  if (dut->complete_node_id_o != 0x111) {
    fprintf(stderr, "\n    FAIL: txn A complete_node_id=0x%x, expected 0x111", dut->complete_node_id_o);
    pass = 0;
  }
  if (dut->complete_consumer_node_id_o != 0x222) {
    fprintf(stderr, "\n    FAIL: txn A complete_consumer_node_id=0x%x, expected 0x222", dut->complete_consumer_node_id_o);
    pass = 0;
  }
  tick(dut);

  // Transaction B
  dut->staging_reserve_valid_i = 1;
  dut->staging_reserve_words_i = 2;
  tick(dut);
  dut->staging_reserve_valid_i = 0;

  dut->rx_valid_i = 1;
  dut->rx_state_words_i = 2;
  dut->rx_node_id_i = 0x333;
  dut->rx_consumer_node_id_i = 0x3AA;
  tick(dut);
  dut->rx_valid_i = 1;

  dut->rx_data_valid_i = 1;
  dut->rx_data_i = 0xCCCC;
  dut->rx_last_i = 0;
  tick(dut);
  dut->rx_data_i = 0xDDDD;
  dut->rx_last_i = 1;
  tick(dut);
  dut->rx_data_valid_i = 0;

  send_done(dut, 0x333, 0x3AA, 0x02);
  if (!wait_complete(dut)) {
    fprintf(stderr, "\n    FAIL: txn B complete_valid=0");
    pass = 0;
  }
  eval_fall(dut);
  if (!dut->complete_valid_o) {
    fprintf(stderr, "\n    FAIL: txn B complete_valid=0");
    pass = 0;
  }
  if (dut->complete_node_id_o != 0x333) {
    fprintf(stderr, "\n    FAIL: txn B complete_node_id=0x%x, expected 0x333", dut->complete_node_id_o);
    pass = 0;
  }
  if (dut->complete_consumer_node_id_o != 0x3AA) {
    fprintf(stderr, "\n    FAIL: txn B complete_consumer_node_id=0x%x, expected 0x3AA", dut->complete_consumer_node_id_o);
    pass = 0;
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

int run_test(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* dut = new Vresponse_collector_top;

  int failures = 0;

  printf("response_collector unit tests (from 07_response_collector.md):\n");
  failures += test_normal(dut);
  failures += test_backpressure(dut);
  failures += test_complete_ids(dut);
  failures += test_staging_addr(dut);
  failures += test_odd_words(dut);
  failures += test_batch_done(dut);
  failures += test_complete_ids_max(dut);
  failures += test_complete_ids_consecutive(dut);

  if (failures == 0) {
    printf("\nAll 8 tests PASSED\n");
  } else {
    printf("\n%d of 8 tests FAILED\n", failures);
  }

  delete dut;
  return failures ? 1 : 0;
}
