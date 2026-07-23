`include "bsg_manycore_defines.svh"

// Simulation system-integration wrapper for image-preloaded BA regions. This
// wrapper intentionally exposes only the region/bitmap control plane; factor
// commands, remote pulls, and completion notifications use the PE's normal
// scheduler and NoC paths.
module ba_mesh_4x4_region_top #(
    parameter int PHYSICAL_FMA_LANES_P = 9
) (
    input  logic clk
  , input  logic rst_n
  , input  logic        bitmap_wr_valid_i
  , output logic        bitmap_wr_ready_o
  , input  logic [3:0]  bitmap_target_pe_i
  , input  logic        bitmap_is_factor_i
  , input  logic        bitmap_next_i
  , input  logic [7:0]  bitmap_chunk_idx_i
  , input  logic [63:0] bitmap_data_i
  , input  logic [63:0] bitmap_mask_i
  , input  logic [15:0] region_start_i
  , input  logic [15:0] region_clear_i
  , input  logic [7:0]  region_k_local_i
  , output logic [15:0] region_active_o
  , output logic [15:0] region_factor_done_o
  , output logic [15:0] region_variable_done_o
  , output logic [15:0] region_done_o
  , output logic [15:0] region_quiescent_o
  // Host programs next-Region loads and store mappings; RTL owns issue timing.
  , input  logic        transition_enable_i
  , input  logic [3:0]  transition_clear_i
  , input  logic [3:0]  transition_start_i
  , input  logic        transition_cfg_valid_i
  , output logic        transition_cfg_ready_o
  , input  logic [1:0]  transition_cfg_tile_i
  , input  logic        transition_cfg_is_store_i
  , input  logic [1:0]  transition_cfg_trigger_i
  , input  logic [1:0]  transition_cfg_trigger_pe_i
  , input  logic [gbp_pkg::NODE_ID_W-1:0] transition_cfg_trigger_node_i
  , input  logic        transition_cfg_trigger_is_factor_i
  , input  logic        transition_cfg_second_node_valid_i
  , input  logic [1:0]  transition_cfg_second_trigger_pe_i
  , input  logic [gbp_pkg::NODE_ID_W-1:0] transition_cfg_second_trigger_node_i
  , input  logic        transition_cfg_second_trigger_is_factor_i
  , input  logic [7:0]  transition_cfg_wait_store_tag_i
  , input  logic [1:0]  transition_cfg_dma_pe_i
  , input  logic [31:0] transition_cfg_dram_addr_i
  , input  logic [gbp_pkg::SPM_ADDR_W-1:0] transition_cfg_spm_addr_i
  , input  logic [15:0] transition_cfg_length_words_i
  , input  logic [7:0]  transition_cfg_dma_tag_i
  , output logic [3:0]  transition_busy_o
  , output logic [3:0]  transition_done_o
  , output logic [3:0]  transition_error_o
  , output logic [3:0][15:0] transition_configured_count_o
  , output logic [3:0][15:0] transition_issued_count_o
  , output logic [3:0][15:0] transition_completed_count_o
  , output logic [15:0] tx_fetch_req_active_o
  , output logic [15:0] tx_fetch_resp_active_o
  // One existing shared DMA per 2x2 PE tile. Descriptor PE IDs are tile-local.
  , input  logic        dma_desc_valid_i [3:0]
  , output logic        dma_desc_ready_o [3:0]
  , input  logic        dma_desc_direction_i [3:0]
  , input  logic [1:0]  dma_desc_pe_id_i [3:0]
  , input  logic [31:0] dma_desc_dram_addr_i [3:0]
  , input  logic [gbp_pkg::SPM_ADDR_W-1:0] dma_desc_spm_addr_i [3:0]
  , input  logic [15:0] dma_desc_length_words_i [3:0]
  , input  logic [7:0]  dma_desc_tag_i [3:0]
  , output logic        dma_busy_o [3:0]
  , output logic        dma_done_valid_o [3:0]
  , output logic [7:0]  dma_done_tag_o [3:0]
  , output logic [1:0]  dma_done_pe_id_o [3:0]
  , output logic        dma_error_o [3:0]
  , output logic [31:0] dma_axi_araddr_o [3:0]
  , output logic [7:0]  dma_axi_arlen_o [3:0]
  , output logic [2:0]  dma_axi_arsize_o [3:0]
  , output logic        dma_axi_arvalid_o [3:0]
  , input  logic        dma_axi_arready_i [3:0]
  , input  logic [63:0] dma_axi_rdata_i [3:0]
  , input  logic        dma_axi_rvalid_i [3:0]
  , output logic        dma_axi_rready_o [3:0]
  , input  logic        dma_axi_rlast_i [3:0]
  , output logic [31:0] dma_axi_awaddr_o [3:0]
  , output logic [7:0]  dma_axi_awlen_o [3:0]
  , output logic [2:0]  dma_axi_awsize_o [3:0]
  , output logic        dma_axi_awvalid_o [3:0]
  , input  logic        dma_axi_awready_i [3:0]
  , output logic [63:0] dma_axi_wdata_o [3:0]
  , output logic [7:0]  dma_axi_wstrb_o [3:0]
  , output logic        dma_axi_wlast_o [3:0]
  , output logic        dma_axi_wvalid_o [3:0]
  , input  logic        dma_axi_wready_i [3:0]
  , input  logic        dma_axi_bvalid_i [3:0]
  , output logic        dma_axi_bready_o [3:0]
  // Targeted observability for the two response sources that remain active
  // after region progress stops.  These ports are simulation-wrapper only.
  , output logic        debug_pe0_tx_valid_o
  , output logic        debug_pe0_tx_credit_o
  , output logic [2:0]  debug_pe0_tx_dst_x_o
  , output logic [2:0]  debug_pe0_tx_dst_y_o
  , output logic [15:0] debug_pe0_tx_addr_o
  , output logic        debug_pe11_tx_valid_o
  , output logic        debug_pe11_tx_credit_o
  , output logic [2:0]  debug_pe11_tx_dst_x_o
  , output logic [2:0]  debug_pe11_tx_dst_y_o
  , output logic [15:0] debug_pe11_tx_addr_o
  , output logic [63:0] debug_router_fwd_valid_o
  , output logic [63:0] debug_router_fwd_credit_o
  , output logic [63:0] debug_router_rev_valid_o
  , output logic [63:0] debug_router_rev_credit_o
);

  import bsg_manycore_pkg::*;
  import bsg_noc_pkg::*;
  import gbp_pkg::*;

  localparam int MESH_X = 4;
  localparam int MESH_Y = 4;
  localparam int NUM_PE = MESH_X * MESH_Y;
  localparam int NUM_DMA_TILE = 4;
  localparam int PE_PER_DMA_TILE = 4;
  localparam int x_cord_width_p = gbp_pkg::X_CORD_W;
  localparam int y_cord_width_p = gbp_pkg::Y_CORD_W;
  localparam int data_width_p = 32;
  localparam int addr_width_p = 16;
  localparam int dmem_size_p = 1024;
  localparam int pod_x_cord_width_p = 1;
  localparam int pod_y_cord_width_p = 1;
  localparam int fwd_fifo_els_p = 4;
  localparam int rev_fifo_els_p = 4;
  localparam int barrier_dirs_p = 4;
  localparam int barrier_lg_dirs_lp = $clog2(barrier_dirs_p + 1);
  localparam int x_subcord_width_lp = $clog2(MESH_X);
  localparam int y_subcord_width_lp = $clog2(MESH_Y);

  `declare_bsg_manycore_link_sif_s(addr_width_p, data_width_p, x_cord_width_p, y_cord_width_p);

  logic reset_i;
  assign reset_i = ~rst_n;

  bsg_manycore_link_sif_s [MESH_Y-1:0][MESH_X-1:0] pe_link_li, pe_link_lo;
  bsg_manycore_link_sif_s [MESH_Y-1:0][MESH_X-1:0][3:0] router_link_li, router_link_lo;
  logic [MESH_Y-1:0][MESH_X-1:0] pe_barrier_data_i, pe_barrier_data_o;
  logic [MESH_Y-1:0][MESH_X-1:0][barrier_dirs_p-1:0] pe_barrier_src_r_o;
  logic [MESH_Y-1:0][MESH_X-1:0][barrier_lg_dirs_lp-1:0] pe_barrier_dest_r_o;

  logic [NUM_PE-1:0] bitmap_wr_valid;
  logic [NUM_PE-1:0] bitmap_wr_ready;
  logic [NUM_PE-1:0] pe_tx_fetch_req_active;
  logic [NUM_PE-1:0] pe_tx_fetch_resp_active;
  logic [NUM_PE-1:0] pe_done_valid;
  logic [NUM_PE-1:0][gbp_pkg::NODE_ID_W-1:0] pe_done_node_id;
  logic [NUM_PE-1:0] pe_done_is_factor;
  logic [NUM_PE-1:0] pe_spm_writes_idle;
  logic [NUM_PE-1:0] pe_region_final_round;
  logic [NUM_PE-1:0] pe_final_round_seen_r;
  logic [NUM_DMA_TILE-1:0][PE_PER_DMA_TILE-1:0] dma_spm_rd_valid;
  logic [NUM_DMA_TILE-1:0][PE_PER_DMA_TILE-1:0] dma_spm_rd_ready;
  logic [NUM_DMA_TILE-1:0][PE_PER_DMA_TILE-1:0][gbp_pkg::SPM_ADDR_W-1:0] dma_spm_rd_addr;
  logic [NUM_DMA_TILE-1:0][PE_PER_DMA_TILE-1:0][63:0] dma_spm_rd_data;
  logic [NUM_DMA_TILE-1:0][PE_PER_DMA_TILE-1:0] dma_spm_wr_valid;
  logic [NUM_DMA_TILE-1:0][PE_PER_DMA_TILE-1:0] dma_spm_wr_ready;
  logic [NUM_DMA_TILE-1:0][PE_PER_DMA_TILE-1:0][gbp_pkg::SPM_ADDR_W-1:0] dma_spm_wr_addr;
  logic [NUM_DMA_TILE-1:0][PE_PER_DMA_TILE-1:0][63:0] dma_spm_wr_data;
  logic [NUM_DMA_TILE-1:0][PE_PER_DMA_TILE-1:0][7:0] dma_spm_wr_wstrb;

  assign pe_barrier_data_i = '0;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      pe_final_round_seen_r <= '0;
    end else begin
      for (int pe = 0; pe < NUM_PE; pe++) begin
        if (region_clear_i[pe]) begin
          pe_final_round_seen_r[pe] <= 1'b0;
        end else if (pe_region_final_round[pe]) begin
          pe_final_round_seen_r[pe] <= 1'b1;
        end
      end
    end
  end

  always_comb begin
    bitmap_wr_valid = '0;
    bitmap_wr_valid[bitmap_target_pe_i] = bitmap_wr_valid_i;
    bitmap_wr_ready_o = bitmap_wr_ready[bitmap_target_pe_i];
  end

  for (genvar r = 0; r < MESH_Y; r++) begin : g_pe_r
    for (genvar c = 0; c < MESH_X; c++) begin : g_pe_c
      localparam int pe_idx = r * MESH_X + c;
      localparam int dma_tile_idx = ((r >> 1) << 1) | (c >> 1);
      localparam int dma_tile_pe_idx = ((r & 1) << 1) | (c & 1);

      gbp_pe #(
        .x_cord_width_p(x_cord_width_p)
        ,.y_cord_width_p(y_cord_width_p)
        ,.data_width_p(data_width_p)
        ,.addr_width_p(addr_width_p)
        ,.dmem_size_p(dmem_size_p)
        ,.debug_p(0)
        ,.num_tiles_x_p(MESH_X)
        ,.num_tiles_y_p(MESH_Y)
        ,.pod_x_cord_width_p(pod_x_cord_width_p)
        ,.pod_y_cord_width_p(pod_y_cord_width_p)
        ,.fwd_fifo_els_p(fwd_fifo_els_p)
        ,.rev_fifo_els_p(rev_fifo_els_p)
        ,.barrier_dirs_p(barrier_dirs_p)
        ,.ipoly_hashing_p(0)
        ,.explicit_start_only_p(1)
        ,.physical_fma_lanes_p(PHYSICAL_FMA_LANES_P)
      ) pe (
        .clk_i(clk)
        ,.reset_i(reset_i)
        ,.link_sif_i(pe_link_li[r][c])
        ,.link_sif_o(pe_link_lo[r][c])
        ,.barrier_data_i(pe_barrier_data_i[r][c])
        ,.barrier_data_o(pe_barrier_data_o[r][c])
        ,.barrier_src_r_o(pe_barrier_src_r_o[r][c])
        ,.barrier_dest_r_o(pe_barrier_dest_r_o[r][c])
        ,.my_x_i(x_subcord_width_lp'(c))
        ,.my_y_i(y_subcord_width_lp'(r))
        ,.pod_x_i(pod_x_cord_width_p'(0))
        ,.pod_y_i(pod_y_cord_width_p'(0))
        ,.sys_start_valid_i(1'b0)
        ,.sys_start_ready_o()
        ,.sys_start_node_id_i('0)
        ,.sys_start_is_factor_i(1'b0)
        ,.sys_range_start_valid_i(1'b0)
        ,.sys_range_start_ready_o()
        ,.sys_range_start_base_node_id_i('0)
        ,.sys_range_start_count_i('0)
        ,.sys_range_start_is_factor_i(1'b0)
        ,.sys_range_seed_busy_o()
        ,.sys_range_seed_done_o()
        ,.sys_bitmap_wr_valid_i(bitmap_wr_valid[pe_idx])
        ,.sys_bitmap_wr_ready_o(bitmap_wr_ready[pe_idx])
        ,.sys_bitmap_wr_is_factor_i(bitmap_is_factor_i)
        ,.sys_bitmap_wr_next_i(bitmap_next_i)
        ,.sys_bitmap_wr_chunk_idx_i(bitmap_chunk_idx_i)
        ,.sys_bitmap_wr_data_i(bitmap_data_i)
        ,.sys_bitmap_wr_mask_i(bitmap_mask_i)
        ,.sys_region_start_i(region_start_i[pe_idx])
        ,.sys_region_clear_i(region_clear_i[pe_idx])
        ,.sys_region_k_local_i(region_k_local_i)
        ,.sys_region_active_o(region_active_o[pe_idx])
        ,.sys_region_factor_done_o(region_factor_done_o[pe_idx])
        ,.sys_region_variable_done_o(region_variable_done_o[pe_idx])
        ,.sys_region_done_o(region_done_o[pe_idx])
        ,.sys_region_quiescent_o(region_quiescent_o[pe_idx])
        ,.sys_region_final_round_o(pe_region_final_round[pe_idx])
        ,.sys_done_valid_o(pe_done_valid[pe_idx])
        ,.sys_done_node_id_o(pe_done_node_id[pe_idx])
        ,.sys_done_is_factor_o(pe_done_is_factor[pe_idx])
        ,.sys_spm_writes_idle_o(pe_spm_writes_idle[pe_idx])
        ,.tx_fetch_req_active_o(pe_tx_fetch_req_active[pe_idx])
        ,.tx_fetch_resp_active_o(pe_tx_fetch_resp_active[pe_idx])
        ,.dma_spm_rd_valid_i(dma_spm_rd_valid[dma_tile_idx][dma_tile_pe_idx])
        ,.dma_spm_rd_ready_o(dma_spm_rd_ready[dma_tile_idx][dma_tile_pe_idx])
        ,.dma_spm_rd_addr_i(dma_spm_rd_addr[dma_tile_idx][dma_tile_pe_idx])
        ,.dma_spm_rd_data_o(dma_spm_rd_data[dma_tile_idx][dma_tile_pe_idx])
        ,.dma_spm_wr_valid_i(dma_spm_wr_valid[dma_tile_idx][dma_tile_pe_idx])
        ,.dma_spm_wr_ready_o(dma_spm_wr_ready[dma_tile_idx][dma_tile_pe_idx])
        ,.dma_spm_wr_addr_i(dma_spm_wr_addr[dma_tile_idx][dma_tile_pe_idx])
        ,.dma_spm_wr_data_i(dma_spm_wr_data[dma_tile_idx][dma_tile_pe_idx])
        ,.dma_spm_wr_wstrb_i(dma_spm_wr_wstrb[dma_tile_idx][dma_tile_pe_idx])
      );

      assign tx_fetch_req_active_o[pe_idx] = pe_tx_fetch_req_active[pe_idx];
      assign tx_fetch_resp_active_o[pe_idx] = pe_tx_fetch_resp_active[pe_idx];

      for (genvar d = 0; d < 4; d++) begin : g_router_link_debug
        localparam int debug_bit = pe_idx * 4 + d;
        assign debug_router_fwd_valid_o[debug_bit] = router_link_lo[r][c][d].fwd.v;
        assign debug_router_fwd_credit_o[debug_bit] = router_link_li[r][c][d].fwd.ready_and_rev;
        assign debug_router_rev_valid_o[debug_bit] = router_link_lo[r][c][d].rev.v;
        assign debug_router_rev_credit_o[debug_bit] = router_link_li[r][c][d].rev.ready_and_rev;
      end

      if (pe_idx == 0 || pe_idx == 11) begin : g_stall_debug
        `declare_bsg_manycore_packet_s(addr_width_p, data_width_p, x_cord_width_p, y_cord_width_p);
        bsg_manycore_packet_s tx_packet;

        assign tx_packet = pe_link_lo[r][c].fwd.data;
        if (pe_idx == 0) begin : g_pe0_debug
          assign debug_pe0_tx_valid_o = pe_link_lo[r][c].fwd.v;
          assign debug_pe0_tx_credit_o = pe_link_li[r][c].fwd.ready_and_rev;
          assign debug_pe0_tx_dst_x_o = tx_packet.x_cord;
          assign debug_pe0_tx_dst_y_o = tx_packet.y_cord;
          assign debug_pe0_tx_addr_o = tx_packet.addr;
        end else begin : g_pe11_debug
          assign debug_pe11_tx_valid_o = pe_link_lo[r][c].fwd.v;
          assign debug_pe11_tx_credit_o = pe_link_li[r][c].fwd.ready_and_rev;
          assign debug_pe11_tx_dst_x_o = tx_packet.x_cord;
          assign debug_pe11_tx_dst_y_o = tx_packet.y_cord;
          assign debug_pe11_tx_addr_o = tx_packet.addr;
        end
      end

      bsg_manycore_mesh_node #(
        .x_cord_width_p(x_cord_width_p)
        ,.y_cord_width_p(y_cord_width_p)
        ,.data_width_p(data_width_p)
        ,.addr_width_p(addr_width_p)
        ,.dims_p(2)
        ,.stub_p(4'b0000)
        ,.repeater_output_p(4'b0000)
        ,.fwd_use_credits_p({5{1'b0}})
        ,.rev_use_credits_p({5{1'b0}})
        ,.fwd_fifo_els_p('{2,2,2,2,2})
        ,.rev_fifo_els_p('{2,2,2,2,2})
        ,.debug_p(0)
      ) router (
        .clk_i(clk)
        ,.reset_i(reset_i)
        ,.links_sif_i(router_link_li[r][c])
        ,.links_sif_o(router_link_lo[r][c])
        ,.proc_link_sif_i(pe_link_lo[r][c])
        ,.proc_link_sif_o(pe_link_li[r][c])
        ,.global_x_i(x_cord_width_p'(c))
        ,.global_y_i(y_cord_width_p'(r))
      );
    end
  end

  logic [NUM_DMA_TILE-1:0] transition_cfg_ready;
  logic [NUM_DMA_TILE-1:0] transition_dma_desc_valid;
  logic [NUM_DMA_TILE-1:0] transition_dma_desc_direction;
  logic [NUM_DMA_TILE-1:0][1:0] transition_dma_desc_pe;
  logic [NUM_DMA_TILE-1:0][31:0] transition_dma_desc_dram;
  logic [NUM_DMA_TILE-1:0][gbp_pkg::SPM_ADDR_W-1:0] transition_dma_desc_spm;
  logic [NUM_DMA_TILE-1:0][15:0] transition_dma_desc_length;
  logic [NUM_DMA_TILE-1:0][7:0] transition_dma_desc_tag;
  logic [NUM_DMA_TILE-1:0][PE_PER_DMA_TILE-1:0] transition_node_valid;
  logic [NUM_DMA_TILE-1:0][PE_PER_DMA_TILE-1:0][gbp_pkg::NODE_ID_W-1:0] transition_node_id;
  logic [NUM_DMA_TILE-1:0][PE_PER_DMA_TILE-1:0] transition_node_is_factor;
  logic [NUM_DMA_TILE-1:0][PE_PER_DMA_TILE-1:0] transition_node_final;

  always_comb begin
    transition_cfg_ready_o = transition_cfg_ready[transition_cfg_tile_i];
    transition_node_valid = '0;
    transition_node_id = '0;
    transition_node_is_factor = '0;
    transition_node_final = '0;
    for (int pe = 0; pe < NUM_PE; pe++) begin
      int tile_idx;
      int local_idx;
      tile_idx = (((pe / MESH_X) >> 1) << 1) | ((pe & (MESH_X - 1)) >> 1);
      local_idx = (((pe / MESH_X) & 1) << 1) | ((pe & (MESH_X - 1)) & 1);
      transition_node_valid[tile_idx][local_idx] = pe_done_valid[pe];
      transition_node_id[tile_idx][local_idx] = pe_done_node_id[pe];
      transition_node_is_factor[tile_idx][local_idx] = pe_done_is_factor[pe];
      transition_node_final[tile_idx][local_idx] = pe_final_round_seen_r[pe];
    end
  end

  for (genvar tile = 0; tile < NUM_DMA_TILE; tile++) begin : g_dma
    region_transition_dma_scheduler #(.MAX_DESC(512)) transition_scheduler (
      .clk_i(clk)
      ,.rst_n_i(rst_n)
      ,.clear_i(transition_clear_i[tile])
      ,.cfg_valid_i(transition_cfg_valid_i && (transition_cfg_tile_i == 2'(tile)))
      ,.cfg_ready_o(transition_cfg_ready[tile])
      ,.cfg_is_store_i(transition_cfg_is_store_i)
      ,.cfg_trigger_i(transition_cfg_trigger_i)
      ,.cfg_trigger_pe_i(transition_cfg_trigger_pe_i)
      ,.cfg_trigger_node_i(transition_cfg_trigger_node_i)
      ,.cfg_trigger_is_factor_i(transition_cfg_trigger_is_factor_i)
      ,.cfg_second_node_valid_i(transition_cfg_second_node_valid_i)
      ,.cfg_second_trigger_pe_i(transition_cfg_second_trigger_pe_i)
      ,.cfg_second_trigger_node_i(transition_cfg_second_trigger_node_i)
      ,.cfg_second_trigger_is_factor_i(transition_cfg_second_trigger_is_factor_i)
      ,.cfg_wait_store_tag_i(transition_cfg_wait_store_tag_i)
      ,.cfg_dma_pe_i(transition_cfg_dma_pe_i)
      ,.cfg_dram_addr_i(transition_cfg_dram_addr_i)
      ,.cfg_spm_addr_i(transition_cfg_spm_addr_i)
      ,.cfg_length_words_i(transition_cfg_length_words_i)
      ,.cfg_dma_tag_i(transition_cfg_dma_tag_i)
      ,.start_i(transition_start_i[tile])
      ,.region_quiescent_i(&region_quiescent_o)
      ,.busy_o(transition_busy_o[tile])
      ,.done_o(transition_done_o[tile])
      ,.error_o(transition_error_o[tile])
      ,.configured_count_o(transition_configured_count_o[tile])
      ,.issued_count_o(transition_issued_count_o[tile])
      ,.completed_count_o(transition_completed_count_o[tile])
      ,.node_commit_valid_i(transition_node_valid[tile])
      ,.node_commit_id_i(transition_node_id[tile])
      ,.node_commit_is_factor_i(transition_node_is_factor[tile])
      ,.node_commit_final_i(transition_node_final[tile])
      ,.node_commit_writes_idle_i(
          pe_spm_writes_idle[tile*PE_PER_DMA_TILE +: PE_PER_DMA_TILE])
      ,.dma_desc_valid_o(transition_dma_desc_valid[tile])
      ,.dma_desc_ready_i(dma_desc_ready_o[tile])
      ,.dma_desc_direction_o(transition_dma_desc_direction[tile])
      ,.dma_desc_pe_id_o(transition_dma_desc_pe[tile])
      ,.dma_desc_dram_addr_o(transition_dma_desc_dram[tile])
      ,.dma_desc_spm_addr_o(transition_dma_desc_spm[tile])
      ,.dma_desc_length_words_o(transition_dma_desc_length[tile])
      ,.dma_desc_tag_o(transition_dma_desc_tag[tile])
      ,.dma_done_valid_i(dma_done_valid_o[tile])
      ,.dma_done_tag_i(dma_done_tag_o[tile])
      ,.dma_done_pe_id_i(dma_done_pe_id_o[tile])
      ,.dma_error_i(dma_error_o[tile])
    );

    dma_engine #(
      .NUM_PE(PE_PER_DMA_TILE)
      ,.SPM_ADDR_W(gbp_pkg::SPM_ADDR_W)
      ,.AXI_ADDR_W(32)
      ,.AXI_DATA_W(64)
      ,.TAG_W(8)
    ) dma (
      .clk_i(clk)
      ,.rst_n_i(rst_n)
      ,.desc_valid_i(transition_enable_i ? transition_dma_desc_valid[tile] : dma_desc_valid_i[tile])
      ,.desc_ready_o(dma_desc_ready_o[tile])
      ,.desc_direction_i(transition_enable_i ? transition_dma_desc_direction[tile] : dma_desc_direction_i[tile])
      ,.desc_pe_id_i(transition_enable_i ? transition_dma_desc_pe[tile] : dma_desc_pe_id_i[tile])
      ,.desc_dram_addr_i(transition_enable_i ? transition_dma_desc_dram[tile] : dma_desc_dram_addr_i[tile])
      ,.desc_spm_addr_i(transition_enable_i ? transition_dma_desc_spm[tile] : dma_desc_spm_addr_i[tile])
      ,.desc_length_words_i(transition_enable_i ? transition_dma_desc_length[tile] : dma_desc_length_words_i[tile])
      ,.desc_tag_i(transition_enable_i ? transition_dma_desc_tag[tile] : dma_desc_tag_i[tile])
      ,.busy_o(dma_busy_o[tile])
      ,.done_valid_o(dma_done_valid_o[tile])
      ,.done_tag_o(dma_done_tag_o[tile])
      ,.done_pe_id_o(dma_done_pe_id_o[tile])
      ,.error_o(dma_error_o[tile])
      ,.axi_araddr_o(dma_axi_araddr_o[tile])
      ,.axi_arlen_o(dma_axi_arlen_o[tile])
      ,.axi_arsize_o(dma_axi_arsize_o[tile])
      ,.axi_arvalid_o(dma_axi_arvalid_o[tile])
      ,.axi_arready_i(dma_axi_arready_i[tile])
      ,.axi_rdata_i(dma_axi_rdata_i[tile])
      ,.axi_rvalid_i(dma_axi_rvalid_i[tile])
      ,.axi_rready_o(dma_axi_rready_o[tile])
      ,.axi_rlast_i(dma_axi_rlast_i[tile])
      ,.axi_awaddr_o(dma_axi_awaddr_o[tile])
      ,.axi_awlen_o(dma_axi_awlen_o[tile])
      ,.axi_awsize_o(dma_axi_awsize_o[tile])
      ,.axi_awvalid_o(dma_axi_awvalid_o[tile])
      ,.axi_awready_i(dma_axi_awready_i[tile])
      ,.axi_wdata_o(dma_axi_wdata_o[tile])
      ,.axi_wstrb_o(dma_axi_wstrb_o[tile])
      ,.axi_wlast_o(dma_axi_wlast_o[tile])
      ,.axi_wvalid_o(dma_axi_wvalid_o[tile])
      ,.axi_wready_i(dma_axi_wready_i[tile])
      ,.axi_bvalid_i(dma_axi_bvalid_i[tile])
      ,.axi_bready_o(dma_axi_bready_o[tile])
      ,.spm_rd_valid_o(dma_spm_rd_valid[tile])
      ,.spm_rd_ready_i(dma_spm_rd_ready[tile])
      ,.spm_rd_addr_o(dma_spm_rd_addr[tile])
      ,.spm_rd_data_i(dma_spm_rd_data[tile])
      ,.spm_wr_valid_o(dma_spm_wr_valid[tile])
      ,.spm_wr_ready_i(dma_spm_wr_ready[tile])
      ,.spm_wr_addr_o(dma_spm_wr_addr[tile])
      ,.spm_wr_data_o(dma_spm_wr_data[tile])
      ,.spm_wr_wstrb_o(dma_spm_wr_wstrb[tile])
    );
  end

  for (genvar r = 0; r < MESH_Y; r++) begin : g_hlinks
    for (genvar c = 0; c < MESH_X; c++) begin : g_hlink_col
      if (c == 0) begin : g_west_edge
        bsg_manycore_link_sif_tieoff #(
          .addr_width_p(addr_width_p), .data_width_p(data_width_p),
          .x_cord_width_p(x_cord_width_p), .y_cord_width_p(y_cord_width_p)
        ) tie (
          .clk_i(clk), .reset_i(reset_i),
          .link_sif_i(router_link_lo[r][c][0]), .link_sif_o(router_link_li[r][c][0])
        );
      end else begin : g_west_link
        assign router_link_li[r][c][0] = router_link_lo[r][c-1][1];
      end
      if (c == MESH_X-1) begin : g_east_edge
        bsg_manycore_link_sif_tieoff #(
          .addr_width_p(addr_width_p), .data_width_p(data_width_p),
          .x_cord_width_p(x_cord_width_p), .y_cord_width_p(y_cord_width_p)
        ) tie (
          .clk_i(clk), .reset_i(reset_i),
          .link_sif_i(router_link_lo[r][c][1]), .link_sif_o(router_link_li[r][c][1])
        );
      end else begin : g_east_link
        assign router_link_li[r][c][1] = router_link_lo[r][c+1][0];
      end
    end
  end

  for (genvar r = 0; r < MESH_Y; r++) begin : g_vlinks
    for (genvar c = 0; c < MESH_X; c++) begin : g_vlink_col
      if (r == 0) begin : g_north_edge
        bsg_manycore_link_sif_tieoff #(
          .addr_width_p(addr_width_p), .data_width_p(data_width_p),
          .x_cord_width_p(x_cord_width_p), .y_cord_width_p(y_cord_width_p)
        ) tie (
          .clk_i(clk), .reset_i(reset_i),
          .link_sif_i(router_link_lo[r][c][2]), .link_sif_o(router_link_li[r][c][2])
        );
      end else begin : g_north_link
        assign router_link_li[r][c][2] = router_link_lo[r-1][c][3];
      end
      if (r == MESH_Y-1) begin : g_south_edge
        bsg_manycore_link_sif_tieoff #(
          .addr_width_p(addr_width_p), .data_width_p(data_width_p),
          .x_cord_width_p(x_cord_width_p), .y_cord_width_p(y_cord_width_p)
        ) tie (
          .clk_i(clk), .reset_i(reset_i),
          .link_sif_i(router_link_lo[r][c][3]), .link_sif_o(router_link_li[r][c][3])
        );
      end else begin : g_south_link
        assign router_link_li[r][c][3] = router_link_lo[r+1][c][2];
      end
    end
  end

endmodule
