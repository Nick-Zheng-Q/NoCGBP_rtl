// spm_bank.sv
// SPM (Scratchpad Memory) bank.
//
// Default simulation uses a behavioral 1RW memory with byte-enable writes.
// Define GBP_USE_SRAM8KB during synthesis to instantiate the ARM/SMIC 1024x64
// single-port SRAM macro from syn/sram.

import gbp_pkg::*;
module spm_bank #(
    parameter int BANK_ID = 0
)(
    input logic clk_i,
    input logic rst_n_i,

    // Read port
    input  logic                  bank_rd_en,
    input  logic [ROW_ADDR_W-1:0] bank_rd_addr,
    output logic [ BEAT_BITS-1:0] bank_rd_data,

    // Write port
    input logic                  bank_wr_en,
    input logic [ROW_ADDR_W-1:0] bank_wr_addr,
    input logic [ BEAT_BITS-1:0] bank_wr_data,
    input logic [   WSTRB_W-1:0] bank_wr_wstrb
);

  logic reset_i;
  assign reset_i = ~rst_n_i;

`ifdef GBP_USE_SRAM8KB
  // The SRAM macro is single-port. spm_arbiter must not issue read and write
  // requests to the same bank in the same cycle. Writes use active-low bit WEN.
  localparam int SRAM_ADDR_W_LP = 10;

  logic [BEAT_BITS-1:0] sram_q;
  logic [BEAT_BITS-1:0] sram_wen_n;
  logic [SRAM_ADDR_W_LP-1:0] sram_addr;

  always_comb begin
    sram_addr  = bank_wr_en ? bank_wr_addr[SRAM_ADDR_W_LP-1:0]
                            : bank_rd_addr[SRAM_ADDR_W_LP-1:0];
    sram_wen_n = '1;
    if (bank_wr_en) begin
      for (int i = 0; i < WSTRB_W; i++) begin
        sram_wen_n[8*i +: 8] = {8{~bank_wr_wstrb[i]}};
      end
    end
  end

  sram_8kb u_sram_8kb (
    .Q    (sram_q),
    .CLK  (clk_i),
    .CEN  (~(bank_rd_en | bank_wr_en)),
    .GWEN (~bank_wr_en),
    .A    (sram_addr),
    .D    (bank_wr_data),
    .WEN  (sram_wen_n),
    .STOV (1'b0),
    .EMA  (3'b000),
    .EMAW (2'b00),
    .EMAS (1'b0),
    .RET1N(rst_n_i),
    .WABL (1'b0),
    .WABLM(2'b00)
  );

  assign bank_rd_data = reset_i ? '0 : sram_q;
`else
  // Behavioral 1RW memory model. A same-cycle write has priority over read.
  logic [BEAT_BITS-1:0] mem_r [(1<<ROW_ADDR_W)-1:0];

  always_ff @(posedge clk_i) begin
    if (reset_i) begin
      bank_rd_data <= '0;
    end else if (bank_rd_en && !bank_wr_en) begin
      bank_rd_data <= mem_r[bank_rd_addr];
    end
  end

  always_ff @(posedge clk_i) begin
    if (bank_wr_en) begin
      for (int i = 0; i < WSTRB_W; i++) begin
        if (bank_wr_wstrb[i]) begin
          mem_r[bank_wr_addr][8*i +: 8] <= bank_wr_data[8*i +: 8];
        end
      end
    end
  end
`endif

endmodule
