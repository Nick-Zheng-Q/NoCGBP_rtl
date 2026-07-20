// noc_adapter_rx.sv
// GBP PE NoC Adapter - RX Path
// Decodes incoming e_remote_store to GBP mailboxes:
//   MBX_NOTIFICATION  (0x00) → rx_notif_*
//   MBX_FETCH_REQ_0   (0x04) → one-packet fetch request
//   MBX_RESP_META     (0x10) → rx_fetch_resp_*
//   MBX_RESP_DATA     (0x14) → rx_fetch_resp_data_*
//   MBX_RESP_DONE     (0x18) → rx_fetch_resp_done_valid, rx_fetch_resp_txn_id

module noc_adapter_rx
  import bsg_manycore_pkg::*;
  import gbp_pkg::*;
#(
    parameter int data_width_p     = 32
    , parameter int addr_width_p   = 16
    , parameter int x_cord_width_p = 6
    , parameter int y_cord_width_p = 5
    , parameter int NODE_ID_W      = gbp_pkg::NODE_ID_W
    , parameter int STATE_WORDS_W  = gbp_pkg::STATE_WORDS_W
    , parameter int TXN_ID_W       = 8
    , parameter int FETCH_REQ_FIFO_DEPTH = 16
    , parameter int RESP_CONTEXTS = 8
    , parameter int unsigned GBP_BASE_ADDR = 32'h0000_1000
) (
    input  logic clk_i
    , input  logic rst_n_i

    // ── From endpoint ──
    , input  logic                 in_v_i
    , input  logic [data_width_p-1:0] in_data_i
    , input  logic [addr_width_p-1:0] in_addr_i
    , input  logic                 in_we_i
    , input  logic [x_cord_width_p-1:0] in_src_x_i
    , input  logic [y_cord_width_p-1:0] in_src_y_i
    , output logic                 in_yumi_o

    // ── Notification RX ──
    , output logic                 rx_notif_valid_o
    , input  logic                 rx_notif_ready_i
    , output logic [NODE_ID_W-1:0] rx_notif_source_node_id_o
    , output logic                 rx_notif_is_factor_o
    , output logic [x_cord_width_p-1:0] rx_notif_source_x_o
    , output logic [y_cord_width_p-1:0] rx_notif_source_y_o

    // ── Fetch request RX (single-store skid) ──
    , output logic                 rx_fetch_req_valid_o
    , input  logic                 rx_fetch_req_ready_i
    , output logic [NODE_ID_W-1:0] rx_fetch_req_target_node_id_o
    , output logic [NODE_ID_W-1:0] rx_fetch_req_consumer_node_id_o
    , output logic                 rx_fetch_req_is_factor_o
    , output logic                 rx_fetch_req_ba_snapshot_o
    , output logic [x_cord_width_p-1:0] rx_fetch_req_src_x_o
    , output logic [y_cord_width_p-1:0] rx_fetch_req_src_y_o
    , output logic [TXN_ID_W-1:0]  rx_fetch_req_txn_id_o

    // ── Fetch response RX ──
    , output logic                     rx_fetch_resp_valid_o
    , output logic                     rx_fetch_resp_is_factor_o
    , output logic [STATE_WORDS_W-1:0] rx_fetch_resp_state_words_o
    , output logic [data_width_p-1:0]  rx_fetch_resp_data_o
    , output logic                     rx_fetch_resp_data_valid_o
    , output logic                     rx_fetch_resp_last_o
    , output logic                     rx_fetch_resp_done_valid_o
    , output logic [TXN_ID_W-1:0]      rx_fetch_resp_txn_id_o
    , output logic [NODE_ID_W-1:0]     rx_fetch_resp_node_id_o       // from DONE store
    , output logic [NODE_ID_W-1:0]     rx_fetch_resp_consumer_node_id_o  // from DONE store
);

  logic reset_i;
  assign reset_i = ~rst_n_i;

  // ── Mailbox offsets ──
  localparam int unsigned MBX_NOTIFICATION  = 'h00;
  localparam int unsigned MBX_FETCH_REQ_0   = 'h04;
  localparam int unsigned MBX_FETCH_REQ_1   = 'h08;
  localparam int unsigned MBX_FETCH_REQ_2   = 'h0C;
  localparam int unsigned MBX_RESP_META     = 'h10;
  localparam int unsigned MBX_RESP_DATA     = 'h14;
  localparam int unsigned MBX_RESP_DONE     = 'h18;

  // ── Address decode ──
  logic is_gbp_w;
  logic [15:0] offset_w;

  assign is_gbp_w = in_v_i && in_we_i && (in_addr_i >= 16'(GBP_BASE_ADDR))
                     && (in_addr_i < 16'(GBP_BASE_ADDR + 'h20));
  assign offset_w = in_addr_i - 16'(GBP_BASE_ADDR);

  // ── Fetch request FIFO ──
  // A one-entry skid lets a busy pull server stop the endpoint from consuming
  // all forward traffic.  In a mesh, that can block response stores behind a
  // request and form a request/response backpressure cycle.  This queue
  // decouples the generic NoC ingress from the serial pull server.
  localparam int FETCH_REQ_FIFO_PTR_W = $clog2(FETCH_REQ_FIFO_DEPTH);
  localparam int FETCH_REQ_FIFO_CNT_W = $clog2(FETCH_REQ_FIFO_DEPTH + 1);
  typedef struct packed {
    logic                 is_factor;
    logic                 ba_snapshot;
    logic [NODE_ID_W-1:0] consumer_id;
    logic [NODE_ID_W-1:0] target_id;
    logic [TXN_ID_W-1:0]  txn_id;
    logic [x_cord_width_p-1:0] src_x;
    logic [y_cord_width_p-1:0] src_y;
  } fetch_req_s;
  fetch_req_s req_fifo [0:FETCH_REQ_FIFO_DEPTH-1];
  logic [FETCH_REQ_FIFO_PTR_W-1:0] req_wr_ptr_r;
  logic [FETCH_REQ_FIFO_PTR_W-1:0] req_rd_ptr_r;
  logic [FETCH_REQ_FIFO_CNT_W-1:0] req_count_r;
  logic req_enqueue_w;
  logic req_dequeue_w;
  logic req_full_w;
  logic fetch_req_store_w;
  logic req_cur_is_factor_w;
  logic req_cur_ba_snapshot_w;
  logic [NODE_ID_W-1:0] req_cur_consumer_id_w;
  logic [NODE_ID_W-1:0] req_cur_target_id_w;
  logic [TXN_ID_W-1:0] req_cur_txn_id_w;

  // Response packets from one source are ordered META, DATA*, DONE, but
  // packets from different sources may interleave.  Keep one context per
  // active source so DATA beats recover the correct transaction sideband.
  localparam int RESP_CONTEXT_W = $clog2(RESP_CONTEXTS);
  logic [RESP_CONTEXTS-1:0] resp_valid_r;
  logic [RESP_CONTEXTS-1:0][x_cord_width_p-1:0] resp_src_x_r;
  logic [RESP_CONTEXTS-1:0][y_cord_width_p-1:0] resp_src_y_r;
  logic [RESP_CONTEXTS-1:0][STATE_WORDS_W-1:0] resp_state_words_r;
  logic [RESP_CONTEXTS-1:0][STATE_WORDS_W-1:0] resp_data_cnt_r;
  logic [RESP_CONTEXTS-1:0] resp_is_factor_r;
  logic [RESP_CONTEXTS-1:0][TXN_ID_W-1:0] resp_txn_id_r;
  logic resp_ctx_found;
  logic [RESP_CONTEXT_W-1:0] resp_ctx_idx;
  logic resp_free_found;
  logic [RESP_CONTEXT_W-1:0] resp_free_idx;

  always_comb begin
    resp_ctx_found = 1'b0;
    resp_ctx_idx = '0;
    resp_free_found = 1'b0;
    resp_free_idx = '0;
    for (int r = 0; r < RESP_CONTEXTS; r++) begin
      if (!resp_ctx_found && resp_valid_r[r]
          && (resp_src_x_r[r] == in_src_x_i)
          && (resp_src_y_r[r] == in_src_y_i)) begin
        resp_ctx_found = 1'b1;
        resp_ctx_idx = RESP_CONTEXT_W'(r);
      end
      if (!resp_free_found && !resp_valid_r[r]) begin
        resp_free_found = 1'b1;
        resp_free_idx = RESP_CONTEXT_W'(r);
      end
    end
  end

  // ── Output assignments ──
  // Notification
  assign rx_notif_valid_o = is_gbp_w && (offset_w == 16'(MBX_NOTIFICATION));
  assign rx_notif_source_node_id_o = NODE_ID_W'(in_data_i[NODE_ID_W-1:0]);
  assign rx_notif_is_factor_o = in_data_i[NODE_ID_W];
  assign rx_notif_source_x_o = in_src_x_i;
  assign rx_notif_source_y_o = in_src_y_i;

  // Fetch request.  Payload layout is defined in noc_adapter_tx.sv.
  assign fetch_req_store_w = is_gbp_w && ((offset_w == 16'(MBX_FETCH_REQ_0))
                                        || (offset_w == 16'(MBX_FETCH_REQ_1)));
  assign req_cur_consumer_id_w = NODE_ID_W'(in_data_i[NODE_ID_W-1:0]);
  assign req_cur_target_id_w = NODE_ID_W'(in_data_i[2*NODE_ID_W-1:NODE_ID_W]);
  assign req_cur_txn_id_w = TXN_ID_W'(in_data_i[2*NODE_ID_W +: TXN_ID_W]);
  assign req_cur_is_factor_w = in_data_i[2*NODE_ID_W+TXN_ID_W];
  assign req_cur_ba_snapshot_w = (offset_w == 16'(MBX_FETCH_REQ_1));

  assign rx_fetch_req_valid_o = (req_count_r != '0);
  assign rx_fetch_req_target_node_id_o = req_fifo[req_rd_ptr_r].target_id;
  assign rx_fetch_req_consumer_node_id_o = req_fifo[req_rd_ptr_r].consumer_id;
  assign rx_fetch_req_is_factor_o = req_fifo[req_rd_ptr_r].is_factor;
  assign rx_fetch_req_ba_snapshot_o = req_fifo[req_rd_ptr_r].ba_snapshot;
  assign rx_fetch_req_src_x_o = req_fifo[req_rd_ptr_r].src_x;
  assign rx_fetch_req_src_y_o = req_fifo[req_rd_ptr_r].src_y;
  assign rx_fetch_req_txn_id_o = req_fifo[req_rd_ptr_r].txn_id;

  // Fetch response
  assign rx_fetch_resp_valid_o = is_gbp_w && (
    (offset_w == 16'(MBX_RESP_META)) ||
    (offset_w == 16'(MBX_RESP_DATA)) ||
    (offset_w == 16'(MBX_RESP_DONE))
  );
  always_comb begin
    rx_fetch_resp_is_factor_o = 1'b0;
    rx_fetch_resp_state_words_o = '0;
    if (offset_w == 16'(MBX_RESP_META)) begin
      rx_fetch_resp_is_factor_o = in_data_i[data_width_p-1];
      rx_fetch_resp_state_words_o = STATE_WORDS_W'(in_data_i[STATE_WORDS_W-1:0]);
    end else if (resp_ctx_found) begin
      rx_fetch_resp_is_factor_o = resp_is_factor_r[resp_ctx_idx];
      rx_fetch_resp_state_words_o = resp_state_words_r[resp_ctx_idx];
    end
  end
  assign rx_fetch_resp_data_o = in_data_i;
  assign rx_fetch_resp_data_valid_o = is_gbp_w && (offset_w == 16'(MBX_RESP_DATA));
  assign rx_fetch_resp_last_o = rx_fetch_resp_data_valid_o && resp_ctx_found
                              && (resp_data_cnt_r[resp_ctx_idx]
                                  == resp_state_words_r[resp_ctx_idx] - 1'b1);
  // DONE store payload: {txn_id, node_id, consumer_node_id}
  // consumer_node_id at LSB, node_id in middle, txn_id at MSB
  assign rx_fetch_resp_done_valid_o = is_gbp_w && (offset_w == 16'(MBX_RESP_DONE));
  always_comb begin
    if (offset_w == 16'(MBX_RESP_META)) begin
      rx_fetch_resp_txn_id_o = TXN_ID_W'(in_data_i[data_width_p-2 -: TXN_ID_W]);
    end else if (offset_w == 16'(MBX_RESP_DONE)) begin
      rx_fetch_resp_txn_id_o = TXN_ID_W'(in_data_i[data_width_p-1 -: TXN_ID_W]);
    end else begin
      rx_fetch_resp_txn_id_o = resp_ctx_found ? resp_txn_id_r[resp_ctx_idx] : '0;
    end
  end
  assign rx_fetch_resp_node_id_o = NODE_ID_W'(in_data_i[NODE_ID_W-1:0]);
  assign rx_fetch_resp_consumer_node_id_o = NODE_ID_W'(in_data_i[2*NODE_ID_W-1:NODE_ID_W]);

  assign req_full_w = (req_count_r == FETCH_REQ_FIFO_CNT_W'(FETCH_REQ_FIFO_DEPTH));
  assign req_dequeue_w = rx_fetch_req_valid_o && rx_fetch_req_ready_i;
  // A dequeue and enqueue may share a full FIFO slot in the same cycle.
  wire resp_meta_store_w = is_gbp_w && (offset_w == 16'(MBX_RESP_META));
  wire resp_meta_ready_w = resp_ctx_found || resp_free_found;
  assign in_yumi_o = is_gbp_w
                   && (!fetch_req_store_w || !req_full_w || req_dequeue_w)
                   && (!resp_meta_store_w || resp_meta_ready_w);
  assign req_enqueue_w = fetch_req_store_w && in_yumi_o;

  // ── Fetch request FIFO ──
  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      req_wr_ptr_r <= '0;
      req_rd_ptr_r <= '0;
      req_count_r <= '0;
    end else begin
      if (req_enqueue_w) begin
        req_fifo[req_wr_ptr_r] <= '{
          is_factor: req_cur_is_factor_w,
          ba_snapshot: req_cur_ba_snapshot_w,
          consumer_id: req_cur_consumer_id_w,
          target_id: req_cur_target_id_w,
          txn_id: req_cur_txn_id_w,
          src_x: in_src_x_i,
          src_y: in_src_y_i
        };
        req_wr_ptr_r <= req_wr_ptr_r + 1'b1;
      end
      if (req_dequeue_w) begin
        req_rd_ptr_r <= req_rd_ptr_r + 1'b1;
      end
      unique case ({req_enqueue_w, req_dequeue_w})
        2'b10: req_count_r <= req_count_r + 1'b1;
        2'b01: req_count_r <= req_count_r - 1'b1;
        default: ;
      endcase
    end
  end

  // ── Response tracking ──
  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      resp_valid_r <= '0;
      resp_src_x_r <= '0;
      resp_src_y_r <= '0;
      resp_state_words_r <= '0;
      resp_data_cnt_r <= '0;
      resp_is_factor_r <= 1'b0;
      resp_txn_id_r <= '0;
    end else begin
      if (is_gbp_w && in_yumi_o) begin
        case (offset_w)
          16'(MBX_RESP_META): begin
            logic [RESP_CONTEXT_W-1:0] use_idx;
            use_idx = resp_ctx_found ? resp_ctx_idx : resp_free_idx;
            resp_valid_r[use_idx] <= 1'b1;
            resp_src_x_r[use_idx] <= in_src_x_i;
            resp_src_y_r[use_idx] <= in_src_y_i;
            resp_is_factor_r[use_idx] <= in_data_i[data_width_p-1];
            resp_txn_id_r[use_idx] <= TXN_ID_W'(in_data_i[data_width_p-2 -: TXN_ID_W]);
            resp_state_words_r[use_idx] <= STATE_WORDS_W'(in_data_i[STATE_WORDS_W-1:0]);
            resp_data_cnt_r[use_idx] <= '0;
          end
          16'(MBX_RESP_DATA): begin
            if (resp_ctx_found)
              resp_data_cnt_r[resp_ctx_idx] <= resp_data_cnt_r[resp_ctx_idx] + 1'b1;
          end
          16'(MBX_RESP_DONE): begin
            if (resp_ctx_found) begin
              resp_valid_r[resp_ctx_idx] <= 1'b0;
              resp_data_cnt_r[resp_ctx_idx] <= '0;
            end
          end
          default: ;
        endcase
      end
    end
  end

endmodule
