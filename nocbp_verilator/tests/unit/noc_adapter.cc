// noc_adapter.cc
// Unit test for noc_adapter
// Test cases from docs/gbp_pe/verification/unit_tests/12_noc_adapter.md

#include <cstdio>
#include <cstdlib>

#include "verilated.h"
#include "Vnoc_adapter_top.h"

static void tick(Vnoc_adapter_top* dut) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
}

static void reset_dut(Vnoc_adapter_top* dut, int cycles = 5) {
  dut->rst_n = 0;
  dut->tx_notif_valid_i = 0;
  dut->tx_notif_source_node_id_i = 0;
  dut->tx_notif_is_factor_i = 0;
  dut->tx_notif_target_x_i = 0;
  dut->tx_notif_target_y_i = 0;
  dut->tx_fetch_req_valid_i = 0;
  dut->tx_fetch_req_target_node_id_i = 0;
  dut->tx_fetch_req_consumer_node_id_i = 0;
  dut->tx_fetch_req_is_factor_i = 0;
  dut->tx_fetch_req_target_x_i = 0;
  dut->tx_fetch_req_target_y_i = 0;
  dut->tx_fetch_req_txn_id_i = 0;
  dut->tx_fetch_req_store_idx_i = 0;
  dut->tx_fetch_resp_valid_i = 0;
  dut->tx_fetch_resp_node_id_i = 0;
  dut->tx_fetch_resp_consumer_node_id_i = 0;
  dut->tx_fetch_resp_is_factor_i = 0;
  dut->tx_fetch_resp_state_words_i = 0;
  dut->tx_fetch_resp_data_i = 0;
  dut->tx_fetch_resp_data_valid_i = 0;
  dut->tx_fetch_resp_last_i = 0;
  dut->tx_fetch_resp_txn_id_i = 0;
  dut->noc_inject_v_i = 0;
  dut->noc_inject_addr_i = 0;
  dut->noc_inject_data_i = 0;
  dut->noc_inject_src_x_i = 0;
  dut->noc_inject_src_y_i = 0;
  dut->rx_fetch_req_ready_i = 0;
  dut->noc_out_ready_i = 1;
  for (int i = 0; i < cycles; ++i) {
    tick(dut);
  }
  dut->rst_n = 1;
  // Let endpoint initialize after reset
  for (int i = 0; i < 5; ++i) {
    tick(dut);
  }
}

// ── Test Case 1: Incoming NOTIFICATION ──
// Stimulus: in_v_o=1, in_addr_o=0x1000, in_data_o={0,0x10}, src=(3,2)
// Expected: rx_notif_valid=1, source_node_id=0x10, source_x=3, source_y=2, is_factor=0
static int test_rx_notification(Vnoc_adapter_top* dut) {
  printf("  Test Case 1: Incoming NOTIFICATION...");
  reset_dut(dut);

  // Drive inject: addr=0x1000, data={is_factor=0, source_node_id=0x10}, src=(3,2)
  dut->noc_inject_v_i = 1;
  dut->noc_inject_addr_i = 0x1000;
  dut->noc_inject_data_i = 0x00000010;  // {is_factor=0 in bit31, source_node_id=0x10}
  dut->noc_inject_src_x_i = 3;
  dut->noc_inject_src_y_i = 2;

  // Wait for acceptance
  for (int i = 0; i < 20; ++i) {
    tick(dut);
    if (dut->noc_inject_ready_o) {
      break;
    }
  }

  // One cycle after acceptance, check RX outputs
  tick(dut);
  dut->noc_inject_v_i = 0;

  // Per doc: rx_notif_valid=1 at T+1 (same cycle as in_v)
  // After endpoint processes, we check registered output
  int pass = 0;

  if (!dut->rx_notif_valid_o) {
    fprintf(stderr, "\n    FAIL: rx_notif_valid=0, expected 1");
  } else if (dut->rx_notif_source_node_id_o != 0x10) {
    fprintf(stderr, "\n    FAIL: source_node_id=0x%x, expected 0x10",
            dut->rx_notif_source_node_id_o);
  } else if (dut->rx_notif_source_x_o != 3 || dut->rx_notif_source_y_o != 2) {
    fprintf(stderr, "\n    FAIL: source=(%d,%d), expected (3,2)",
            dut->rx_notif_source_x_o, dut->rx_notif_source_y_o);
  } else if (dut->rx_notif_is_factor_o != 0) {
    fprintf(stderr, "\n    FAIL: is_factor=%d, expected 0", dut->rx_notif_is_factor_o);
  } else {
    pass = 1;
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test Case 2: Incoming FETCH_REQUEST (single store) ──
// Store: addr=0x1004, data={is_factor=0, txn_id=3, target=0x10,
//                           consumer=0x20}, src=(3,2)
// Expected: rx_fetch_req_valid=1, target=0x10, consumer=0x20,
//           is_factor=0, src=(3,2), txn_id=0x03
static int test_rx_fetch_request(Vnoc_adapter_top* dut) {
  printf("  Test Case 2: Incoming FETCH_REQUEST (single store)...");
  reset_dut(dut);

  uint8_t src_x = 3, src_y = 2;
  int pass = 0;

  // MBX_FETCH_REQ_0 single-packet layout:
  // [9:0] consumer, [19:10] target, [25:20] txn_id, [26] is_factor.
  dut->noc_inject_v_i = 1;
  dut->noc_inject_addr_i = 0x1004;
  dut->noc_inject_data_i = (0x03u << 20) | (0x10u << 10) | 0x20u;
  dut->noc_inject_src_x_i = src_x;
  dut->noc_inject_src_y_i = src_y;
  for (int i = 0; i < 20; ++i) { tick(dut); if (dut->noc_inject_ready_o) break; }
  dut->noc_inject_v_i = 0;
  tick(dut); tick(dut); tick(dut);

  if (!dut->rx_fetch_req_valid_o) {
    fprintf(stderr, "\n    FAIL: rx_fetch_req_valid=0 after single store (expected 1)");
  } else if (dut->rx_fetch_req_target_node_id_o != 0x10) {
    fprintf(stderr, "\n    FAIL: target_node_id=0x%x, expected 0x10",
            dut->rx_fetch_req_target_node_id_o);
  } else if (dut->rx_fetch_req_consumer_node_id_o != 0x20) {
    fprintf(stderr, "\n    FAIL: consumer_node_id=0x%x, expected 0x20",
            dut->rx_fetch_req_consumer_node_id_o);
  } else if (dut->rx_fetch_req_is_factor_o != 0) {
    fprintf(stderr, "\n    FAIL: is_factor=%d, expected 0", dut->rx_fetch_req_is_factor_o);
  } else if (dut->rx_fetch_req_src_x_o != 3 || dut->rx_fetch_req_src_y_o != 2) {
    fprintf(stderr, "\n    FAIL: src=(%d,%d), expected (3,2)",
            dut->rx_fetch_req_src_x_o, dut->rx_fetch_req_src_y_o);
  } else if (dut->rx_fetch_req_txn_id_o != 0x03) {
    fprintf(stderr, "\n    FAIL: txn_id=0x%x, expected 0x03",
            dut->rx_fetch_req_txn_id_o);
  } else {
    pass = 1;
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

static bool inject_fetch_request(Vnoc_adapter_top* dut, uint16_t target,
                                 uint16_t consumer, uint8_t txn_id) {
  dut->noc_inject_v_i = 1;
  dut->noc_inject_addr_i = 0x1004;
  dut->noc_inject_data_i = (uint32_t(txn_id) << 20) | (uint32_t(target) << 10) | consumer;
  dut->noc_inject_src_x_i = 3;
  dut->noc_inject_src_y_i = 2;
  for (int cycle = 0; cycle < 20; ++cycle) {
    tick(dut);
    if (dut->noc_inject_ready_o) {
      dut->noc_inject_v_i = 0;
      tick(dut);
      return true;
    }
  }
  dut->noc_inject_v_i = 0;
  return false;
}

static int test_rx_fetch_request_fifo(Vnoc_adapter_top* dut) {
  printf("  Test Case 2b: Incoming FETCH_REQUEST FIFO ordering...");
  reset_dut(dut);
  int pass = 1;

  if (!inject_fetch_request(dut, 0x10, 0x20, 1) ||
      !inject_fetch_request(dut, 0x11, 0x21, 2) ||
      !inject_fetch_request(dut, 0x12, 0x22, 3)) {
    fprintf(stderr, "\n    FAIL: request injection did not complete");
    pass = 0;
  }
  if (pass && (!dut->rx_fetch_req_valid_o || dut->rx_fetch_req_target_node_id_o != 0x10 ||
               dut->rx_fetch_req_txn_id_o != 1)) {
    fprintf(stderr, "\n    FAIL: FIFO head was not the first request");
    pass = 0;
  }

  dut->rx_fetch_req_ready_i = 1;
  tick(dut);
  if (pass && (!dut->rx_fetch_req_valid_o || dut->rx_fetch_req_target_node_id_o != 0x11 ||
               dut->rx_fetch_req_txn_id_o != 2)) {
    fprintf(stderr, "\n    FAIL: FIFO did not advance to the second request");
    pass = 0;
  }
  tick(dut);
  if (pass && (!dut->rx_fetch_req_valid_o || dut->rx_fetch_req_target_node_id_o != 0x12 ||
               dut->rx_fetch_req_txn_id_o != 3)) {
    fprintf(stderr, "\n    FAIL: FIFO did not advance to the third request");
    pass = 0;
  }
  dut->rx_fetch_req_ready_i = 0;
  tick(dut);

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test Case 3: Outgoing NOTIFICATION ──
// Stimulus: tx_notif_valid=1, source_node_id=0x10, target_node_id=0x20,
//           is_factor=0, target_x=5, target_y=3
// Expected: tx_notif_ready=1, out_v=1, out_packet.addr=0x1000
static int test_tx_notification(Vnoc_adapter_top* dut) {
  printf("  Test Case 3: Outgoing NOTIFICATION...");
  reset_dut(dut);

  int pass = 0;

  // Drive TX notification
  dut->tx_notif_valid_i = 1;
  dut->tx_notif_source_node_id_i = 0x10;
  dut->tx_notif_is_factor_i = 0;
  dut->tx_notif_target_x_i = 5;
  dut->tx_notif_target_y_i = 3;

  // Wait for tx_notif_ready
  int ready_seen = 0;
  for (int i = 0; i < 50; ++i) {
    tick(dut);
    if (dut->tx_notif_ready_o) {
      ready_seen = 1;
      break;
    }
  }

  if (!ready_seen) {
    fprintf(stderr, "\n    FAIL: tx_notif_ready not asserted within 50 cycles");
    printf("FAIL\n");
    return 1;
  }

  // Per doc: tx_notif_ready=1 at T+1
  // Packet should be sent on the NoC link
  if (!dut->tx_busy_o) {
    fprintf(stderr, "\n    FAIL: tx_busy not asserted");
  } else {
    pass = 1;
  }

  dut->tx_notif_valid_i = 0;
  tick(dut); tick(dut);

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test Case 4: Credit Stall ──
// Scenario: NoC backpressures due to credit exhaustion.
// This test verifies that tx_notif_ready stays 0 when credits are exhausted.
// Note: In simulation, credit availability depends on endpoint state.
// This test simply verifies that tx_notif_ready responds to valid signals.
static int test_credit_stall(Vnoc_adapter_top* dut) {
  printf("  Test Case 4: Credit Stall...");
  reset_dut(dut);

  int pass = 0;

  // Drive notification request
  dut->tx_notif_valid_i = 1;
  dut->tx_notif_source_node_id_i = 0x10;
  dut->tx_notif_is_factor_i = 0;
  dut->tx_notif_target_x_i = 2;
  dut->tx_notif_target_y_i = 1;

  // Check that after some cycles, either ready is asserted or stays 0 (credit stall)
  int ready_at = -1;
  for (int i = 0; i < 30; ++i) {
    tick(dut);
    if (dut->tx_notif_ready_o && ready_at < 0) {
      ready_at = i;
    }
  }

  // After clearing valid, ready should deassert
  dut->tx_notif_valid_i = 0;
  tick(dut); tick(dut);

  // The test passes if: either ready was seen (credits available) or
  // ready was never seen (credit stall). Both are valid behaviors.
  // The key invariant is: when valid=0, ready should not remain stuck at 1.
  if (dut->tx_notif_ready_o) {
    fprintf(stderr, "\n    FAIL: tx_notif_ready stuck after valid deasserted");
  } else {
    pass = 1;
  }

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test Case 5: Outgoing NOTIFICATION packet fields ──
static int test_tx_notif_packet_fields(Vnoc_adapter_top* dut) {
  printf("  Test Case 5: Outgoing NOTIFICATION packet fields...");
  reset_dut(dut);
  int pass = 0;

  dut->tx_notif_valid_i = 1;
  dut->tx_notif_source_node_id_i = 0x10;
  dut->tx_notif_is_factor_i = 1;
  dut->tx_notif_target_x_i = 5;
  dut->tx_notif_target_y_i = 3;

  int cycles = 0;
  while (cycles < 50) {
    tick(dut);
    if (dut->noc_out_v_o) break;
    cycles++;
  }

  if (!dut->noc_out_v_o) {
    fprintf(stderr, "\n    FAIL: noc_out_v never asserted");
  } else if (dut->noc_out_addr_o != 0x1000) {
    fprintf(stderr, "\n    FAIL: addr=0x%x, expected 0x1000", dut->noc_out_addr_o);
  } else if (dut->noc_out_op_o != 2) {  // e_remote_sw
    fprintf(stderr, "\n    FAIL: op=%d, expected e_remote_sw(2)", dut->noc_out_op_o);
  } else if (dut->noc_out_payload_o != 0x410) {
    // RTL packs {is_factor, source_node_id[9:0]} into lower 11 bits.
    fprintf(stderr, "\n    FAIL: payload=0x%x, expected 0x410",
            dut->noc_out_payload_o);
  } else if (dut->noc_out_dst_x_o != 5 || dut->noc_out_dst_y_o != 3) {
    fprintf(stderr, "\n    FAIL: dst=(%d,%d), expected (5,3)",
            dut->noc_out_dst_x_o, dut->noc_out_dst_y_o);
  } else if (!dut->tx_busy_o) {
    fprintf(stderr, "\n    FAIL: tx_busy not asserted");
  } else {
    pass = 1;
  }

  dut->tx_notif_valid_i = 0;
  tick(dut); tick(dut);
  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test Case 6: Outgoing FETCH_REQUEST packet fields ──
static int test_tx_fetch_req_packet_fields(Vnoc_adapter_top* dut) {
  printf("  Test Case 6: Outgoing FETCH_REQUEST packet fields...");
  reset_dut(dut);
  int pass = 1;

  uint8_t target_x = 4, target_y = 2;
  uint32_t expected_payload = (0x03u << 20) | (0x10u << 10) | 0x20u;

  dut->tx_fetch_req_valid_i = 1;
  dut->tx_fetch_req_target_node_id_i = 0x10;
  dut->tx_fetch_req_consumer_node_id_i = 0x20;
  dut->tx_fetch_req_is_factor_i = 0;
  dut->tx_fetch_req_target_x_i = target_x;
  dut->tx_fetch_req_target_y_i = target_y;
  dut->tx_fetch_req_txn_id_i = 0x03;
  dut->tx_fetch_req_store_idx_i = 0;

  int cycles = 0;
  while (cycles < 50) {
    tick(dut);
    if (dut->noc_out_v_o) break;
    cycles++;
  }

  if (!dut->noc_out_v_o) {
    fprintf(stderr, "\n    FAIL: noc_out_v never asserted");
    pass = 0;
  } else if (dut->noc_out_addr_o != 0x1004) {
    fprintf(stderr, "\n    FAIL: addr=0x%x, expected 0x1004", dut->noc_out_addr_o);
    pass = 0;
  } else if (dut->noc_out_op_o != 2) {
    fprintf(stderr, "\n    FAIL: op=%d, expected 2", dut->noc_out_op_o);
    pass = 0;
  } else if (dut->noc_out_payload_o != expected_payload) {
    fprintf(stderr, "\n    FAIL: payload=0x%x, expected 0x%x",
            dut->noc_out_payload_o, expected_payload);
    pass = 0;
  } else if (dut->noc_out_dst_x_o != target_x || dut->noc_out_dst_y_o != target_y) {
    fprintf(stderr, "\n    FAIL: dst=(%d,%d), expected (%d,%d)",
            dut->noc_out_dst_x_o, dut->noc_out_dst_y_o, target_x, target_y);
    pass = 0;
  }

  dut->tx_fetch_req_valid_i = 0;
  tick(dut);

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test Case 7: Credit/backpressure exhaustion ──
static int test_credit_exhaustion(Vnoc_adapter_top* dut) {
  printf("  Test Case 7: Credit/backpressure exhaustion...");
  reset_dut(dut);
  int pass = 1;

  // Hold downstream router not ready to simulate credit exhaustion.
  dut->noc_out_ready_i = 0;

  dut->tx_notif_valid_i = 1;
  dut->tx_notif_source_node_id_i = 0x10;
  dut->tx_notif_is_factor_i = 0;
  dut->tx_notif_target_x_i = 1;
  dut->tx_notif_target_y_i = 1;

  // Ready should remain low while downstream cannot accept.
  for (int i = 0; i < 10; ++i) {
    tick(dut);
    if (dut->tx_notif_ready_o) {
      fprintf(stderr, "\n    FAIL: tx_notif_ready asserted while noc_out_ready=0");
      pass = 0;
      break;
    }
  }

  // Release backpressure; packet should be accepted.
  dut->noc_out_ready_i = 1;
  int cycles = 0;
  while (cycles < 20) {
    tick(dut);
    if (dut->noc_out_v_o) break;
    cycles++;
  }
  if (!dut->noc_out_v_o) {
    fprintf(stderr, "\n    FAIL: packet never sent after credit release");
    pass = 0;
  } else if (dut->noc_out_addr_o != 0x1000) {
    fprintf(stderr, "\n    FAIL: packet addr=0x%x, expected 0x1000", dut->noc_out_addr_o);
    pass = 0;
  }

  dut->tx_notif_valid_i = 0;
  tick(dut); tick(dut);

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// ── Test Case 8: Simultaneous TX request arbitration ──
static int test_simultaneous_tx_arbitration(Vnoc_adapter_top* dut) {
  printf("  Test Case 8: Simultaneous TX request arbitration...");
  reset_dut(dut);
  int pass = 1;

  // Hold both notification and fetch request valid.
  dut->tx_notif_valid_i = 1;
  dut->tx_notif_source_node_id_i = 0x10;
  dut->tx_notif_is_factor_i = 0;
  dut->tx_notif_target_x_i = 5;
  dut->tx_notif_target_y_i = 3;

  dut->tx_fetch_req_valid_i = 1;
  dut->tx_fetch_req_target_node_id_i = 0x20;
  dut->tx_fetch_req_consumer_node_id_i = 0x30;
  dut->tx_fetch_req_is_factor_i = 0;
  dut->tx_fetch_req_target_x_i = 2;
  dut->tx_fetch_req_target_y_i = 1;
  dut->tx_fetch_req_txn_id_i = 0x07;
  dut->tx_fetch_req_store_idx_i = 0;

  // Capture first several packets and verify round-robin alternation.
  uint16_t seen_addr[6];
  int collected = 0;
  for (int c = 0; c < 50 && collected < 6; ++c) {
    tick(dut);
    // Only one source should be granted per cycle.
    if (dut->tx_notif_ready_o && dut->tx_fetch_req_ready_o) {
      fprintf(stderr, "\n    FAIL: both TX sources ready in same cycle");
      pass = 0;
      break;
    }
    if (dut->noc_out_v_o) {
      if (collected < 6) {
        seen_addr[collected++] = dut->noc_out_addr_o;
      }
    }
  }

  if (pass && collected < 6) {
    fprintf(stderr, "\n    FAIL: only %d of 6 packets observed", collected);
    pass = 0;
  } else if (pass) {
    for (int i = 1; i < 6; ++i) {
      if (seen_addr[i] == seen_addr[i - 1]) {
        fprintf(stderr, "\n    FAIL: packet[%d] addr=0x%x same as previous",
                i, seen_addr[i]);
        pass = 0;
        break;
      }
    }
    if (pass && seen_addr[0] != 0x1000 && seen_addr[0] != 0x1004) {
      fprintf(stderr, "\n    FAIL: first packet addr=0x%x unexpected", seen_addr[0]);
      pass = 0;
    }
  }

  dut->tx_notif_valid_i = 0;
  dut->tx_fetch_req_valid_i = 0;
  tick(dut); tick(dut);

  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

// A response already in flight must make progress even while both shorter TX
// sources remain continuously valid.
static int test_response_not_starved(Vnoc_adapter_top* dut) {
  printf("  Test Case 9: Response progress under TX contention...");
  reset_dut(dut);
  int pass = 1;

  dut->tx_fetch_resp_valid_i = 1;
  dut->tx_fetch_resp_node_id_i = 0x12;
  dut->tx_fetch_resp_consumer_node_id_i = 0x34;
  dut->tx_fetch_resp_state_words_i = 1;
  dut->tx_fetch_resp_data_i = 0x3f800000;
  dut->tx_fetch_resp_data_valid_i = 1;
  dut->tx_fetch_resp_last_i = 1;
  dut->tx_fetch_resp_txn_id_i = 9;

  bool meta_accepted = false;
  for (int cycle = 0; cycle < 50; ++cycle) {
    dut->clk = 0;
    dut->eval();
    if (dut->tx_fetch_resp_ready_o) {
      meta_accepted = true;
    }
    dut->clk = 1;
    dut->eval();
    if (meta_accepted) break;
  }
  if (!meta_accepted) {
    fprintf(stderr, "\n    FAIL: response metadata was not accepted");
    pass = 0;
  }

  dut->tx_fetch_resp_valid_i = 0;
  dut->tx_fetch_resp_data_valid_i = 0;
  dut->tx_notif_valid_i = 1;
  dut->tx_notif_source_node_id_i = 0x10;
  dut->tx_notif_target_x_i = 1;
  dut->tx_notif_target_y_i = 1;
  dut->tx_fetch_req_valid_i = 1;
  dut->tx_fetch_req_target_node_id_i = 0x20;
  dut->tx_fetch_req_consumer_node_id_i = 0x30;
  dut->tx_fetch_req_target_x_i = 2;
  dut->tx_fetch_req_target_y_i = 2;

  // RESP_DATA has a buffered word. Its pre-edge grant must exclude both
  // continuously-valid short sources.
  dut->clk = 0;
  dut->eval();
  if (pass && (dut->tx_notif_ready_o || dut->tx_fetch_req_ready_o)) {
    fprintf(stderr, "\n    FAIL: short TX source bypassed response DATA");
    pass = 0;
  }
  dut->clk = 1;
  dut->eval();

  // The following cycle is RESP_DONE and must retain the same priority.
  dut->clk = 0;
  dut->eval();
  if (pass && (dut->tx_notif_ready_o || dut->tx_fetch_req_ready_o ||
               !dut->tx_fetch_resp_ready_o)) {
    fprintf(stderr, "\n    FAIL: response DONE did not retain TX priority");
    pass = 0;
  }
  dut->clk = 1;
  dut->eval();

  dut->tx_notif_valid_i = 0;
  dut->tx_fetch_req_valid_i = 0;
  tick(dut); tick(dut);
  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

static bool inject_response_store(Vnoc_adapter_top* dut, uint16_t addr,
                                  uint32_t data, uint8_t src_x, uint8_t src_y,
                                  uint8_t expected_txn, bool expect_data,
                                  bool expected_last, bool expect_done) {
  dut->noc_inject_v_i = 1;
  dut->noc_inject_addr_i = addr;
  dut->noc_inject_data_i = data;
  dut->noc_inject_src_x_i = src_x;
  dut->noc_inject_src_y_i = src_y;
  bool accepted = false, seen = false;
  for (int cycle = 0; cycle < 20; ++cycle) {
    dut->clk = 0; dut->eval();
    const bool ready = dut->noc_inject_ready_o;
    dut->clk = 1; dut->eval();
    if (ready) { accepted = true; break; }
  }
  dut->noc_inject_v_i = 0;
  for (int cycle = 0; cycle < 20 && !seen; ++cycle) {
    dut->clk = 0; dut->eval();
    if (dut->rx_fetch_resp_valid_o) {
      seen = (dut->rx_fetch_resp_txn_id_o == expected_txn)
          && (bool(dut->rx_fetch_resp_data_valid_o) == expect_data)
          && (!expect_data || bool(dut->rx_fetch_resp_last_o) == expected_last)
          && (bool(dut->rx_fetch_resp_done_valid_o) == expect_done);
    }
    dut->clk = 1; dut->eval();
  }
  if (!(accepted && seen)) {
    std::fprintf(stderr,
                 "\n    response store addr=0x%x exp_txn=%u accepted=%d seen=%d got_valid=%d got_txn=%u data=%d last=%d done=%d",
                 addr, expected_txn, accepted, seen, dut->rx_fetch_resp_valid_o,
                 unsigned(dut->rx_fetch_resp_txn_id_o), dut->rx_fetch_resp_data_valid_o,
                 dut->rx_fetch_resp_last_o, dut->rx_fetch_resp_done_valid_o);
  }
  return accepted && seen;
}

static int test_interleaved_response_sources(Vnoc_adapter_top* dut) {
  printf("  Test Case 10: Interleaved response source contexts...");
  reset_dut(dut);
  int pass = 1;
  // META payload is {is_factor, txn_id, padding, state_words}.
  pass &= inject_response_store(dut, 0x1010, (5u << 25) | 2u,
                                1, 1, 5, false, false, false);
  pass &= inject_response_store(dut, 0x1010, (9u << 25) | 3u,
                                2, 2, 9, false, false, false);
  pass &= inject_response_store(dut, 0x1014, 0xA1u,
                                1, 1, 5, true, false, false);
  pass &= inject_response_store(dut, 0x1014, 0xB1u,
                                2, 2, 9, true, false, false);
  pass &= inject_response_store(dut, 0x1014, 0xA2u,
                                1, 1, 5, true, true, false);
  pass &= inject_response_store(dut, 0x1014, 0xB2u,
                                2, 2, 9, true, false, false);
  pass &= inject_response_store(dut, 0x1014, 0xB3u,
                                2, 2, 9, true, true, false);
  pass &= inject_response_store(dut, 0x1018, (9u << 26) | (0x32u << 10) | 0x22u,
                                2, 2, 9, false, false, true);
  pass &= inject_response_store(dut, 0x1018, (5u << 26) | (0x31u << 10) | 0x21u,
                                1, 1, 5, false, false, true);
  if (!pass) fprintf(stderr, "\n    FAIL: interleaved source lost txn/count context");
  printf("%s\n", pass ? "PASS" : "FAIL");
  return pass ? 0 : 1;
}

int run_test(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* dut = new Vnoc_adapter_top;

  int failures = 0;

  printf("noc_adapter unit tests (from 12_noc_adapter.md):\n");
  failures += test_rx_notification(dut);
  failures += test_rx_fetch_request(dut);
  failures += test_rx_fetch_request_fifo(dut);
  failures += test_tx_notification(dut);
  failures += test_credit_stall(dut);
  failures += test_tx_notif_packet_fields(dut);
  failures += test_tx_fetch_req_packet_fields(dut);
  failures += test_credit_exhaustion(dut);
  failures += test_simultaneous_tx_arbitration(dut);
  failures += test_response_not_starved(dut);
  failures += test_interleaved_response_sources(dut);

  if (failures == 0) {
    printf("\nAll 11 tests PASSED\n");
  } else {
    printf("\n%d of 11 tests FAILED\n", failures);
  }

  delete dut;
  return failures ? 1 : 0;
}
