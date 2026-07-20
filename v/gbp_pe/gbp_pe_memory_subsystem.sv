// gbp_pe_memory_subsystem.sv
// Encapsulates the SPM arbitration and bank array.
// Exposes a 7-client read/write port vector and instantiates the 8 banks
// inside the wrapper so that memory subsystem tests can exercise the full
// interleaved path without pulling in the rest of the PE.

module gbp_pe_memory_subsystem
  import gbp_pkg::*;
#(
    parameter int NUM_BANKS   = gbp_pkg::NUM_BANKS,
    parameter int NUM_CLIENTS = 7,
    parameter int SPM_ADDR_W  = gbp_pkg::SPM_ADDR_W,
    parameter int BEAT_BITS   = gbp_pkg::BEAT_BITS,
    parameter int ROW_ADDR_W  = gbp_pkg::ROW_ADDR_W,
    parameter int WSTRB_W     = gbp_pkg::WSTRB_W
)(
    input  logic clk,
    input  logic rst_n,

    // Client read ports
    input  logic [NUM_CLIENTS-1:0]              rd_valid_i,
    output logic [NUM_CLIENTS-1:0]              rd_ready_o,
    input  logic [NUM_CLIENTS-1:0][SPM_ADDR_W-1:0] rd_addr_i,
    output logic [NUM_CLIENTS-1:0][BEAT_BITS-1:0]   rd_data_o,

    // Client write ports
    input  logic [NUM_CLIENTS-1:0]              wr_valid_i,
    output logic [NUM_CLIENTS-1:0]              wr_ready_o,
    input  logic [NUM_CLIENTS-1:0][SPM_ADDR_W-1:0] wr_addr_i,
    input  logic [NUM_CLIENTS-1:0][BEAT_BITS-1:0]   wr_data_i,
    input  logic [NUM_CLIENTS-1:0][WSTRB_W-1:0] wr_wstrb_i,

    // High only after every accepted write has reached the bank interface.
    output logic writes_idle_o
);

  // -------------------------------------------------------------------------
  // SPM Arbiter
  // -------------------------------------------------------------------------
  logic [NUM_BANKS-1:0]                bank_rd_en;
  logic [NUM_BANKS-1:0][ROW_ADDR_W-1:0] bank_rd_addr;
  logic [NUM_BANKS-1:0][BEAT_BITS-1:0]  bank_rd_data;

  logic [NUM_BANKS-1:0]                bank_wr_en;
  logic [NUM_BANKS-1:0][ROW_ADDR_W-1:0] bank_wr_addr;
  logic [NUM_BANKS-1:0][BEAT_BITS-1:0]  bank_wr_data;
  logic [NUM_BANKS-1:0][WSTRB_W-1:0]   bank_wr_wstrb;

  // One-entry write request buffer per client.  When the buffer is empty, the
  // current request still passes directly into the arbiter, so an uncongested
  // write commits in the same cycle as before.  If the arbiter does not accept
  // it, the request is saved and replayed from registers.  wr_ready_o is only a
  // function of the buffer state, so the current cycle's wr_addr_i cannot feed
  // back into wr_ready_o.
  logic [NUM_CLIENTS-1:0]                    arb_wr_valid;
  logic [NUM_CLIENTS-1:0]                    arb_wr_ready;
  logic [NUM_CLIENTS-1:0][SPM_ADDR_W-1:0]    arb_wr_addr;
  logic [NUM_CLIENTS-1:0][BEAT_BITS-1:0]     arb_wr_data;
  logic [NUM_CLIENTS-1:0][WSTRB_W-1:0]       arb_wr_wstrb;

  logic [NUM_CLIENTS-1:0]                    wr_buf_valid_r;
  logic [NUM_CLIENTS-1:0][SPM_ADDR_W-1:0]    wr_buf_addr_r;
  logic [NUM_CLIENTS-1:0][BEAT_BITS-1:0]     wr_buf_data_r;
  logic [NUM_CLIENTS-1:0][WSTRB_W-1:0]       wr_buf_wstrb_r;

  assign writes_idle_o = !(|wr_buf_valid_r) && !(|wr_valid_i);

  for (genvar c = 0; c < NUM_CLIENTS; c++) begin : gen_wr_input_buffer
    wire arb_accept = arb_wr_valid[c] && arb_wr_ready[c];
    wire input_fire = wr_valid_i[c] && wr_ready_o[c];

    assign arb_wr_valid[c] = wr_buf_valid_r[c] || wr_valid_i[c];
    assign arb_wr_addr[c]  = wr_buf_valid_r[c] ? wr_buf_addr_r[c]  : wr_addr_i[c];
    assign arb_wr_data[c]  = wr_buf_valid_r[c] ? wr_buf_data_r[c]  : wr_data_i[c];
    assign arb_wr_wstrb[c] = wr_buf_valid_r[c] ? wr_buf_wstrb_r[c] : wr_wstrb_i[c];

    assign wr_ready_o[c] = !wr_buf_valid_r[c];

    always_ff @(posedge clk) begin
      if (!rst_n) begin
        wr_buf_valid_r[c] <= 1'b0;
        wr_buf_addr_r[c]  <= '0;
        wr_buf_data_r[c]  <= '0;
        wr_buf_wstrb_r[c] <= '0;
      end else if (wr_buf_valid_r[c]) begin
        if (arb_accept) begin
          wr_buf_valid_r[c] <= 1'b0;
        end
      end else begin
        if (input_fire && !arb_accept) begin
          wr_buf_valid_r[c] <= 1'b1;
          wr_buf_addr_r[c]  <= wr_addr_i[c];
          wr_buf_data_r[c]  <= wr_data_i[c];
          wr_buf_wstrb_r[c] <= wr_wstrb_i[c];
        end
      end
    end
  end

  spm_arbiter #(
    .NUM_BANKS(NUM_BANKS)
    ,.NUM_CLIENTS(NUM_CLIENTS)
    ,.SPM_ADDR_W(SPM_ADDR_W)
    ,.BEAT_BITS(BEAT_BITS)
    ,.ROW_ADDR_W(ROW_ADDR_W)
    ,.WSTRB_W(WSTRB_W)
  ) u_spm_arbiter (
    .clk_i(clk)
    ,.rst_n_i(rst_n)
    ,.rd_valid_i(rd_valid_i)
    ,.rd_ready_o(rd_ready_o)
    ,.rd_addr_i(rd_addr_i)
    ,.rd_data_o(rd_data_o)
    ,.wr_valid_i(arb_wr_valid)
    ,.wr_ready_o(arb_wr_ready)
    ,.wr_addr_i(arb_wr_addr)
    ,.wr_data_i(arb_wr_data)
    ,.wr_wstrb_i(arb_wr_wstrb)
    ,.bank_rd_en_o(bank_rd_en)
    ,.bank_rd_addr_o(bank_rd_addr)
    ,.bank_rd_data_i(bank_rd_data)
    ,.bank_wr_en_o(bank_wr_en)
    ,.bank_wr_addr_o(bank_wr_addr)
    ,.bank_wr_data_o(bank_wr_data)
    ,.bank_wr_wstrb_o(bank_wr_wstrb)
  );

  // -------------------------------------------------------------------------
  // SPM Bank Array
  // -------------------------------------------------------------------------
  for (genvar b = 0; b < NUM_BANKS; b++) begin : banks
    spm_bank #(.BANK_ID(b)) u_bank (
      .clk_i(clk)
      ,.rst_n_i(rst_n)
      ,.bank_rd_en(bank_rd_en[b])
      ,.bank_rd_addr(bank_rd_addr[b])
      ,.bank_rd_data(bank_rd_data[b])
      ,.bank_wr_en(bank_wr_en[b])
      ,.bank_wr_addr(bank_wr_addr[b])
      ,.bank_wr_data(bank_wr_data[b])
      ,.bank_wr_wstrb(bank_wr_wstrb[b])
    );
  end

endmodule
