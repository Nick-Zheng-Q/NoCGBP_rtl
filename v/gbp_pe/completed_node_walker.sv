// Streams completion notifications by rereading the completed node's adjacency.
// The FIFO stores only completion metadata; it never stores a degree-sized
// neighbor snapshot.
module completed_node_walker
  import gbp_pkg::*;
#(
    parameter int NODE_ID_W = gbp_pkg::NODE_ID_W,
    parameter int SPM_ADDR_W = gbp_pkg::SPM_ADDR_W,
    parameter int BEAT_BITS = gbp_pkg::BEAT_BITS,
    parameter int X_CORD_W = gbp_pkg::X_CORD_W,
    parameter int Y_CORD_W = gbp_pkg::Y_CORD_W,
    parameter int GENERATION_W = 8,
    parameter int FIFO_DEPTH = 16
) (
    input  logic clk_i,
    input  logic rst_n_i,

    input  logic done_valid_i,
    output logic done_ready_o,
    input  logic [NODE_ID_W-1:0] done_node_id_i,
    input  logic done_is_factor_i,
    input  logic [GENERATION_W-1:0] done_generation_i,

    // Coordinates of this PE.  Local neighbors are sent to the scheduler
    // directly; only remote neighbors consume a NoC injection slot.
    input  logic [X_CORD_W-1:0] my_x_i,
    input  logic [Y_CORD_W-1:0] my_y_i,

    output logic spm_rd_valid_o,
    input  logic spm_rd_ready_i,
    output logic [SPM_ADDR_W-1:0] spm_rd_addr_o,
    input  logic [BEAT_BITS-1:0] spm_rd_data_i,

    output logic notif_valid_o,
    input  logic notif_ready_i,
    output logic [NODE_ID_W-1:0] notif_source_node_id_o,
    output logic notif_source_is_factor_o,
    output logic [GENERATION_W-1:0] notif_generation_o,
    output logic [NODE_ID_W-1:0] notif_target_node_id_o,
    output logic [X_CORD_W-1:0] notif_target_x_o,
    output logic [Y_CORD_W-1:0] notif_target_y_o,
    output logic [NODE_ADJ_COUNT_W-1:0] notif_edge_idx_o,
    output logic                 notif_target_is_local_o,

    // One-cycle pulse once one completed node has had every adjacency
    // notification accepted.  This is the scheduler's true writeback commit.
    output logic                 drain_done_o,
    output logic [NODE_ID_W-1:0] drain_node_id_o,
    output logic                 drain_is_factor_o,
    output logic idle_o,
    output logic [$clog2(FIFO_DEPTH + 1)-1:0] fifo_count_o
);

  localparam int FIFO_PTR_W = $clog2(FIFO_DEPTH);
  typedef struct packed {
    logic [NODE_ID_W-1:0] node_id;
    logic                 is_factor;
    logic [GENERATION_W-1:0] generation;
  } completion_t;
  typedef enum logic [2:0] {
    ST_IDLE,
    ST_RD_HEADER,
    ST_PARSE_HEADER,
    ST_RD_ADJ,
    ST_OUTPUT
  } state_e;

  completion_t fifo_r [FIFO_DEPTH];
  completion_t active_r;
  logic [FIFO_PTR_W-1:0] head_r;
  logic [FIFO_PTR_W-1:0] tail_r;
  logic [$clog2(FIFO_DEPTH + 1)-1:0] count_r;
  state_e state_r;
  logic spm_rd_valid_r;
  logic [SPM_ADDR_W-1:0] spm_rd_addr_r;
  logic [SPM_ADDR_W-1:0] adj_base_r;
  logic [NODE_ADJ_COUNT_W-1:0] adj_count_r;
  logic [NODE_ADJ_COUNT_W-1:0] adj_idx_r;
  logic [NODE_ID_W-1:0] target_node_r;
  logic [X_CORD_W-1:0] target_x_r;
  logic [Y_CORD_W-1:0] target_y_r;
  logic drain_done_r;

  wire push_w = done_valid_i && done_ready_o;
  wire pop_w = (state_r == ST_IDLE) && (count_r != '0);

  assign done_ready_o = (count_r < FIFO_DEPTH);
  assign spm_rd_valid_o = spm_rd_valid_r;
  assign spm_rd_addr_o = spm_rd_addr_r;
  assign notif_valid_o = (state_r == ST_OUTPUT);
  assign notif_source_node_id_o = active_r.node_id;
  assign notif_source_is_factor_o = active_r.is_factor;
  assign notif_generation_o = active_r.generation;
  assign notif_target_node_id_o = target_node_r;
  assign notif_target_x_o = target_x_r;
  assign notif_target_y_o = target_y_r;
  assign notif_edge_idx_o = adj_idx_r;
  assign notif_target_is_local_o = (target_x_r == my_x_i) && (target_y_r == my_y_i);
  assign drain_done_o = drain_done_r;
  assign drain_node_id_o = active_r.node_id;
  assign drain_is_factor_o = active_r.is_factor;
  assign idle_o = (state_r == ST_IDLE) && (count_r == '0) && !spm_rd_valid_r;
  assign fifo_count_o = count_r;

  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      head_r <= '0;
      tail_r <= '0;
      count_r <= '0;
      state_r <= ST_IDLE;
      active_r <= '0;
      spm_rd_valid_r <= 1'b0;
      spm_rd_addr_r <= '0;
      adj_base_r <= '0;
      adj_count_r <= '0;
      adj_idx_r <= '0;
      target_node_r <= '0;
      target_x_r <= '0;
      target_y_r <= '0;
      drain_done_r <= 1'b0;
    end else begin
      drain_done_r <= 1'b0;
      case ({push_w, pop_w})
        2'b10: count_r <= count_r + 1'b1;
        2'b01: count_r <= count_r - 1'b1;
        default: count_r <= count_r;
      endcase
      if (push_w) begin
        fifo_r[tail_r].node_id <= done_node_id_i;
        fifo_r[tail_r].is_factor <= done_is_factor_i;
        fifo_r[tail_r].generation <= done_generation_i;
        tail_r <= tail_r + 1'b1;
      end
      if (pop_w) begin
        active_r <= fifo_r[head_r];
        head_r <= head_r + 1'b1;
      end

      unique case (state_r)
        ST_IDLE: begin
          if (pop_w) begin
            spm_rd_addr_r <= SPM_ADDR_W'(fifo_r[head_r].node_id) << 1;
            spm_rd_valid_r <= 1'b1;
            state_r <= ST_RD_HEADER;
          end
        end
        ST_RD_HEADER: begin
          if (spm_rd_ready_i) begin
            spm_rd_valid_r <= 1'b0;
            adj_count_r <= node_header_adj_count(spm_rd_data_i);
            adj_base_r <= spm_rd_data_i[HDR_ADJ_BASE_LSB +: SPM_ADDR_W];
            state_r <= ST_PARSE_HEADER;
          end
        end
        ST_PARSE_HEADER: begin
          if (adj_count_r == '0) begin
            drain_done_r <= 1'b1;
            state_r <= ST_IDLE;
          end else begin
            adj_idx_r <= '0;
            spm_rd_addr_r <= adj_base_r;
            spm_rd_valid_r <= 1'b1;
            state_r <= ST_RD_ADJ;
          end
        end
        ST_RD_ADJ: begin
          if (spm_rd_ready_i) begin
            spm_rd_valid_r <= 1'b0;
            target_node_r <= spm_rd_data_i[NODE_ID_W-1:0];
            target_x_r <= spm_rd_data_i[NODE_ID_W +: X_CORD_W];
            target_y_r <= spm_rd_data_i[NODE_ID_W + X_CORD_W +: Y_CORD_W];
            state_r <= ST_OUTPUT;
          end
        end
        ST_OUTPUT: begin
          if (notif_ready_i) begin
            if (adj_idx_r == adj_count_r - 1'b1) begin
              drain_done_r <= 1'b1;
              state_r <= ST_IDLE;
            end else begin
              adj_idx_r <= adj_idx_r + 1'b1;
              spm_rd_addr_r <= adj_base_r + (SPM_ADDR_W'(adj_idx_r + 1'b1) << 1);
              spm_rd_valid_r <= 1'b1;
              state_r <= ST_RD_ADJ;
            end
          end
        end
        default: state_r <= ST_IDLE;
      endcase
    end
  end
endmodule
