// pull_server_top.sv
// Unit test wrapper for pull_server

module pull_server_top (
    input  logic        clk
    , input  logic        rst_n

    // Request
    , input  logic        req_valid_i
    , input  logic [10:0] req_target_node_id_i
    , input  logic [10:0] req_consumer_node_id_i
    , input  logic        req_is_factor_i
    , input  logic [5:0]  req_fetch_src_x_i
    , input  logic [4:0]  req_fetch_src_y_i
    , input  logic [5:0]  req_txn_id_i
    , input  logic        req_ba_snapshot_i
    , output logic        req_ready_o

    // TX response
    , output logic        tx_fetch_resp_valid_o
    , input  logic        tx_fetch_resp_ready_i
    , output logic [10:0] tx_fetch_resp_node_id_o
    , output logic [10:0] tx_fetch_resp_consumer_node_id_o
    , output logic        tx_fetch_resp_is_factor_o
    , output logic [8:0]  tx_fetch_resp_state_words_o
    , output logic [31:0] tx_fetch_resp_data_o
    , output logic        tx_fetch_resp_data_valid_o
    , output logic        tx_fetch_resp_last_o
    , output logic [5:0]  tx_fetch_resp_txn_id_o
);

  // SPM read port
  logic         spm_rd_valid;
  logic [13:0]  spm_rd_addr;
  logic         spm_rd_ready;
  logic [63:0] spm_rd_data;

  // One-cycle SPM read model with multiple test nodes.  The real SPM arbiter
  // pulses rd_ready one cycle after accepting rd_valid, with rd_data for the
  // accepted address.
  logic        spm_rd_ready_r;
  logic [13:0] spm_rd_addr_r;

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

  function automatic logic [31:0] snapshot_word(input logic [13:0] addr);
    begin
      snapshot_word = '0;
      if ((addr >= 14'h31B) && (addr <= 14'h335))
        snapshot_word = 32'hC0000000 + (addr - 14'h31B);
      else if ((addr >= 14'h336) && (addr <= 14'h33B))
        snapshot_word = 32'hC000001B + (addr - 14'h336);
      else if ((addr >= 14'h409) && (addr <= 14'h411))
        snapshot_word = 32'hD0000000 + (addr - 14'h409);
      else if ((addr >= 14'h412) && (addr <= 14'h414))
        snapshot_word = 32'hD0000009 + (addr - 14'h412);
      else if ((addr >= 14'h500) && (addr <= 14'h51A))
        snapshot_word = 32'hE0000000 + (addr - 14'h500);
    end
  endfunction

  always_comb begin
    spm_rd_data = '0;
    case (spm_rd_addr_r)
      // Node headers live at node_id * 2.
      // Node 0x10 header: 2 state words at state_base=0x100
      14'h020: spm_rd_data = gbp_pkg::pack_node_header(11'h010, 4'd3, 11'd2, 14'd4, 14'h100, 9'd2, 1'b0);
      // Node 0x11 header: 0 state words
      14'h022: spm_rd_data = gbp_pkg::pack_node_header(11'h011, 4'd3, 11'd2, 14'd4, 14'h000, 9'd0, 1'b0);
      // Node 0x12 header: 4 state words at state_base=0x200
      14'h024: spm_rd_data = gbp_pkg::pack_node_header(11'h012, 4'd3, 11'd2, 14'd4, 14'h200, 9'd4, 1'b0);
      // Node 0x13 header: 6D camera record at state_base=0x300.
      14'h026: spm_rd_data = gbp_pkg::pack_node_header(11'h013, 4'd6, 11'd1, 14'd4, 14'h300, 9'd60, 1'b0);
      // Node 0x14 header: 3D landmark record at state_base=0x400.
      14'h028: spm_rd_data = gbp_pkg::pack_node_header(11'h014, 4'd3, 11'd1, 14'd4, 14'h400, 9'd22, 1'b0);
      // Node 0x15 header: directed 6D BA factor at state_base=0x500.
      14'h02A: spm_rd_data = gbp_pkg::pack_node_header(11'h015, 4'd6, 11'd2, 14'd4, 14'h500, 9'd72, 1'b1);
      // State words for node 0x10.  Address 0x100 and 0x101 return the same
      // 64-bit beat; pull_server selects low/high half by data_cnt[0].
      14'h100,
      14'h101: spm_rd_data = {32'hBEEF0001, 32'hDEAD0000};
      // State words for node 0x12.
      14'h200,
      14'h201: spm_rd_data = {32'hA0000001, 32'hA0000000};
      14'h202,
      14'h203: spm_rd_data = {32'hA0000003, 32'hA0000002};
      default: spm_rd_data = '0;
    endcase
    // A real SPM response always contains both halves of the aligned beat,
    // independent of which word address selected the read.
    if (((spm_rd_addr_r >= 14'h31A) && (spm_rd_addr_r <= 14'h33B))
        || ((spm_rd_addr_r >= 14'h408) && (spm_rd_addr_r <= 14'h415))
        || ((spm_rd_addr_r >= 14'h500) && (spm_rd_addr_r <= 14'h51A))) begin
      spm_rd_data[31:0] = snapshot_word({spm_rd_addr_r[13:1], 1'b0});
      spm_rd_data[63:32] = snapshot_word({spm_rd_addr_r[13:1], 1'b0} + 14'd1);
    end
  end

  pull_server dut (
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
    ,.req_ba_snapshot_i(req_ba_snapshot_i)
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
