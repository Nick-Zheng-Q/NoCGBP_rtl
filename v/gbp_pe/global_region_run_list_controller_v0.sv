// global_region_run_list_controller_v0.sv
//
// V0 controller that starts one DRAM run-header descriptor reader transaction per
// region.  The host writes a list of run-header byte addresses into this block,
// then issues one start command with the number of entries to run.  The block
// starts global_region_descriptor_reader_v0 once for each address and waits for
// the reader to finish before starting the next region.
//
// The host interface is a simple configuration interface.  The host must not
// assert host_region_valid_i and start_valid_i in the same cycle.  This keeps
// host_region_ready_o and start_ready_o independent of the other channel's
// valid input, which avoids a top-level input-to-ready combinational timing
// path.

module global_region_run_list_controller_v0 #(
    parameter int MAX_REGIONS = 256,
    parameter int REGION_W    = (MAX_REGIONS <= 1) ? 1 : $clog2(MAX_REGIONS + 1),
    parameter int AXI_ADDR_W  = 32,
    parameter int NUM_PE      = 4,
    parameter int K_LOCAL_W   = 8
) (
    input  logic clk_i,
    input  logic rst_n_i,

    input  logic clear_i,

    // Host-loaded list of DRAM run-header byte addresses. Accepted only while idle.
    input  logic                  host_region_valid_i,
    output logic                  host_region_ready_o,
    input  logic [AXI_ADDR_W-1:0] host_region_header_addr_i,

    input  logic                 start_valid_i,
    output logic                 start_ready_o,
    input  logic [REGION_W-1:0] start_region_count_i,

    output logic                 busy_o,
    output logic                 done_valid_o,
    output logic                 overflow_o,
    output logic                 reader_error_o,
    output logic [REGION_W-1:0] loaded_region_count_o,
    output logic [REGION_W-1:0] issued_region_count_o,
    output logic                 reader_overflow_seen_o,
    output logic                 walker_error_seen_o,
    output logic [REGION_W-1:0] error_region_index_o,

    // Start/status interface to global_region_descriptor_reader_v0.
    output logic                  grdr_clear_o,
    output logic                  grdr_start_valid_o,
    input  logic                  grdr_start_ready_i,
    output logic                  grdr_use_header_o,
    output logic [AXI_ADDR_W-1:0] grdr_desc_base_addr_o,
    output logic [15:0]           grdr_desc_count_o,
    output logic [NUM_PE-1:0]     grdr_start_pe_mask_o,
    output logic [K_LOCAL_W-1:0]  grdr_start_k_local_o,
    input  logic                  grdr_done_valid_i,
    input  logic                  grdr_overflow_i,
    input  logic                  grdr_walker_error_i
);

  localparam int REGION_IDX_W = (MAX_REGIONS <= 1) ? 1 : $clog2(MAX_REGIONS);

  typedef enum logic [2:0] {
    ST_IDLE,
    ST_CLEAR_READER,
    ST_START_READER,
    ST_WAIT_READER,
    ST_DONE
  } state_e;

  state_e state_r;

  logic [AXI_ADDR_W-1:0] header_addr_mem [MAX_REGIONS];
  logic [REGION_W-1:0] loaded_count_r;
  logic [REGION_W-1:0] run_count_r;
  logic [REGION_W-1:0] issued_count_r;
  logic [REGION_IDX_W-1:0] region_idx_r;
  logic overflow_r;
  logic reader_error_r;
  logic reader_overflow_seen_r;
  logic walker_error_seen_r;
  logic [REGION_W-1:0] error_region_index_r;

  wire host_fire = host_region_valid_i && host_region_ready_o;
  wire start_fire = start_valid_i && start_ready_o;
  wire grdr_start_fire = grdr_start_valid_o && grdr_start_ready_i;
  wire last_region = (issued_count_r + REGION_W'(1)) >= run_count_r;

  assign host_region_ready_o = (state_r == ST_IDLE)
                            && (loaded_count_r < REGION_W'(MAX_REGIONS));
  assign start_ready_o = (state_r == ST_IDLE);
  assign busy_o = (state_r != ST_IDLE) && (state_r != ST_DONE);
  assign done_valid_o = (state_r == ST_DONE);
  assign overflow_o = overflow_r;
  assign reader_error_o = reader_error_r;
  assign loaded_region_count_o = loaded_count_r;
  assign issued_region_count_o = issued_count_r;
  assign reader_overflow_seen_o = reader_overflow_seen_r;
  assign walker_error_seen_o = walker_error_seen_r;
  assign error_region_index_o = error_region_index_r;

  assign grdr_clear_o = (state_r == ST_CLEAR_READER);
  assign grdr_start_valid_o = (state_r == ST_START_READER);
  assign grdr_use_header_o = 1'b1;
  assign grdr_desc_base_addr_o = (state_r == ST_START_READER) ? header_addr_mem[region_idx_r] : '0;
  assign grdr_desc_count_o = '0;
  assign grdr_start_pe_mask_o = '0;
  assign grdr_start_k_local_o = '0;

  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      state_r <= ST_IDLE;
      loaded_count_r <= '0;
      run_count_r <= '0;
      issued_count_r <= '0;
      region_idx_r <= '0;
      overflow_r <= 1'b0;
      reader_error_r <= 1'b0;
      reader_overflow_seen_r <= 1'b0;
      walker_error_seen_r <= 1'b0;
      error_region_index_r <= '0;
    end else begin
      if (clear_i) begin
        state_r <= ST_IDLE;
        loaded_count_r <= '0;
        run_count_r <= '0;
        issued_count_r <= '0;
        region_idx_r <= '0;
        overflow_r <= 1'b0;
        reader_error_r <= 1'b0;
        reader_overflow_seen_r <= 1'b0;
        walker_error_seen_r <= 1'b0;
        error_region_index_r <= '0;
      end else begin
        if (host_region_valid_i && !host_region_ready_o && state_r == ST_IDLE && !start_valid_i) begin
          overflow_r <= 1'b1;
        end

        if (host_fire) begin
          header_addr_mem[loaded_count_r] <= host_region_header_addr_i;
          loaded_count_r <= loaded_count_r + REGION_W'(1);
        end

        unique case (state_r)
          ST_IDLE: begin
            if (start_fire) begin
              issued_count_r <= '0;
              region_idx_r <= '0;
              run_count_r <= start_region_count_i;
              reader_error_r <= 1'b0;
              reader_overflow_seen_r <= 1'b0;
              walker_error_seen_r <= 1'b0;
              error_region_index_r <= '0;
              if (start_region_count_i == '0) begin
                state_r <= ST_DONE;
              end else if (start_region_count_i > loaded_count_r) begin
                overflow_r <= 1'b1;
                state_r <= ST_DONE;
              end else begin
                state_r <= ST_CLEAR_READER;
              end
            end
          end

          ST_CLEAR_READER: begin
            state_r <= ST_START_READER;
          end

          ST_START_READER: begin
            if (grdr_start_fire) state_r <= ST_WAIT_READER;
          end

          ST_WAIT_READER: begin
            if (grdr_done_valid_i) begin
              if (grdr_overflow_i || grdr_walker_error_i) begin
                reader_error_r <= 1'b1;
                if (!reader_error_r) error_region_index_r <= issued_count_r;
                if (grdr_overflow_i) reader_overflow_seen_r <= 1'b1;
                if (grdr_walker_error_i) walker_error_seen_r <= 1'b1;
              end
              issued_count_r <= issued_count_r + REGION_W'(1);
              if (last_region) begin
                state_r <= ST_DONE;
              end else begin
                region_idx_r <= region_idx_r + REGION_IDX_W'(1);
                state_r <= ST_CLEAR_READER;
              end
            end
          end

          ST_DONE: begin
            state_r <= ST_DONE;
          end

          default: state_r <= ST_IDLE;
        endcase
      end
    end
  end

endmodule
