// global_region_descriptor_walker_v0.sv
// V0 host-loaded descriptor walker for one region.
//
// The host writes one ordered descriptor table into this block.  On start, the
// walker clears the existing GS DMA descriptor table and region-controller
// table, pushes DMA descriptors into global_scheduler_dma_v0, pushes bitmap
// chunks into global_region_controller_v0, starts the region controller, and
// waits for it to finish.
//
// The host-entry/start interface is a simple configuration interface.  The
// upstream block must not assert host_entry_valid_i and start_valid_i in the
// same cycle.  This keeps the ready signals independent of the other channel's
// valid input and avoids input-to-ready combinational timing paths.

module global_region_descriptor_walker_v0 #(
    parameter int NUM_PE      = 4,
    parameter int PE_W        = (NUM_PE <= 1) ? 1 : $clog2(NUM_PE),
    parameter int MAX_ENTRIES = 256,
    parameter int ENTRY_W     = (MAX_ENTRIES <= 1) ? 1 : $clog2(MAX_ENTRIES + 1),
    parameter int SPM_ADDR_W  = 16,
    parameter int AXI_ADDR_W  = 32,
    parameter int TAG_W       = 8,
    parameter int CHUNK_IDX_W = 8,
    parameter int K_LOCAL_W   = 8
) (
    input  logic clk_i,
    input  logic rst_n_i,

    input  logic clear_i,

    // Host-loaded descriptor table. Accepted only while idle.
    input  logic                  host_entry_valid_i,
    output logic                  host_entry_ready_o,
    input  logic [1:0]            host_entry_kind_i,  // 0 load, 1 store, 2 factor bitmap, 3 variable bitmap
    input  logic [PE_W-1:0]       host_entry_pe_i,
    input  logic [AXI_ADDR_W-1:0] host_entry_dram_addr_i,
    input  logic [SPM_ADDR_W-1:0] host_entry_spm_addr_i,
    input  logic [15:0]           host_entry_length_words_i,
    input  logic [TAG_W-1:0]      host_entry_tag_i,
    input  logic [CHUNK_IDX_W-1:0] host_entry_chunk_idx_i,
    input  logic [63:0]           host_entry_chunk_data_i,
    input  logic [63:0]           host_entry_chunk_mask_i,

    input  logic                  start_valid_i,
    output logic                  start_ready_o,
    input  logic [NUM_PE-1:0]     start_pe_mask_i,
    input  logic [K_LOCAL_W-1:0]  start_k_local_i,

    output logic                  busy_o,
    output logic                  done_valid_o,
    output logic                  overflow_o,
    output logic                  region_error_o,
    output logic [15:0]           loaded_entry_count_o,

    // Existing GS DMA descriptor table write port and clear pulse.
    output logic                  gs_dma_clear_o,
    output logic                  gs_desc_valid_o,
    input  logic                  gs_desc_ready_i,
    output logic                  gs_desc_direction_o,
    output logic [PE_W-1:0]       gs_desc_pe_id_o,
    output logic [AXI_ADDR_W-1:0] gs_desc_dram_addr_o,
    output logic [SPM_ADDR_W-1:0] gs_desc_spm_addr_o,
    output logic [15:0]           gs_desc_length_words_o,
    output logic [TAG_W-1:0]      gs_desc_tag_o,

    // Existing global_region_controller_v0 table write/start ports.
    output logic                  grc_clear_o,
    output logic                  grc_chunk_valid_o,
    input  logic                  grc_chunk_ready_i,
    output logic                  grc_chunk_is_factor_o,
    output logic [PE_W-1:0]       grc_chunk_pe_o,
    output logic [CHUNK_IDX_W-1:0] grc_chunk_idx_o,
    output logic [63:0]           grc_chunk_data_o,
    output logic [63:0]           grc_chunk_mask_o,

    output logic                  grc_start_valid_o,
    input  logic                  grc_start_ready_i,
    output logic [NUM_PE-1:0]     grc_start_pe_mask_o,
    output logic [K_LOCAL_W-1:0]  grc_start_k_local_o,
    output logic                  grc_start_do_dma_load_o,
    output logic                  grc_start_do_dma_store_o,
    input  logic                  grc_done_valid_i,
    input  logic                  grc_overflow_i,
    input  logic                  grc_dma_error_i
);

  localparam logic [1:0] ENTRY_LOAD_DMA      = 2'd0;
  localparam logic [1:0] ENTRY_STORE_DMA     = 2'd1;
  localparam logic [1:0] ENTRY_FACTOR_BITMAP = 2'd2;
  localparam logic [1:0] ENTRY_VAR_BITMAP    = 2'd3;

  localparam int ENTRY_IDX_W = (MAX_ENTRIES <= 1) ? 1 : $clog2(MAX_ENTRIES);

  typedef enum logic [2:0] {
    ST_IDLE,
    ST_CLEAR_GS,
    ST_CLEAR_GRC,
    ST_PUSH_DMA,
    ST_PUSH_BITMAP,
    ST_START_GRC,
    ST_WAIT_GRC,
    ST_DONE
  } state_e;

  state_e state_r;

  logic [1:0] kind_mem [MAX_ENTRIES];
  logic [PE_W-1:0] pe_mem [MAX_ENTRIES];
  logic [AXI_ADDR_W-1:0] dram_mem [MAX_ENTRIES];
  logic [SPM_ADDR_W-1:0] spm_mem [MAX_ENTRIES];
  logic [15:0] len_mem [MAX_ENTRIES];
  logic [TAG_W-1:0] tag_mem [MAX_ENTRIES];
  logic [CHUNK_IDX_W-1:0] chunk_idx_mem [MAX_ENTRIES];
  logic [63:0] chunk_data_mem [MAX_ENTRIES];
  logic [63:0] chunk_mask_mem [MAX_ENTRIES];

  logic [ENTRY_W-1:0] entry_count_r;
  logic [ENTRY_IDX_W-1:0] scan_idx_r;
  logic [NUM_PE-1:0] pe_mask_r;
  logic [K_LOCAL_W-1:0] k_local_r;
  logic has_load_r;
  logic has_store_r;
  logic overflow_r;
  logic region_error_r;

  wire host_fire = host_entry_valid_i && host_entry_ready_o;
  wire start_fire = start_valid_i && start_ready_o;
  wire scan_in_range = (ENTRY_W'(scan_idx_r) < entry_count_r);
  wire [1:0] scan_kind = scan_in_range ? kind_mem[scan_idx_r] : 2'd0;
  wire scan_is_dma = scan_in_range && ((scan_kind == ENTRY_LOAD_DMA) || (scan_kind == ENTRY_STORE_DMA));
  wire scan_is_bitmap = scan_in_range && ((scan_kind == ENTRY_FACTOR_BITMAP) || (scan_kind == ENTRY_VAR_BITMAP));
  wire gs_desc_fire = gs_desc_valid_o && gs_desc_ready_i;
  wire grc_chunk_fire = grc_chunk_valid_o && grc_chunk_ready_i;

  assign host_entry_ready_o = (state_r == ST_IDLE)
                           && (entry_count_r < ENTRY_W'(MAX_ENTRIES));
  assign start_ready_o = (state_r == ST_IDLE);
  assign busy_o = (state_r != ST_IDLE) && (state_r != ST_DONE);
  assign done_valid_o = (state_r == ST_DONE);
  assign overflow_o = overflow_r;
  assign region_error_o = region_error_r;
  assign loaded_entry_count_o = 16'(entry_count_r);

  always_comb begin
    gs_dma_clear_o = 1'b0;
    gs_desc_valid_o = 1'b0;
    gs_desc_direction_o = 1'b0;
    gs_desc_pe_id_o = '0;
    gs_desc_dram_addr_o = '0;
    gs_desc_spm_addr_o = '0;
    gs_desc_length_words_o = '0;
    gs_desc_tag_o = '0;

    grc_clear_o = 1'b0;
    grc_chunk_valid_o = 1'b0;
    grc_chunk_is_factor_o = 1'b0;
    grc_chunk_pe_o = '0;
    grc_chunk_idx_o = '0;
    grc_chunk_data_o = '0;
    grc_chunk_mask_o = '0;

    grc_start_valid_o = 1'b0;
    grc_start_pe_mask_o = pe_mask_r;
    grc_start_k_local_o = k_local_r;
    grc_start_do_dma_load_o = has_load_r;
    grc_start_do_dma_store_o = has_store_r;

    unique case (state_r)
      ST_CLEAR_GS: begin
        gs_dma_clear_o = 1'b1;
      end
      ST_CLEAR_GRC: begin
        grc_clear_o = 1'b1;
      end
      ST_PUSH_DMA: begin
        if (scan_is_dma) begin
          gs_desc_valid_o = 1'b1;
          gs_desc_direction_o = (scan_kind == ENTRY_STORE_DMA);
          gs_desc_pe_id_o = pe_mem[scan_idx_r];
          gs_desc_dram_addr_o = dram_mem[scan_idx_r];
          gs_desc_spm_addr_o = spm_mem[scan_idx_r];
          gs_desc_length_words_o = len_mem[scan_idx_r];
          gs_desc_tag_o = tag_mem[scan_idx_r];
        end
      end
      ST_PUSH_BITMAP: begin
        if (scan_is_bitmap) begin
          grc_chunk_valid_o = 1'b1;
          grc_chunk_is_factor_o = (scan_kind == ENTRY_FACTOR_BITMAP);
          grc_chunk_pe_o = pe_mem[scan_idx_r];
          grc_chunk_idx_o = chunk_idx_mem[scan_idx_r];
          grc_chunk_data_o = chunk_data_mem[scan_idx_r];
          grc_chunk_mask_o = chunk_mask_mem[scan_idx_r];
        end
      end
      ST_START_GRC: begin
        grc_start_valid_o = 1'b1;
      end
      default: ;
    endcase
  end

  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      state_r <= ST_IDLE;
      entry_count_r <= '0;
      scan_idx_r <= '0;
      pe_mask_r <= '0;
      k_local_r <= '0;
      has_load_r <= 1'b0;
      has_store_r <= 1'b0;
      overflow_r <= 1'b0;
      region_error_r <= 1'b0;
    end else begin
      if (clear_i) begin
        state_r <= ST_IDLE;
        entry_count_r <= '0;
        scan_idx_r <= '0;
        pe_mask_r <= '0;
        k_local_r <= '0;
        has_load_r <= 1'b0;
        has_store_r <= 1'b0;
        overflow_r <= 1'b0;
        region_error_r <= 1'b0;
      end else begin
        if (host_entry_valid_i && !host_entry_ready_o && state_r == ST_IDLE && !start_valid_i) begin
          overflow_r <= 1'b1;
        end

        if (host_fire) begin
          kind_mem[entry_count_r] <= host_entry_kind_i;
          pe_mem[entry_count_r] <= host_entry_pe_i;
          dram_mem[entry_count_r] <= host_entry_dram_addr_i;
          spm_mem[entry_count_r] <= host_entry_spm_addr_i;
          len_mem[entry_count_r] <= host_entry_length_words_i;
          tag_mem[entry_count_r] <= host_entry_tag_i;
          chunk_idx_mem[entry_count_r] <= host_entry_chunk_idx_i;
          chunk_data_mem[entry_count_r] <= host_entry_chunk_data_i;
          chunk_mask_mem[entry_count_r] <= host_entry_chunk_mask_i;
          entry_count_r <= entry_count_r + 1'b1;
          if (host_entry_kind_i == ENTRY_LOAD_DMA) has_load_r <= 1'b1;
          if (host_entry_kind_i == ENTRY_STORE_DMA) has_store_r <= 1'b1;
        end

        unique case (state_r)
          ST_IDLE: begin
            if (start_fire) begin
              pe_mask_r <= start_pe_mask_i;
              k_local_r <= start_k_local_i;
              scan_idx_r <= '0;
              region_error_r <= 1'b0;
              state_r <= ST_CLEAR_GS;
            end
          end

          ST_CLEAR_GS: begin
            state_r <= ST_CLEAR_GRC;
          end

          ST_CLEAR_GRC: begin
            scan_idx_r <= '0;
            state_r <= ST_PUSH_DMA;
          end

          ST_PUSH_DMA: begin
            if (!scan_in_range) begin
              scan_idx_r <= '0;
              state_r <= ST_PUSH_BITMAP;
            end else if (!scan_is_dma) begin
              scan_idx_r <= scan_idx_r + 1'b1;
            end else if (gs_desc_fire) begin
              scan_idx_r <= scan_idx_r + 1'b1;
            end
          end

          ST_PUSH_BITMAP: begin
            if (!scan_in_range) begin
              state_r <= ST_START_GRC;
            end else if (!scan_is_bitmap) begin
              scan_idx_r <= scan_idx_r + 1'b1;
            end else if (grc_chunk_fire) begin
              scan_idx_r <= scan_idx_r + 1'b1;
            end
          end

          ST_START_GRC: begin
            if (grc_start_ready_i) begin
              state_r <= ST_WAIT_GRC;
            end
          end

          ST_WAIT_GRC: begin
            if (grc_done_valid_i) begin
              if (grc_overflow_i || grc_dma_error_i) region_error_r <= 1'b1;
              state_r <= ST_DONE;
            end
          end

          ST_DONE: begin
            if (!start_valid_i) begin
              state_r <= ST_IDLE;
            end
          end

          default: state_r <= ST_IDLE;
        endcase
      end
    end
  end

endmodule
