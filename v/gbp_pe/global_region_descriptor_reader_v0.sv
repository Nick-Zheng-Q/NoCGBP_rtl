// global_region_descriptor_reader_v0.sv
// V0 DRAM descriptor reader front-end for global_region_descriptor_walker_v0.
//
// This block reads a fixed-size descriptor table from a 64-bit read interface,
// converts each 4-beat descriptor into one walker host_entry transaction, then
// starts the existing host-loaded descriptor walker.  It can also read a small
// two-beat run header from DRAM first; the header supplies the descriptor table
// base/count, PE mask, and k_local.  The first descriptor beat packs the PE id
// with PE_W bits so the same format can scale from the current 4PE simulation
// system to the 16PE target.

module global_region_descriptor_reader_v0 #(
    parameter int NUM_PE      = 4,
    parameter int PE_W        = (NUM_PE <= 1) ? 1 : $clog2(NUM_PE),
    parameter int AXI_ADDR_W  = 32,
    parameter int SPM_ADDR_W  = 16,
    parameter int TAG_W       = 8,
    parameter int CHUNK_IDX_W = 8,
    parameter int K_LOCAL_W   = 8,
    parameter int COUNT_W     = 16
) (
    input  logic clk_i,
    input  logic rst_n_i,

    input  logic clear_i,

    input  logic                  start_valid_i,
    output logic                  start_ready_o,
    input  logic                  use_header_i,
    input  logic [AXI_ADDR_W-1:0] desc_base_addr_i,
    input  logic [COUNT_W-1:0]    desc_count_i,
    input  logic [NUM_PE-1:0]     start_pe_mask_i,
    input  logic [K_LOCAL_W-1:0]  start_k_local_i,

    output logic                  busy_o,
    output logic                  done_valid_o,
    output logic                  overflow_o,
    output logic                  walker_error_o,
    output logic [COUNT_W-1:0]    issued_entry_count_o,

    // 64-bit DRAM read interface.  One beat is requested at a time.
    output logic [AXI_ADDR_W-1:0] axi_araddr_o,
    output logic                  axi_arvalid_o,
    input  logic                  axi_arready_i,
    input  logic [63:0]           axi_rdata_i,
    input  logic                  axi_rvalid_i,
    output logic                  axi_rready_o,

    // Host-entry port of global_region_descriptor_walker_v0.
    output logic                  walker_entry_valid_o,
    input  logic                  walker_entry_ready_i,
    output logic [1:0]            walker_entry_kind_o,
    output logic [PE_W-1:0]       walker_entry_pe_o,
    output logic [AXI_ADDR_W-1:0] walker_entry_dram_addr_o,
    output logic [SPM_ADDR_W-1:0] walker_entry_spm_addr_o,
    output logic [15:0]           walker_entry_length_words_o,
    output logic [TAG_W-1:0]      walker_entry_tag_o,
    output logic [CHUNK_IDX_W-1:0] walker_entry_chunk_idx_o,
    output logic [63:0]           walker_entry_chunk_data_o,
    output logic [63:0]           walker_entry_chunk_mask_o,

    // Start/status ports of global_region_descriptor_walker_v0.
    output logic                  walker_start_valid_o,
    input  logic                  walker_start_ready_i,
    output logic [NUM_PE-1:0]     walker_start_pe_mask_o,
    output logic [K_LOCAL_W-1:0]  walker_start_k_local_o,
    input  logic                  walker_done_valid_i,
    input  logic                  walker_overflow_i,
    input  logic                  walker_region_error_i
);

  localparam logic [15:0] HEADER_MAGIC   = 16'h5248; // 'RH'
  localparam logic [15:0] HEADER_VERSION = 16'd1;

  localparam int KIND_LSB  = 0;
  localparam int KIND_W    = 2;
  localparam int PE_LSB    = KIND_LSB + KIND_W;
  localparam int TAG_LSB   = PE_LSB + PE_W;
  localparam int CHUNK_LSB = TAG_LSB + TAG_W;
  localparam int LEN_LSB   = CHUNK_LSB + CHUNK_IDX_W;
  localparam int SPM_LSB   = LEN_LSB + 16;
  // The current descriptor format requires SPM_LSB + SPM_ADDR_W <= 64.

  typedef enum logic [3:0] {
    ST_IDLE,
    ST_HEADER_AR,
    ST_HEADER_R,
    ST_READ_AR,
    ST_READ_R,
    ST_PUSH_ENTRY,
    ST_START_WALKER,
    ST_WAIT_WALKER,
    ST_DONE
  } state_e;

  state_e state_r;

  logic [AXI_ADDR_W-1:0] base_addr_r;
  logic [COUNT_W-1:0] desc_count_r;
  logic [COUNT_W-1:0] entry_idx_r;
  logic [1:0] beat_idx_r;
  logic header_beat_r;
  logic [NUM_PE-1:0] pe_mask_r;
  logic [K_LOCAL_W-1:0] k_local_r;
  logic overflow_r;
  logic walker_error_r;

  logic [1:0] kind_r;
  logic [PE_W-1:0] pe_r;
  logic [TAG_W-1:0] tag_r;
  logic [CHUNK_IDX_W-1:0] chunk_idx_r;
  logic [15:0] length_words_r;
  logic [SPM_ADDR_W-1:0] spm_addr_r;
  logic [AXI_ADDR_W-1:0] dram_addr_r;
  logic [63:0] chunk_data_r;
  logic [63:0] chunk_mask_r;

  wire start_fire = start_valid_i && start_ready_o;
  wire ar_fire = axi_arvalid_o && axi_arready_i;
  wire r_fire = axi_rvalid_i && axi_rready_o;
  wire walker_entry_fire = walker_entry_valid_o && walker_entry_ready_i;
  wire walker_start_fire = walker_start_valid_o && walker_start_ready_i;
  wire last_entry = (entry_idx_r == (desc_count_r - COUNT_W'(1)));

  assign start_ready_o = (state_r == ST_IDLE);
  assign busy_o = (state_r != ST_IDLE) && (state_r != ST_DONE);
  assign done_valid_o = (state_r == ST_DONE);
  assign overflow_o = overflow_r;
  assign walker_error_o = walker_error_r;
  assign issued_entry_count_o = entry_idx_r;

  assign axi_araddr_o = ((state_r == ST_HEADER_AR) || (state_r == ST_HEADER_R))
                      ? (base_addr_r + (header_beat_r ? AXI_ADDR_W'(8) : AXI_ADDR_W'(0)))
                      : (base_addr_r
                         + AXI_ADDR_W'({entry_idx_r, 5'b0})
                         + AXI_ADDR_W'({beat_idx_r, 3'b0}));
  assign axi_arvalid_o = (state_r == ST_HEADER_AR) || (state_r == ST_READ_AR);
  assign axi_rready_o = (state_r == ST_HEADER_R) || (state_r == ST_READ_R);

  assign walker_entry_valid_o = (state_r == ST_PUSH_ENTRY);
  assign walker_entry_kind_o = kind_r;
  assign walker_entry_pe_o = pe_r;
  assign walker_entry_dram_addr_o = dram_addr_r;
  assign walker_entry_spm_addr_o = spm_addr_r;
  assign walker_entry_length_words_o = length_words_r;
  assign walker_entry_tag_o = tag_r;
  assign walker_entry_chunk_idx_o = chunk_idx_r;
  assign walker_entry_chunk_data_o = chunk_data_r;
  assign walker_entry_chunk_mask_o = chunk_mask_r;

  assign walker_start_valid_o = (state_r == ST_START_WALKER);
  assign walker_start_pe_mask_o = pe_mask_r;
  assign walker_start_k_local_o = k_local_r;

  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      state_r <= ST_IDLE;
      base_addr_r <= '0;
      desc_count_r <= '0;
      entry_idx_r <= '0;
      beat_idx_r <= '0;
      header_beat_r <= 1'b0;
      pe_mask_r <= '0;
      k_local_r <= '0;
      overflow_r <= 1'b0;
      walker_error_r <= 1'b0;
      kind_r <= '0;
      pe_r <= '0;
      tag_r <= '0;
      chunk_idx_r <= '0;
      length_words_r <= '0;
      spm_addr_r <= '0;
      dram_addr_r <= '0;
      chunk_data_r <= '0;
      chunk_mask_r <= '0;
    end else begin
      if (clear_i) begin
        state_r <= ST_IDLE;
        base_addr_r <= '0;
        desc_count_r <= '0;
        entry_idx_r <= '0;
        beat_idx_r <= '0;
        header_beat_r <= 1'b0;
        pe_mask_r <= '0;
        k_local_r <= '0;
        overflow_r <= 1'b0;
        walker_error_r <= 1'b0;
        kind_r <= '0;
        pe_r <= '0;
        tag_r <= '0;
        chunk_idx_r <= '0;
        length_words_r <= '0;
        spm_addr_r <= '0;
        dram_addr_r <= '0;
        chunk_data_r <= '0;
        chunk_mask_r <= '0;
      end else begin
        unique case (state_r)
          ST_IDLE: begin
            if (start_fire) begin
              base_addr_r <= desc_base_addr_i;
              desc_count_r <= desc_count_i;
              entry_idx_r <= '0;
              beat_idx_r <= '0;
              header_beat_r <= 1'b0;
              pe_mask_r <= start_pe_mask_i;
              k_local_r <= start_k_local_i;
              walker_error_r <= 1'b0;
              overflow_r <= 1'b0;
              if (use_header_i) begin
                state_r <= ST_HEADER_AR;
              end else if (desc_count_i == '0) begin
                state_r <= ST_START_WALKER;
              end else begin
                state_r <= ST_READ_AR;
              end
            end
          end

          ST_HEADER_AR: begin
            if (ar_fire) state_r <= ST_HEADER_R;
          end

          ST_HEADER_R: begin
            if (r_fire) begin
              if (!header_beat_r) begin
                if ((axi_rdata_i[15:0] != HEADER_MAGIC) || (axi_rdata_i[31:16] != HEADER_VERSION)) begin
                  overflow_r <= 1'b1;
                  state_r <= ST_DONE;
                end else begin
                  desc_count_r <= axi_rdata_i[32 +: COUNT_W];
                  header_beat_r <= 1'b1;
                  state_r <= ST_HEADER_AR;
                end
              end else begin
                base_addr_r <= axi_rdata_i[AXI_ADDR_W-1:0];
                pe_mask_r <= axi_rdata_i[32 +: NUM_PE];
                k_local_r <= axi_rdata_i[32 + NUM_PE +: K_LOCAL_W];
                entry_idx_r <= '0;
                beat_idx_r <= '0;
                header_beat_r <= 1'b0;
                if (desc_count_r == '0) begin
                  state_r <= ST_START_WALKER;
                end else begin
                  state_r <= ST_READ_AR;
                end
              end
            end
          end

          ST_READ_AR: begin
            if (ar_fire) state_r <= ST_READ_R;
          end

          ST_READ_R: begin
            if (r_fire) begin
              unique case (beat_idx_r)
                2'd0: begin
                  kind_r <= axi_rdata_i[KIND_LSB +: KIND_W];
                  pe_r <= axi_rdata_i[PE_LSB +: PE_W];
                  tag_r <= axi_rdata_i[TAG_LSB +: TAG_W];
                  chunk_idx_r <= axi_rdata_i[CHUNK_LSB +: CHUNK_IDX_W];
                  length_words_r <= axi_rdata_i[LEN_LSB +: 16];
                  spm_addr_r <= axi_rdata_i[SPM_LSB +: SPM_ADDR_W];
                end
                2'd1: begin
                  dram_addr_r <= axi_rdata_i[AXI_ADDR_W-1:0];
                end
                2'd2: begin
                  chunk_data_r <= axi_rdata_i;
                end
                2'd3: begin
                  chunk_mask_r <= axi_rdata_i;
                end
                default: ;
              endcase
              if (beat_idx_r == 2'd3) begin
                state_r <= ST_PUSH_ENTRY;
              end else begin
                beat_idx_r <= beat_idx_r + 2'd1;
                state_r <= ST_READ_AR;
              end
            end
          end

          ST_PUSH_ENTRY: begin
            if (walker_entry_fire) begin
              if (last_entry) begin
                entry_idx_r <= entry_idx_r + COUNT_W'(1);
                state_r <= ST_START_WALKER;
              end else begin
                entry_idx_r <= entry_idx_r + COUNT_W'(1);
                beat_idx_r <= '0;
                state_r <= ST_READ_AR;
              end
            end
          end

          ST_START_WALKER: begin
            if (walker_start_fire) begin
              state_r <= ST_WAIT_WALKER;
            end
          end

          ST_WAIT_WALKER: begin
            if (walker_done_valid_i) begin
              if (walker_overflow_i || walker_region_error_i) walker_error_r <= 1'b1;
              state_r <= ST_DONE;
            end
          end

          ST_DONE: begin
            if (!start_valid_i) state_r <= ST_IDLE;
          end

          default: state_r <= ST_IDLE;
        endcase
      end
    end
  end

endmodule
