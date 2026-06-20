// pull_server_top.sv
// Unit test wrapper for pull_server

module pull_server_top (
    input  logic        clk
    , input  logic        rst_n

    // Request
    , input  logic        req_valid_i
    , input  logic [9:0] req_target_node_id_i
    , input  logic [9:0] req_consumer_node_id_i
    , input  logic        req_is_factor_i
    , input  logic [5:0]  req_fetch_src_x_i
    , input  logic [4:0]  req_fetch_src_y_i
    , input  logic [5:0]  req_txn_id_i
    , output logic        req_ready_o

    // TX response
    , output logic        tx_fetch_resp_valid_o
    , input  logic        tx_fetch_resp_ready_i
    , output logic [9:0] tx_fetch_resp_node_id_o
    , output logic [9:0] tx_fetch_resp_consumer_node_id_o
    , output logic        tx_fetch_resp_is_factor_o
    , output logic [3:0]  tx_fetch_resp_state_words_o
    , output logic [31:0] tx_fetch_resp_data_o
    , output logic        tx_fetch_resp_data_valid_o
    , output logic        tx_fetch_resp_last_o
    , output logic [5:0]  tx_fetch_resp_txn_id_o
);

  // SPM read port
  logic         spm_rd_valid;
  logic [17:0]  spm_rd_addr;
  logic         spm_rd_ready;
  logic [63:0] spm_rd_data;

  // One-cycle SPM read model with multiple test nodes.  The real SPM arbiter
  // pulses rd_ready one cycle after accepting rd_valid, with rd_data for the
  // accepted address.
  logic        spm_rd_ready_r;
  logic [17:0] spm_rd_addr_r;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      spm_rd_ready_r <= 1'b0;
      spm_rd_addr_r <= '0;
    end else begin
      spm_rd_ready_r <= spm_rd_valid;
      if (spm_rd_valid) begin
        spm_rd_addr_r <= spm_rd_addr;
      end
    end
  end

  assign spm_rd_ready = spm_rd_ready_r;

  always_comb begin
    spm_rd_data = '0;
    case (spm_rd_addr_r)
      // Node headers live at node_id * 2.
      // Node 0x10 header: 2 state words at state_base=0x100
      18'h020: begin
        spm_rd_data[9:0]    = 10'h010;
        spm_rd_data[13:10]  = 4'd3;
        spm_rd_data[17:14]  = 4'd2;
        spm_rd_data[35:18]  = 18'd4;
        spm_rd_data[53:36]  = 18'h100;
        spm_rd_data[59:54]  = 6'd2;
      end
      // Node 0x11 header: 0 state words
      18'h022: begin
        spm_rd_data[9:0]    = 10'h011;
        spm_rd_data[13:10]  = 4'd3;
        spm_rd_data[17:14]  = 4'd2;
        spm_rd_data[35:18]  = 18'd4;
        spm_rd_data[53:36]  = 18'h000;
        spm_rd_data[59:54]  = 6'd0;
      end
      // Node 0x12 header: 4 state words at state_base=0x200
      18'h024: begin
        spm_rd_data[9:0]    = 10'h012;
        spm_rd_data[13:10]  = 4'd3;
        spm_rd_data[17:14]  = 4'd2;
        spm_rd_data[35:18]  = 18'd4;
        spm_rd_data[53:36]  = 18'h200;
        spm_rd_data[59:54]  = 6'd4;
      end
      // State words for node 0x10.  Address 0x100 and 0x101 return the same
      // 64-bit beat; pull_server selects low/high half by data_cnt[0].
      18'h100,
      18'h101: spm_rd_data = {32'hBEEF0001, 32'hDEAD0000};
      // State words for node 0x12.
      18'h200,
      18'h201: spm_rd_data = {32'hA0000001, 32'hA0000000};
      18'h202,
      18'h203: spm_rd_data = {32'hA0000003, 32'hA0000002};
      default: spm_rd_data = '0;
    endcase
  end

  pull_server #(
    .NODE_ID_W(10)
    ,.STATE_WORDS_W(6)
    ,.SPM_ADDR_W(18)
    ,.BEAT_BITS(gbp_pkg::BEAT_BITS)
    ,.X_CORD_W(6)
    ,.Y_CORD_W(5)
    ,.TXN_ID_W(6)
    ,.DATA_WIDTH(32)
  ) dut (
    .clk_i(clk)
    ,.rst_n_i(rst_n)
    ,.req_valid_i(req_valid_i)
    ,.req_ready_o(req_ready_o)
    ,.req_target_node_id_i(req_target_node_id_i)
    ,.req_consumer_node_id_i(req_consumer_node_id_i)
    ,.req_is_factor_i(req_is_factor_i)
    ,.req_fetch_src_x_i(req_fetch_src_x_i)
    ,.req_fetch_src_y_i(req_fetch_src_y_i)
    ,.req_txn_id_i(req_txn_id_i)
    ,.spm_rd_valid_o(spm_rd_valid)
    ,.spm_rd_addr_o(spm_rd_addr)
    ,.spm_rd_ready_i(spm_rd_ready)
    ,.spm_rd_data_i(spm_rd_data)
    ,.tx_fetch_resp_valid_o(tx_fetch_resp_valid_o)
    ,.tx_fetch_resp_ready_i(tx_fetch_resp_ready_i)
    ,.tx_fetch_resp_node_id_o(tx_fetch_resp_node_id_o)
    ,.tx_fetch_resp_consumer_node_id_o(tx_fetch_resp_consumer_node_id_o)
    ,.tx_fetch_resp_is_factor_o(tx_fetch_resp_is_factor_o)
    ,.tx_fetch_resp_state_words_o(tx_fetch_resp_state_words_o)
    ,.tx_fetch_resp_data_o(tx_fetch_resp_data_o)
    ,.tx_fetch_resp_data_valid_o(tx_fetch_resp_data_valid_o)
    ,.tx_fetch_resp_last_o(tx_fetch_resp_last_o)
    ,.tx_fetch_resp_txn_id_o(tx_fetch_resp_txn_id_o)
  );

endmodule
