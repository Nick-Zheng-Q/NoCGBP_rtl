// global_scheduler_dma_v0.sv
// V0 DMA descriptor sequencer for a 4PE tile.
// Host/C++ writes DMA descriptors into a small table, then starts either the
// load direction or the dump direction. The sequencer issues matching
// descriptors to dma_engine one at a time and waits for exactly one completion
// for each issued descriptor.

module global_scheduler_dma_v0 #(
    parameter int NUM_PE      = 4,
    parameter int SPM_ADDR_W  = gbp_pkg::SPM_ADDR_W,
    parameter int AXI_ADDR_W  = 32,
    parameter int TAG_W       = 8,
    parameter int MAX_DESC    = 256
) (
    input  logic clk_i,
    input  logic rst_n_i,

    input  logic clear_i,

    input  logic host_desc_valid_i,
    output logic host_desc_ready_o,
    input  logic host_desc_direction_i,       // 0: DRAM->SPM, 1: SPM->DRAM
    input  logic [$clog2(NUM_PE)-1:0] host_desc_pe_id_i,
    input  logic [AXI_ADDR_W-1:0] host_desc_dram_addr_i,
    input  logic [SPM_ADDR_W-1:0] host_desc_spm_addr_i,
    input  logic [15:0] host_desc_length_words_i,
    input  logic [TAG_W-1:0] host_desc_tag_i,

    input  logic start_valid_i,
    output logic start_ready_o,
    input  logic start_direction_i,

    output logic busy_o,
    output logic done_valid_o,
    output logic [15:0] loaded_desc_count_o,
    output logic [15:0] issued_desc_count_o,
    output logic overflow_o,
    output logic mismatch_o,

    output logic dma_desc_valid_o,
    input  logic dma_desc_ready_i,
    output logic dma_desc_direction_o,
    output logic [$clog2(NUM_PE)-1:0] dma_desc_pe_id_o,
    output logic [AXI_ADDR_W-1:0] dma_desc_dram_addr_o,
    output logic [SPM_ADDR_W-1:0] dma_desc_spm_addr_o,
    output logic [15:0] dma_desc_length_words_o,
    output logic [TAG_W-1:0] dma_desc_tag_o,

    input  logic dma_done_valid_i,
    input  logic [TAG_W-1:0] dma_done_tag_i,
    input  logic [$clog2(NUM_PE)-1:0] dma_done_pe_id_i,
    input  logic dma_error_i
);

  localparam int DESC_IDX_W = (MAX_DESC <= 1) ? 1 : $clog2(MAX_DESC + 1);
  localparam int PE_W       = (NUM_PE <= 1) ? 1 : $clog2(NUM_PE);

  typedef enum logic [1:0] {
    ST_IDLE,
    ST_SCAN,
    ST_WAIT_DONE,
    ST_DONE
  } state_e;

  state_e state_r;

  logic dir_mem      [MAX_DESC];
  logic [PE_W-1:0] pe_mem [MAX_DESC];
  logic [AXI_ADDR_W-1:0] dram_mem [MAX_DESC];
  logic [SPM_ADDR_W-1:0] spm_mem  [MAX_DESC];
  logic [15:0] len_mem [MAX_DESC];
  logic [TAG_W-1:0] tag_mem [MAX_DESC];

  logic [DESC_IDX_W-1:0] desc_count_r;
  logic [DESC_IDX_W-1:0] scan_idx_r;
  logic [DESC_IDX_W-1:0] issued_count_r;
  logic run_direction_r;
  logic overflow_r, mismatch_r;

  logic [PE_W-1:0] active_pe_r;
  logic [TAG_W-1:0] active_tag_r;

  wire push_fire = host_desc_valid_i && host_desc_ready_o;
  wire start_fire = start_valid_i && start_ready_o;
  wire scan_in_range = (scan_idx_r < desc_count_r);
  wire scan_match = scan_in_range && (dir_mem[scan_idx_r] == run_direction_r);
  wire dma_issue_fire = dma_desc_valid_o && dma_desc_ready_i;
  wire dma_done_match = dma_done_valid_i && (dma_done_tag_i == active_tag_r) && (dma_done_pe_id_i == active_pe_r);

  assign host_desc_ready_o = (state_r == ST_IDLE) && (desc_count_r < MAX_DESC[DESC_IDX_W-1:0]);
  assign start_ready_o     = (state_r == ST_IDLE);
  assign busy_o            = (state_r != ST_IDLE) && (state_r != ST_DONE);
  assign done_valid_o      = (state_r == ST_DONE);
  assign loaded_desc_count_o = 16'(desc_count_r);
  assign issued_desc_count_o = 16'(issued_count_r);
  assign overflow_o        = overflow_r;
  assign mismatch_o        = mismatch_r;

  assign dma_desc_valid_o        = (state_r == ST_SCAN) && scan_match;
  assign dma_desc_direction_o    = scan_in_range ? dir_mem[scan_idx_r] : 1'b0;
  assign dma_desc_pe_id_o        = scan_in_range ? pe_mem[scan_idx_r] : '0;
  assign dma_desc_dram_addr_o    = scan_in_range ? dram_mem[scan_idx_r] : '0;
  assign dma_desc_spm_addr_o     = scan_in_range ? spm_mem[scan_idx_r] : '0;
  assign dma_desc_length_words_o = scan_in_range ? len_mem[scan_idx_r] : '0;
  assign dma_desc_tag_o          = scan_in_range ? tag_mem[scan_idx_r] : '0;

  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      state_r        <= ST_IDLE;
      desc_count_r   <= '0;
      scan_idx_r     <= '0;
      issued_count_r <= '0;
      run_direction_r <= 1'b0;
      overflow_r     <= 1'b0;
      mismatch_r     <= 1'b0;
      active_pe_r    <= '0;
      active_tag_r   <= '0;
    end else begin
      if (clear_i) begin
        state_r        <= ST_IDLE;
        desc_count_r   <= '0;
        scan_idx_r     <= '0;
        issued_count_r <= '0;
        run_direction_r <= 1'b0;
        overflow_r     <= 1'b0;
        mismatch_r     <= 1'b0;
        active_pe_r    <= '0;
        active_tag_r   <= '0;
      end else begin
        if (host_desc_valid_i && !host_desc_ready_o && state_r == ST_IDLE)
          overflow_r <= 1'b1;

        if (push_fire) begin
          dir_mem[desc_count_r]  <= host_desc_direction_i;
          pe_mem[desc_count_r]   <= host_desc_pe_id_i;
          dram_mem[desc_count_r] <= host_desc_dram_addr_i;
          spm_mem[desc_count_r]  <= host_desc_spm_addr_i;
          len_mem[desc_count_r]  <= host_desc_length_words_i;
          tag_mem[desc_count_r]  <= host_desc_tag_i;
          desc_count_r <= desc_count_r + 1'b1;
        end

        unique case (state_r)
          ST_IDLE: begin
            if (start_fire) begin
              run_direction_r <= start_direction_i;
              scan_idx_r <= '0;
              issued_count_r <= '0;
              mismatch_r <= 1'b0;
              state_r <= ST_SCAN;
            end
          end

          ST_SCAN: begin
            if (!scan_in_range) begin
              state_r <= ST_DONE;
            end else if (!scan_match) begin
              scan_idx_r <= scan_idx_r + 1'b1;
            end else if (dma_issue_fire) begin
              active_pe_r <= pe_mem[scan_idx_r];
              active_tag_r <= tag_mem[scan_idx_r];
              issued_count_r <= issued_count_r + 1'b1;
              state_r <= ST_WAIT_DONE;
            end
          end

          ST_WAIT_DONE: begin
            if (dma_done_valid_i) begin
              if (dma_error_i || !dma_done_match) mismatch_r <= 1'b1;
              scan_idx_r <= scan_idx_r + 1'b1;
              state_r <= ST_SCAN;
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
