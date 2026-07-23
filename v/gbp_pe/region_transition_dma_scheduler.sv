// Overlaps RTL-triggered result stores and host-programmed next-Region loads.
// One instance owns the existing DMA descriptor channel of one 2x2 PE tile.
module region_transition_dma_scheduler #(
    parameter int NUM_PE = 4,
    parameter int PE_W = (NUM_PE <= 1) ? 1 : $clog2(NUM_PE),
    parameter int NODE_ID_W = gbp_pkg::NODE_ID_W,
    parameter int SPM_ADDR_W = gbp_pkg::SPM_ADDR_W,
    parameter int AXI_ADDR_W = 32,
    parameter int TAG_W = 8,
    parameter int MAX_DESC = 256,
    parameter int DESC_IDX_W = (MAX_DESC <= 1) ? 1 : $clog2(MAX_DESC)
) (
    input  logic clk_i,
    input  logic rst_n_i,
    input  logic clear_i,

    input  logic                     cfg_valid_i,
    output logic                     cfg_ready_o,
    input  logic                     cfg_is_store_i,
    input  logic [1:0]               cfg_trigger_i,
    input  logic [PE_W-1:0]          cfg_trigger_pe_i,
    input  logic [NODE_ID_W-1:0]     cfg_trigger_node_i,
    input  logic                     cfg_trigger_is_factor_i,
    input  logic                     cfg_second_node_valid_i,
    input  logic [PE_W-1:0]          cfg_second_trigger_pe_i,
    input  logic [NODE_ID_W-1:0]     cfg_second_trigger_node_i,
    input  logic                     cfg_second_trigger_is_factor_i,
    input  logic [TAG_W-1:0]         cfg_wait_store_tag_i,
    input  logic [PE_W-1:0]          cfg_dma_pe_i,
    input  logic [AXI_ADDR_W-1:0]    cfg_dram_addr_i,
    input  logic [SPM_ADDR_W-1:0]    cfg_spm_addr_i,
    input  logic [15:0]              cfg_length_words_i,
    input  logic [TAG_W-1:0]         cfg_dma_tag_i,

    input  logic                     start_i,
    input  logic                     region_quiescent_i,
    output logic                     busy_o,
    output logic                     done_o,
    output logic                     error_o,
    output logic [15:0]              configured_count_o,
    output logic [15:0]              issued_count_o,
    output logic [15:0]              completed_count_o,

    input  logic [NUM_PE-1:0]                    node_commit_valid_i,
    input  logic [NUM_PE-1:0][NODE_ID_W-1:0]     node_commit_id_i,
    input  logic [NUM_PE-1:0]                    node_commit_is_factor_i,
    input  logic [NUM_PE-1:0]                    node_commit_final_i,
    input  logic [NUM_PE-1:0]                    node_commit_writes_idle_i,

    output logic                     dma_desc_valid_o,
    input  logic                     dma_desc_ready_i,
    output logic                     dma_desc_direction_o,
    output logic [PE_W-1:0]          dma_desc_pe_id_o,
    output logic [AXI_ADDR_W-1:0]    dma_desc_dram_addr_o,
    output logic [SPM_ADDR_W-1:0]    dma_desc_spm_addr_o,
    output logic [15:0]              dma_desc_length_words_o,
    output logic [TAG_W-1:0]         dma_desc_tag_o,
    input  logic                     dma_done_valid_i,
    input  logic [TAG_W-1:0]         dma_done_tag_i,
    input  logic [PE_W-1:0]          dma_done_pe_id_i,
    input  logic                     dma_error_i
);

  localparam logic [1:0] TRIGGER_IMMEDIATE  = 2'd0;
  localparam logic [1:0] TRIGGER_NODE       = 2'd1;
  localparam logic [1:0] TRIGGER_FACTOR_PHASE = 2'd2;
  localparam logic [1:0] TRIGGER_REGION     = 2'd3;
  localparam int COUNT_W = $clog2(MAX_DESC + 1);

  logic is_store_mem [MAX_DESC];
  logic [1:0] trigger_mem [MAX_DESC];
  logic [PE_W-1:0] trigger_pe_mem [MAX_DESC];
  logic [NODE_ID_W-1:0] trigger_node_mem [MAX_DESC];
  logic trigger_is_factor_mem [MAX_DESC];
  logic second_valid_mem [MAX_DESC];
  logic [PE_W-1:0] second_pe_mem [MAX_DESC];
  logic [NODE_ID_W-1:0] second_node_mem [MAX_DESC];
  logic second_is_factor_mem [MAX_DESC];
  logic [TAG_W-1:0] wait_tag_mem [MAX_DESC];
  logic [PE_W-1:0] dma_pe_mem [MAX_DESC];
  logic [AXI_ADDR_W-1:0] dram_mem [MAX_DESC];
  logic [SPM_ADDR_W-1:0] spm_mem [MAX_DESC];
  logic [15:0] length_mem [MAX_DESC];
  logic [TAG_W-1:0] dma_tag_mem [MAX_DESC];
  logic [MAX_DESC-1:0] first_seen_r;
  logic [MAX_DESC-1:0] second_seen_r;
  logic [MAX_DESC-1:0] completed_r;
  logic [(1 << TAG_W)-1:0] store_tag_done_r;
  logic [NUM_PE-1:0][NODE_ID_W-1:0] factor_commit_count_r;

  logic [COUNT_W-1:0] desc_count_r;
  logic [COUNT_W-1:0] store_count_r;
  logic [COUNT_W-1:0] completed_store_count_r;
  logic [COUNT_W-1:0] completed_count_r;
  logic [15:0] issued_count_r;
  logic [DESC_IDX_W-1:0] scan_idx_r;
  logic [DESC_IDX_W-1:0] active_idx_r;
  logic active_r;
  logic running_r;
  logic done_r;
  logic error_r;

  wire cfg_fire = cfg_valid_i && cfg_ready_o;
  wire scan_in_range = running_r && (COUNT_W'(scan_idx_r) < desc_count_r);
  wire stores_complete = completed_store_count_r == store_count_r;
  wire trigger_pe_writes_idle =
      node_commit_writes_idle_i[trigger_pe_mem[scan_idx_r]];
  wire trigger_ready = (trigger_mem[scan_idx_r] == TRIGGER_IMMEDIATE)
                     || ((trigger_mem[scan_idx_r] == TRIGGER_NODE)
                         && first_seen_r[scan_idx_r]
                         && (!second_valid_mem[scan_idx_r] || second_seen_r[scan_idx_r])
                         && trigger_pe_writes_idle)
                     || ((trigger_mem[scan_idx_r] == TRIGGER_FACTOR_PHASE)
                         && (factor_commit_count_r[trigger_pe_mem[scan_idx_r]]
                             >= trigger_node_mem[scan_idx_r])
                         && trigger_pe_writes_idle)
                     || ((trigger_mem[scan_idx_r] == TRIGGER_REGION)
                         && region_quiescent_i
                         && (is_store_mem[scan_idx_r] || stores_complete));
  wire scan_ready = scan_in_range && !completed_r[scan_idx_r] && trigger_ready;
  wire dma_fire = dma_desc_valid_o && dma_desc_ready_i;
  wire dma_done_match = dma_done_valid_i
                      && (dma_done_tag_i == dma_tag_mem[active_idx_r])
                      && (dma_done_pe_id_i == dma_pe_mem[active_idx_r]);

  assign cfg_ready_o = !running_r && !active_r && (desc_count_r < COUNT_W'(MAX_DESC));
  assign busy_o = running_r || active_r;
  assign done_o = done_r;
  assign error_o = error_r;
  assign configured_count_o = 16'(desc_count_r);
  assign issued_count_o = issued_count_r;
  assign completed_count_o = 16'(completed_count_r);

  assign dma_desc_valid_o = running_r && !active_r && scan_ready;
  assign dma_desc_direction_o = is_store_mem[scan_idx_r];
  assign dma_desc_pe_id_o = dma_pe_mem[scan_idx_r];
  assign dma_desc_dram_addr_o = dram_mem[scan_idx_r];
  assign dma_desc_spm_addr_o = spm_mem[scan_idx_r];
  assign dma_desc_length_words_o = length_mem[scan_idx_r];
  assign dma_desc_tag_o = dma_tag_mem[scan_idx_r];

  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      desc_count_r <= '0;
      store_count_r <= '0;
      completed_store_count_r <= '0;
      completed_count_r <= '0;
      issued_count_r <= '0;
      scan_idx_r <= '0;
      active_idx_r <= '0;
      active_r <= 1'b0;
      running_r <= 1'b0;
      done_r <= 1'b0;
      error_r <= 1'b0;
      store_tag_done_r <= '0;
      factor_commit_count_r <= '0;
      first_seen_r <= '0;
      second_seen_r <= '0;
      completed_r <= '0;
    end else if (clear_i) begin
      desc_count_r <= '0;
      store_count_r <= '0;
      completed_store_count_r <= '0;
      completed_count_r <= '0;
      issued_count_r <= '0;
      scan_idx_r <= '0;
      active_idx_r <= '0;
      active_r <= 1'b0;
      running_r <= 1'b0;
      done_r <= 1'b0;
      error_r <= 1'b0;
      store_tag_done_r <= '0;
      factor_commit_count_r <= '0;
      first_seen_r <= '0;
      second_seen_r <= '0;
      completed_r <= '0;
    end else begin
      done_r <= 1'b0;

      if (cfg_fire) begin
        is_store_mem[DESC_IDX_W'(desc_count_r)] <= cfg_is_store_i;
        trigger_mem[DESC_IDX_W'(desc_count_r)] <= cfg_trigger_i;
        trigger_pe_mem[DESC_IDX_W'(desc_count_r)] <= cfg_trigger_pe_i;
        trigger_node_mem[DESC_IDX_W'(desc_count_r)] <= cfg_trigger_node_i;
        trigger_is_factor_mem[DESC_IDX_W'(desc_count_r)] <= cfg_trigger_is_factor_i;
        second_valid_mem[DESC_IDX_W'(desc_count_r)] <= cfg_second_node_valid_i;
        second_pe_mem[DESC_IDX_W'(desc_count_r)] <= cfg_second_trigger_pe_i;
        second_node_mem[DESC_IDX_W'(desc_count_r)] <= cfg_second_trigger_node_i;
        second_is_factor_mem[DESC_IDX_W'(desc_count_r)] <= cfg_second_trigger_is_factor_i;
        wait_tag_mem[DESC_IDX_W'(desc_count_r)] <= cfg_wait_store_tag_i;
        dma_pe_mem[DESC_IDX_W'(desc_count_r)] <= cfg_dma_pe_i;
        dram_mem[DESC_IDX_W'(desc_count_r)] <= cfg_dram_addr_i;
        spm_mem[DESC_IDX_W'(desc_count_r)] <= cfg_spm_addr_i;
        length_mem[DESC_IDX_W'(desc_count_r)] <= cfg_length_words_i;
        dma_tag_mem[DESC_IDX_W'(desc_count_r)] <= cfg_dma_tag_i;
        desc_count_r <= desc_count_r + COUNT_W'(1);
        if (cfg_is_store_i) store_count_r <= store_count_r + COUNT_W'(1);
      end

      if (start_i && !running_r && !active_r) begin
        running_r <= 1'b1;
        completed_store_count_r <= '0;
        completed_count_r <= '0;
        issued_count_r <= '0;
        scan_idx_r <= '0;
        error_r <= 1'b0;
        store_tag_done_r <= '0;
        factor_commit_count_r <= '0;
        first_seen_r <= '0;
        second_seen_r <= '0;
        completed_r <= '0;
      end

      if (running_r) begin
        for (int pe = 0; pe < NUM_PE; pe++) begin
          if (node_commit_valid_i[pe] && node_commit_final_i[pe]
              && node_commit_is_factor_i[pe]
              && (factor_commit_count_r[pe] != {NODE_ID_W{1'b1}})) begin
            factor_commit_count_r[pe] <= factor_commit_count_r[pe] + NODE_ID_W'(1);
          end
        end
        for (int idx = 0; idx < MAX_DESC; idx++) begin
          if ((COUNT_W'(idx) < desc_count_r) && (trigger_mem[idx] == TRIGGER_NODE)) begin
            for (int pe = 0; pe < NUM_PE; pe++) begin
              if (node_commit_valid_i[pe] && node_commit_final_i[pe]
                  && (PE_W'(pe) == trigger_pe_mem[idx])
                  && (node_commit_id_i[pe] == trigger_node_mem[idx])
                  && (node_commit_is_factor_i[pe] == trigger_is_factor_mem[idx])) begin
                first_seen_r[idx] <= 1'b1;
              end
              if (node_commit_valid_i[pe] && node_commit_final_i[pe]
                  && second_valid_mem[idx] && (PE_W'(pe) == second_pe_mem[idx])
                  && (node_commit_id_i[pe] == second_node_mem[idx])
                  && (node_commit_is_factor_i[pe] == second_is_factor_mem[idx])) begin
                second_seen_r[idx] <= 1'b1;
              end
            end
          end
        end

        if (!active_r) begin
          if (desc_count_r == '0 || completed_count_r == desc_count_r) begin
            running_r <= 1'b0;
            done_r <= 1'b1;
          end else if (dma_fire) begin
            active_r <= 1'b1;
            active_idx_r <= scan_idx_r;
            issued_count_r <= issued_count_r + 16'd1;
          end else begin
            scan_idx_r <= (COUNT_W'(scan_idx_r) + COUNT_W'(1) >= desc_count_r)
                        ? '0 : scan_idx_r + DESC_IDX_W'(1);
          end
        end else if (dma_done_valid_i) begin
          if (!dma_done_match || dma_error_i) begin
            error_r <= 1'b1;
          end
          completed_r[active_idx_r] <= 1'b1;
          completed_count_r <= completed_count_r + COUNT_W'(1);
          if (is_store_mem[active_idx_r]) begin
            store_tag_done_r[dma_tag_mem[active_idx_r]] <= 1'b1;
            completed_store_count_r <= completed_store_count_r + COUNT_W'(1);
          end
          active_r <= 1'b0;
          scan_idx_r <= (COUNT_W'(active_idx_r) + COUNT_W'(1) >= desc_count_r)
                      ? '0 : active_idx_r + DESC_IDX_W'(1);
        end
      end
    end
  end

endmodule
