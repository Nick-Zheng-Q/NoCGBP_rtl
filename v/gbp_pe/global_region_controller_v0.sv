// global_region_controller_v0.sv
// V0 region sequencer for the 4PE system test path.
//
// Host/C++ still builds region images, DMA descriptor tables, and bitmap chunks.
// This controller sequences the RTL-visible part of one region:
//
//   optional DMA load -> region clear -> bitmap writes -> region start
//   -> wait region done/quiescent -> optional DMA store -> done

module global_region_controller_v0 #(
    parameter int NUM_PE            = 4,
    parameter int PE_W              = (NUM_PE <= 1) ? 1 : $clog2(NUM_PE),
    parameter int MAX_BITMAP_CHUNKS = 256,
    parameter int CHUNK_IDX_W       = 8,
    parameter int K_LOCAL_W         = 8
) (
    input  logic clk_i,
    input  logic rst_n_i,

    input  logic clear_i,

    // Host-loaded bitmap chunk table.  Each entry is one PE/chunk/is_factor.
    input  logic                  host_chunk_valid_i,
    output logic                  host_chunk_ready_o,
    input  logic                  host_chunk_is_factor_i,
    input  logic [PE_W-1:0]       host_chunk_pe_i,
    input  logic [CHUNK_IDX_W-1:0] host_chunk_idx_i,
    input  logic [63:0]           host_chunk_data_i,
    input  logic [63:0]           host_chunk_mask_i,

    input  logic                  start_valid_i,
    output logic                  start_ready_o,
    input  logic [NUM_PE-1:0]     start_pe_mask_i,
    input  logic [K_LOCAL_W-1:0]  start_k_local_i,
    input  logic                  start_do_dma_load_i,
    input  logic                  start_do_dma_store_i,

    output logic                  busy_o,
    output logic                  done_valid_o,
    output logic                  overflow_o,
    output logic                  dma_error_o,

    // Existing DMA descriptor sequencer control.
    output logic                  gs_start_valid_o,
    input  logic                  gs_start_ready_i,
    output logic                  gs_start_direction_o,  // 0: load, 1: store
    input  logic                  gs_done_valid_i,
    input  logic                  gs_mismatch_i,
    input  logic                  gs_overflow_i,

    // Existing PE bitmap write and region-control ports.
    output logic [NUM_PE-1:0]     sys_bitmap_wr_valid_o,
    input  logic [NUM_PE-1:0]     sys_bitmap_wr_ready_i,
    output logic [NUM_PE-1:0]     sys_bitmap_wr_is_factor_o,
    output logic [NUM_PE-1:0]     sys_bitmap_wr_next_o,
    output logic [NUM_PE-1:0][CHUNK_IDX_W-1:0] sys_bitmap_wr_chunk_idx_o,
    output logic [NUM_PE-1:0][63:0] sys_bitmap_wr_data_o,
    output logic [NUM_PE-1:0][63:0] sys_bitmap_wr_mask_o,

    output logic [NUM_PE-1:0]     sys_region_clear_o,
    output logic [NUM_PE-1:0]     sys_region_start_o,
    output logic [NUM_PE-1:0][K_LOCAL_W-1:0] sys_region_k_local_o,
    input  logic [NUM_PE-1:0]     sys_region_done_i,
    input  logic [NUM_PE-1:0]     sys_region_quiescent_i
);

  localparam int CHUNK_COUNT_W = (MAX_BITMAP_CHUNKS <= 1) ? 1 : $clog2(MAX_BITMAP_CHUNKS + 1);
  localparam int CHUNK_IDX_CNT_W = (MAX_BITMAP_CHUNKS <= 1) ? 1 : $clog2(MAX_BITMAP_CHUNKS);

  typedef enum logic [3:0] {
    ST_IDLE,
    ST_DMA_LOAD_START,
    ST_DMA_LOAD_WAIT,
    ST_REGION_CLEAR,
    ST_BITMAP_FACTOR,
    ST_BITMAP_VAR,
    ST_REGION_START,
    ST_REGION_WAIT,
    ST_DMA_STORE_START,
    ST_DMA_STORE_WAIT,
    ST_DONE
  } state_e;

  state_e state_r;

  logic chunk_is_factor_mem [MAX_BITMAP_CHUNKS];
  logic [PE_W-1:0] chunk_pe_mem [MAX_BITMAP_CHUNKS];
  logic [CHUNK_IDX_W-1:0] chunk_idx_mem [MAX_BITMAP_CHUNKS];
  logic [63:0] chunk_data_mem [MAX_BITMAP_CHUNKS];
  logic [63:0] chunk_mask_mem [MAX_BITMAP_CHUNKS];

  logic [CHUNK_COUNT_W-1:0] chunk_count_r;
  logic [CHUNK_IDX_CNT_W-1:0] scan_idx_r;
  logic [NUM_PE-1:0] pe_mask_r;
  logic [K_LOCAL_W-1:0] k_local_r;
  logic do_dma_store_r;
  logic overflow_r;
  logic dma_error_r;

  wire host_push_fire = host_chunk_valid_i && host_chunk_ready_o;
  wire start_fire = start_valid_i && start_ready_o;
  wire scan_in_range = (CHUNK_COUNT_W'(scan_idx_r) < chunk_count_r);
  wire scan_is_factor = scan_in_range ? chunk_is_factor_mem[scan_idx_r] : 1'b0;
  wire scan_match_factor = scan_in_range && scan_is_factor;
  wire scan_match_var = scan_in_range && !scan_is_factor;
  wire [PE_W-1:0] scan_pe = scan_in_range ? chunk_pe_mem[scan_idx_r] : '0;
  wire [NUM_PE-1:0] scan_pe_mask = (NUM_PE'(1) << scan_pe);
  wire scan_ready = ((sys_bitmap_wr_ready_i & scan_pe_mask) == scan_pe_mask);
  wire bitmap_fire = (|sys_bitmap_wr_valid_o) && scan_ready;
  wire region_done = ((sys_region_done_i & pe_mask_r) == pe_mask_r)
                  && ((sys_region_quiescent_i & pe_mask_r) == pe_mask_r);

  assign host_chunk_ready_o = (state_r == ST_IDLE) && (chunk_count_r < CHUNK_COUNT_W'(MAX_BITMAP_CHUNKS));
  assign start_ready_o = (state_r == ST_IDLE);
  assign busy_o = (state_r != ST_IDLE) && (state_r != ST_DONE);
  assign done_valid_o = (state_r == ST_DONE);
  assign overflow_o = overflow_r;
  assign dma_error_o = dma_error_r;

  always_comb begin
    gs_start_valid_o = 1'b0;
    gs_start_direction_o = 1'b0;
    sys_bitmap_wr_valid_o = '0;
    sys_bitmap_wr_is_factor_o = '0;
    sys_bitmap_wr_next_o = '0;
    sys_bitmap_wr_chunk_idx_o = '0;
    sys_bitmap_wr_data_o = '0;
    sys_bitmap_wr_mask_o = '0;
    sys_region_clear_o = '0;
    sys_region_start_o = '0;
    sys_region_k_local_o = '0;

    for (int pe = 0; pe < NUM_PE; pe++) begin
      sys_region_k_local_o[pe] = k_local_r;
    end

    unique case (state_r)
      ST_DMA_LOAD_START: begin
        gs_start_valid_o = 1'b1;
        gs_start_direction_o = 1'b0;
      end
      ST_DMA_STORE_START: begin
        gs_start_valid_o = 1'b1;
        gs_start_direction_o = 1'b1;
      end
      ST_REGION_CLEAR: begin
        sys_region_clear_o = pe_mask_r;
      end
      ST_BITMAP_FACTOR, ST_BITMAP_VAR: begin
        if (scan_in_range && ((state_r == ST_BITMAP_FACTOR) ? scan_match_factor : scan_match_var)) begin
          sys_bitmap_wr_valid_o = scan_pe_mask;
          sys_bitmap_wr_is_factor_o = scan_is_factor ? scan_pe_mask : '0;
          sys_bitmap_wr_next_o = '0;
          for (int pe = 0; pe < NUM_PE; pe++) begin
            if (PE_W'(pe) == scan_pe) begin
              sys_bitmap_wr_chunk_idx_o[pe] = chunk_idx_mem[scan_idx_r];
              sys_bitmap_wr_data_o[pe] = chunk_data_mem[scan_idx_r];
              sys_bitmap_wr_mask_o[pe] = chunk_mask_mem[scan_idx_r];
            end
          end
        end
      end
      ST_REGION_START: begin
        sys_region_start_o = pe_mask_r;
      end
      default: ;
    endcase
  end

  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      state_r <= ST_IDLE;
      chunk_count_r <= '0;
      scan_idx_r <= '0;
      pe_mask_r <= '0;
      k_local_r <= '0;
      do_dma_store_r <= 1'b0;
      overflow_r <= 1'b0;
      dma_error_r <= 1'b0;
    end else begin
      if (clear_i) begin
        state_r <= ST_IDLE;
        chunk_count_r <= '0;
        scan_idx_r <= '0;
        pe_mask_r <= '0;
        k_local_r <= '0;
        do_dma_store_r <= 1'b0;
        overflow_r <= 1'b0;
        dma_error_r <= 1'b0;
      end else begin
        if (host_chunk_valid_i && !host_chunk_ready_o && state_r == ST_IDLE) overflow_r <= 1'b1;

        if (host_push_fire) begin
          chunk_is_factor_mem[chunk_count_r] <= host_chunk_is_factor_i;
          chunk_pe_mem[chunk_count_r] <= host_chunk_pe_i;
          chunk_idx_mem[chunk_count_r] <= host_chunk_idx_i;
          chunk_data_mem[chunk_count_r] <= host_chunk_data_i;
          chunk_mask_mem[chunk_count_r] <= host_chunk_mask_i;
          chunk_count_r <= chunk_count_r + 1'b1;
        end

        unique case (state_r)
          ST_IDLE: begin
            if (start_fire) begin
              pe_mask_r <= start_pe_mask_i;
              k_local_r <= start_k_local_i;
              do_dma_store_r <= start_do_dma_store_i;
              dma_error_r <= 1'b0;
              scan_idx_r <= '0;
              state_r <= start_do_dma_load_i ? ST_DMA_LOAD_START : ST_REGION_CLEAR;
            end
          end

          ST_DMA_LOAD_START: begin
            if (gs_start_ready_i) state_r <= ST_DMA_LOAD_WAIT;
          end

          ST_DMA_LOAD_WAIT: begin
            if (gs_done_valid_i) begin
              if (gs_mismatch_i || gs_overflow_i) dma_error_r <= 1'b1;
              state_r <= ST_REGION_CLEAR;
            end
          end

          ST_REGION_CLEAR: begin
            scan_idx_r <= '0;
            state_r <= ST_BITMAP_FACTOR;
          end

          ST_BITMAP_FACTOR: begin
            if (!scan_in_range) begin
              scan_idx_r <= '0;
              state_r <= ST_BITMAP_VAR;
            end else if (!scan_match_factor) begin
              scan_idx_r <= scan_idx_r + 1'b1;
            end else if (bitmap_fire) begin
              scan_idx_r <= scan_idx_r + 1'b1;
            end
          end

          ST_BITMAP_VAR: begin
            if (!scan_in_range) begin
              state_r <= ST_REGION_START;
            end else if (!scan_match_var) begin
              scan_idx_r <= scan_idx_r + 1'b1;
            end else if (bitmap_fire) begin
              scan_idx_r <= scan_idx_r + 1'b1;
            end
          end

          ST_REGION_START: begin
            state_r <= ST_REGION_WAIT;
          end

          ST_REGION_WAIT: begin
            if (region_done) state_r <= do_dma_store_r ? ST_DMA_STORE_START : ST_DONE;
          end

          ST_DMA_STORE_START: begin
            if (gs_start_ready_i) state_r <= ST_DMA_STORE_WAIT;
          end

          ST_DMA_STORE_WAIT: begin
            if (gs_done_valid_i) begin
              if (gs_mismatch_i || gs_overflow_i) dma_error_r <= 1'b1;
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
