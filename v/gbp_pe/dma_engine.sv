// dma_engine.sv
// Shared DMA for a 4-PE tile. One descriptor at a time, one AXI master,
// direct 64-bit SPM beat read/write ports per PE. Loads use ordered AXI
// bursts; dumps reuse the load FIFO for one cacheline-bounded write burst.

module dma_engine #(
    parameter int NUM_PE      = 4,
    parameter int SPM_ADDR_W  = gbp_pkg::SPM_ADDR_W,
    parameter int AXI_ADDR_W  = 32,
    parameter int AXI_DATA_W  = gbp_pkg::BEAT_BITS,
    parameter int TAG_W       = 8,
    parameter int READ_BURST_BEATS = 8,
    parameter int WRITE_BURST_BEATS = 8,
    parameter int READ_OUTSTANDING = 16,
    parameter int LOAD_FIFO_DEPTH  = 8
)(
    input  logic clk_i,
    input  logic rst_n_i,

    // Descriptor input. direction_i: 0 = DRAM -> SPM, 1 = SPM -> DRAM.
    input  logic                         desc_valid_i,
    output logic                         desc_ready_o,
    input  logic                         desc_direction_i,
    input  logic [$clog2(NUM_PE)-1:0]    desc_pe_id_i,
    input  logic [AXI_ADDR_W-1:0]        desc_dram_addr_i,
    input  logic [SPM_ADDR_W-1:0]        desc_spm_addr_i,
    input  logic [15:0]                  desc_length_words_i,
    input  logic [TAG_W-1:0]             desc_tag_i,

    output logic                         busy_o,
    output logic                         done_valid_o,
    output logic [TAG_W-1:0]             done_tag_o,
    output logic [$clog2(NUM_PE)-1:0]    done_pe_id_o,
    output logic                         error_o,

    // AXI4 read address/data. Read responses must remain in request order.
    output logic [AXI_ADDR_W-1:0]        axi_araddr_o,
    output logic [7:0]                   axi_arlen_o,
    output logic [2:0]                   axi_arsize_o,
    output logic                         axi_arvalid_o,
    input  logic                         axi_arready_i,
    input  logic [AXI_DATA_W-1:0]        axi_rdata_i,
    input  logic                         axi_rvalid_i,
    output logic                         axi_rready_o,
    input  logic                         axi_rlast_i,

    // AXI4 write address/data/response, one outstanding burst.
    output logic [AXI_ADDR_W-1:0]        axi_awaddr_o,
    output logic [7:0]                   axi_awlen_o,
    output logic [2:0]                   axi_awsize_o,
    output logic                         axi_awvalid_o,
    input  logic                         axi_awready_i,
    output logic [AXI_DATA_W-1:0]        axi_wdata_o,
    output logic [AXI_DATA_W/8-1:0]      axi_wstrb_o,
    output logic                         axi_wlast_o,
    output logic                         axi_wvalid_o,
    input  logic                         axi_wready_i,
    input  logic                         axi_bvalid_i,
    output logic                         axi_bready_o,

    // Per-PE SPM read ports. Read data is valid when spm_rd_ready_i[pe] pulses.
    output logic [NUM_PE-1:0]                    spm_rd_valid_o,
    input  logic [NUM_PE-1:0]                    spm_rd_ready_i,
    output logic [NUM_PE-1:0][SPM_ADDR_W-1:0]    spm_rd_addr_o,
    input  logic [NUM_PE-1:0][AXI_DATA_W-1:0]    spm_rd_data_i,

    // Per-PE SPM write ports.
    output logic [NUM_PE-1:0]                    spm_wr_valid_o,
    input  logic [NUM_PE-1:0]                    spm_wr_ready_i,
    output logic [NUM_PE-1:0][SPM_ADDR_W-1:0]    spm_wr_addr_o,
    output logic [NUM_PE-1:0][AXI_DATA_W-1:0]    spm_wr_data_o,
    output logic [NUM_PE-1:0][AXI_DATA_W/8-1:0]  spm_wr_wstrb_o
);

  localparam int PE_ID_W = $clog2(NUM_PE);
  localparam int AXI_BYTES = AXI_DATA_W / 8;
  localparam int WORDS_PER_BEAT = AXI_DATA_W / 32;
  localparam int WORD_OFF_W = $clog2(WORDS_PER_BEAT);
  localparam int AXI_BYTE_OFF_W = $clog2(AXI_BYTES);
  localparam int READ_BURST_OFFSET_W = $clog2(READ_BURST_BEATS);
  localparam int WRITE_BURST_OFFSET_W = $clog2(WRITE_BURST_BEATS);
  localparam int LOAD_FIFO_PTR_W = $clog2(LOAD_FIFO_DEPTH);
  localparam int LOAD_FIFO_COUNT_W = $clog2(LOAD_FIFO_DEPTH + 1);
  localparam int DUMP_BURST_COUNT_W = $clog2(WRITE_BURST_BEATS + 1);
  localparam int READ_OUTSTANDING_W = $clog2(READ_OUTSTANDING + 1);
  localparam int READ_OUTSTANDING_PTR_W = $clog2(READ_OUTSTANDING);
  localparam int READ_BURST_COUNT_W = $clog2(READ_BURST_BEATS);

  typedef enum logic [3:0] {
    S_IDLE,
    S_LOAD_ACTIVE,
    S_DUMP_FILL,
    S_DUMP_AW,
    S_DUMP_W,
    S_DUMP_B,
    S_DONE
  } state_e;

  state_e state_r, state_n;

  logic direction_r;
  logic [PE_ID_W-1:0] pe_id_r;
  logic [AXI_ADDR_W-1:0] dram_addr_r;
  logic [SPM_ADDR_W-1:0] spm_addr_r;
  logic [15:0] length_words_r;
  logic [TAG_W-1:0] tag_r;
  logic [15:0] beats_total_r;
  logic last_half_r;

  logic [15:0] beat_idx_r;
  logic [DUMP_BURST_COUNT_W-1:0] dump_fill_count_r;
  logic [DUMP_BURST_COUNT_W-1:0] dump_w_count_r;
  logic dump_rd_req_active_r;
  logic dump_rd_retry_pending_r;
  logic [SPM_ADDR_W-1:0] dump_rd_issued_addr_r;

  logic [15:0] load_ar_beat_idx_r;
  logic [15:0] load_r_beat_idx_r;
  logic [15:0] load_spm_beat_idx_r;
  logic [READ_OUTSTANDING_W-1:0] load_outstanding_r;
  logic [READ_BURST_COUNT_W-1:0] load_r_burst_count_r;
  logic [15:0] load_burst_beats_r [0:READ_OUTSTANDING-1];
  logic [READ_OUTSTANDING_PTR_W-1:0] load_burst_wr_ptr_r;
  logic [READ_OUTSTANDING_PTR_W-1:0] load_burst_rd_ptr_r;
  logic [AXI_DATA_W-1:0] load_fifo_data_r [0:LOAD_FIFO_DEPTH-1];
  logic [LOAD_FIFO_PTR_W-1:0] load_fifo_wr_ptr_r;
  logic [LOAD_FIFO_PTR_W-1:0] load_fifo_rd_ptr_r;
  logic [LOAD_FIFO_COUNT_W-1:0] load_fifo_count_r;
  logic load_protocol_error_r;

  logic [15:0] load_ar_beats_remaining;
  logic [15:0] load_ar_burst_beats;
  logic [15:0] load_ar_boundary_beats;
  logic [READ_BURST_OFFSET_W-1:0] load_ar_beat_offset;
  logic load_ar_fire;
  logic load_r_fire;
  logic load_r_expected_last;
  logic load_r_good;
  logic load_spm_fire;
  logic [15:0] dump_beats_remaining;
  logic [15:0] dump_burst_beats;
  logic [15:0] dump_boundary_beats;
  logic [15:0] dump_current_beat;
  logic [WRITE_BURST_OFFSET_W-1:0] dump_beat_offset;
  logic dump_rsp_valid;
  logic dump_retry_request;
  logic dump_issue_retry;
  logic dump_issue_new;
  logic [DUMP_BURST_COUNT_W:0] dump_fill_count_next;
  logic [SPM_ADDR_W-1:0] dump_new_addr;
  logic dump_w_fire;

  logic desc_fire;
  assign desc_fire = (state_r == S_IDLE) && desc_valid_i;

  function automatic [15:0] words_to_beats(input logic [15:0] words);
    words_to_beats = (words + 16'(WORDS_PER_BEAT - 1)) >> WORD_OFF_W;
  endfunction

  function automatic logic [AXI_DATA_W/8-1:0] last_wstrb(input logic [15:0] words);
    logic [15:0] rem;
    begin
      rem = words & 16'(WORDS_PER_BEAT - 1);
      if (rem == 0) begin
        last_wstrb = {AXI_DATA_W/8{1'b1}};
      end else begin
        last_wstrb = {{(AXI_DATA_W/8-4){1'b0}}, 4'hF};
      end
    end
  endfunction

  function automatic logic is_last_beat(input logic [15:0] idx, input logic [15:0] total);
    is_last_beat = (idx == (total - 16'd1));
  endfunction

  always_comb begin
    load_ar_beats_remaining = beats_total_r - load_ar_beat_idx_r;
    load_ar_beat_offset = READ_BURST_OFFSET_W'(
        (dram_addr_r >> AXI_BYTE_OFF_W) + load_ar_beat_idx_r);
    load_ar_boundary_beats = 16'(READ_BURST_BEATS) - 16'(load_ar_beat_offset);
    if (load_ar_beats_remaining > load_ar_boundary_beats) begin
      load_ar_burst_beats = load_ar_boundary_beats;
    end else begin
      load_ar_burst_beats = load_ar_beats_remaining;
    end
    if (load_ar_burst_beats > 16'(READ_BURST_BEATS)) begin
      load_ar_burst_beats = 16'(READ_BURST_BEATS);
    end
  end

  always_comb begin
    dump_beats_remaining = beats_total_r - beat_idx_r;
    dump_beat_offset = WRITE_BURST_OFFSET_W'(
        (dram_addr_r >> AXI_BYTE_OFF_W) + beat_idx_r);
    dump_boundary_beats = 16'(WRITE_BURST_BEATS) - 16'(dump_beat_offset);
    if (dump_beats_remaining > dump_boundary_beats) begin
      dump_burst_beats = dump_boundary_beats;
    end else begin
      dump_burst_beats = dump_beats_remaining;
    end
    if (dump_burst_beats > 16'(WRITE_BURST_BEATS)) begin
      dump_burst_beats = 16'(WRITE_BURST_BEATS);
    end
    dump_current_beat = beat_idx_r + 16'(dump_w_count_r);
  end

  assign load_ar_fire = (state_r == S_LOAD_ACTIVE) && axi_arvalid_o && axi_arready_i;
  assign load_r_fire = (state_r == S_LOAD_ACTIVE) && axi_rvalid_i && axi_rready_o;
  assign load_r_expected_last =
      load_r_burst_count_r ==
          READ_BURST_COUNT_W'(load_burst_beats_r[load_burst_rd_ptr_r] - 16'd1);
  assign load_r_good = load_r_fire && (axi_rlast_i == load_r_expected_last);
  assign load_spm_fire = (state_r == S_LOAD_ACTIVE) &&
      spm_wr_valid_o[pe_id_r] && spm_wr_ready_i[pe_id_r];
  // The SPM read ready pulse reports the previous cycle's request.  Keep the
  // accepted address for retry and issue the next address alongside a valid
  // response so burst filling sustains one returned beat per cycle.
  assign dump_rsp_valid = (state_r == S_DUMP_FILL) &&
      dump_rd_req_active_r && spm_rd_ready_i[pe_id_r];
  assign dump_retry_request = dump_rd_retry_pending_r ||
      (dump_rd_req_active_r && !spm_rd_ready_i[pe_id_r]);
  assign dump_fill_count_next = {1'b0, dump_fill_count_r} + dump_rsp_valid;
  assign dump_issue_retry = (state_r == S_DUMP_FILL) && dump_retry_request;
  assign dump_issue_new = (state_r == S_DUMP_FILL) && !dump_retry_request &&
      (dump_fill_count_next < (DUMP_BURST_COUNT_W+1)'(dump_burst_beats));
  assign dump_new_addr = spm_addr_r + SPM_ADDR_W'(
      (beat_idx_r + 16'(dump_fill_count_next)) * WORDS_PER_BEAT);
  assign dump_w_fire = (state_r == S_DUMP_W) &&
      axi_wvalid_o && axi_wready_i;

  always_comb begin
    desc_ready_o = 1'b0;
    done_valid_o = 1'b0;
    done_tag_o = tag_r;
    done_pe_id_o = pe_id_r;
    error_o = load_protocol_error_r;

    axi_araddr_o = dram_addr_r + AXI_ADDR_W'(load_ar_beat_idx_r * AXI_BYTES);
    axi_arlen_o = 8'(load_ar_burst_beats - 16'd1);
    axi_arsize_o = 3'd3; // 8 bytes
    axi_arvalid_o = 1'b0;
    axi_rready_o = 1'b0;

    axi_awaddr_o = dram_addr_r + AXI_ADDR_W'(beat_idx_r * AXI_BYTES);
    axi_awlen_o = 8'(dump_burst_beats - 16'd1);
    axi_awsize_o = 3'd3; // 8 bytes
    axi_awvalid_o = 1'b0;
    axi_wdata_o = load_fifo_data_r[load_fifo_rd_ptr_r];
    axi_wstrb_o = is_last_beat(dump_current_beat, beats_total_r)
        ? last_wstrb(length_words_r) : {AXI_DATA_W/8{1'b1}};
    axi_wlast_o = dump_w_count_r ==
        DUMP_BURST_COUNT_W'(dump_burst_beats - 16'd1);
    axi_wvalid_o = 1'b0;
    axi_bready_o = 1'b0;

    spm_rd_valid_o = '0;
    spm_rd_addr_o = '0;
    spm_wr_valid_o = '0;
    spm_wr_addr_o = '0;
    spm_wr_data_o = '0;
    spm_wr_wstrb_o = '0;

    unique case (state_r)
      S_IDLE: begin
        desc_ready_o = 1'b1;
      end
      S_LOAD_ACTIVE: begin
        axi_arvalid_o = (load_ar_beat_idx_r < beats_total_r) &&
                        (load_outstanding_r < READ_OUTSTANDING_W'(READ_OUTSTANDING)) &&
                        !load_protocol_error_r;
        axi_rready_o = (load_outstanding_r != '0) &&
                       (load_fifo_count_r < LOAD_FIFO_COUNT_W'(LOAD_FIFO_DEPTH)) &&
                       !load_protocol_error_r;
        spm_wr_valid_o[pe_id_r] = (load_fifo_count_r != '0) && !load_protocol_error_r;
        spm_wr_addr_o[pe_id_r] = spm_addr_r +
            SPM_ADDR_W'(load_spm_beat_idx_r * WORDS_PER_BEAT);
        spm_wr_data_o[pe_id_r] = load_fifo_data_r[load_fifo_rd_ptr_r];
        spm_wr_wstrb_o[pe_id_r] =
            is_last_beat(load_spm_beat_idx_r, beats_total_r)
                ? last_wstrb(length_words_r) : {AXI_DATA_W/8{1'b1}};
      end
      S_DUMP_FILL: begin
        spm_rd_valid_o[pe_id_r] = dump_issue_retry || dump_issue_new;
        spm_rd_addr_o[pe_id_r] = dump_issue_retry
            ? dump_rd_issued_addr_r : dump_new_addr;
      end
      S_DUMP_AW: begin
        axi_awvalid_o = 1'b1;
      end
      S_DUMP_W: begin
        axi_wvalid_o = load_fifo_count_r != '0;
      end
      S_DUMP_B: begin
        axi_bready_o = 1'b1;
      end
      S_DONE: begin
        done_valid_o = 1'b1;
      end
      default: begin
      end
    endcase
  end

  always_comb begin
    state_n = state_r;
    unique case (state_r)
      S_IDLE: begin
        if (desc_valid_i) begin
          if (desc_length_words_i == 16'd0) begin
            state_n = S_DONE;
          end else if (desc_direction_i == 1'b0) begin
            state_n = S_LOAD_ACTIVE;
          end else begin
            state_n = S_DUMP_FILL;
          end
        end
      end
      S_LOAD_ACTIVE: begin
        if (load_protocol_error_r) begin
          state_n = S_DONE;
        end else if (load_spm_fire &&
                     is_last_beat(load_spm_beat_idx_r, beats_total_r)) begin
          state_n = S_DONE;
        end
      end
      S_DUMP_FILL: begin
        if (dump_rsp_valid &&
            dump_fill_count_r ==
                DUMP_BURST_COUNT_W'(dump_burst_beats - 16'd1)) begin
          state_n = S_DUMP_AW;
        end
      end
      S_DUMP_AW: begin
        if (axi_awready_i) state_n = S_DUMP_W;
      end
      S_DUMP_W: begin
        if (dump_w_fire && axi_wlast_o) state_n = S_DUMP_B;
      end
      S_DUMP_B: begin
        if (axi_bvalid_i) begin
          if (beat_idx_r + dump_burst_beats == beats_total_r) state_n = S_DONE;
          else state_n = S_DUMP_FILL;
        end
      end
      S_DONE: begin
        state_n = S_IDLE;
      end
      default: state_n = S_IDLE;
    endcase
  end


  assign busy_o = (state_r != S_IDLE);

  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      state_r <= S_IDLE;
      direction_r <= 1'b0;
      pe_id_r <= '0;
      dram_addr_r <= '0;
      spm_addr_r <= '0;
      length_words_r <= '0;
      tag_r <= '0;
      beats_total_r <= '0;
      last_half_r <= 1'b0;
      beat_idx_r <= '0;
      dump_fill_count_r <= '0;
      dump_w_count_r <= '0;
      dump_rd_req_active_r <= 1'b0;
      dump_rd_retry_pending_r <= 1'b0;
      dump_rd_issued_addr_r <= '0;
      load_ar_beat_idx_r <= '0;
      load_r_beat_idx_r <= '0;
      load_spm_beat_idx_r <= '0;
      load_outstanding_r <= '0;
      load_r_burst_count_r <= '0;
      load_burst_wr_ptr_r <= '0;
      load_burst_rd_ptr_r <= '0;
      load_fifo_wr_ptr_r <= '0;
      load_fifo_rd_ptr_r <= '0;
      load_fifo_count_r <= '0;
      load_protocol_error_r <= 1'b0;
      for (int i = 0; i < LOAD_FIFO_DEPTH; i++) begin
        load_fifo_data_r[i] <= '0;
      end
      for (int i = 0; i < READ_OUTSTANDING; i++) begin
        load_burst_beats_r[i] <= '0;
      end
    end else begin
      state_r <= state_n;

      if (desc_fire) begin
        direction_r <= desc_direction_i;
        pe_id_r <= desc_pe_id_i;
        dram_addr_r <= desc_dram_addr_i;
        spm_addr_r <= desc_spm_addr_i;
        length_words_r <= desc_length_words_i;
        tag_r <= desc_tag_i;
        beats_total_r <= words_to_beats(desc_length_words_i);
        last_half_r <= (desc_length_words_i[0] == 1'b1);
        beat_idx_r <= '0;
        dump_fill_count_r <= '0;
        dump_w_count_r <= '0;
        dump_rd_req_active_r <= 1'b0;
        dump_rd_retry_pending_r <= 1'b0;
        dump_rd_issued_addr_r <= '0;
        load_ar_beat_idx_r <= '0;
        load_r_beat_idx_r <= '0;
        load_spm_beat_idx_r <= '0;
        load_outstanding_r <= '0;
        load_r_burst_count_r <= '0;
        load_burst_wr_ptr_r <= '0;
        load_burst_rd_ptr_r <= '0;
        load_fifo_wr_ptr_r <= '0;
        load_fifo_rd_ptr_r <= '0;
        load_fifo_count_r <= '0;
        load_protocol_error_r <= 1'b0;
      end

      if (load_ar_fire) begin
        load_ar_beat_idx_r <= load_ar_beat_idx_r + load_ar_burst_beats;
        load_burst_beats_r[load_burst_wr_ptr_r] <= load_ar_burst_beats;
        load_burst_wr_ptr_r <=
            load_burst_wr_ptr_r + READ_OUTSTANDING_PTR_W'(1);
      end

      if (load_r_fire && !load_r_good) begin
        load_protocol_error_r <= 1'b1;
      end

      if (load_r_good) begin
        load_fifo_data_r[load_fifo_wr_ptr_r] <= axi_rdata_i;
        load_fifo_wr_ptr_r <= load_fifo_wr_ptr_r + LOAD_FIFO_PTR_W'(1);
        if (!is_last_beat(load_r_beat_idx_r, beats_total_r)) begin
          load_r_beat_idx_r <= load_r_beat_idx_r + 16'd1;
        end
        if (load_r_expected_last) begin
          load_r_burst_count_r <= '0;
          load_burst_rd_ptr_r <=
              load_burst_rd_ptr_r + READ_OUTSTANDING_PTR_W'(1);
        end else begin
          load_r_burst_count_r <= load_r_burst_count_r + READ_BURST_COUNT_W'(1);
        end
      end

      if (load_spm_fire) begin
        load_fifo_rd_ptr_r <= load_fifo_rd_ptr_r + LOAD_FIFO_PTR_W'(1);
        if (!is_last_beat(load_spm_beat_idx_r, beats_total_r)) begin
          load_spm_beat_idx_r <= load_spm_beat_idx_r + 16'd1;
        end
      end

      unique case ({load_r_good, load_spm_fire})
        2'b10: load_fifo_count_r <= load_fifo_count_r + LOAD_FIFO_COUNT_W'(1);
        2'b01: load_fifo_count_r <= load_fifo_count_r - LOAD_FIFO_COUNT_W'(1);
        default: begin
        end
      endcase

      unique case ({load_ar_fire, load_r_good && load_r_expected_last})
        2'b10: load_outstanding_r <= load_outstanding_r + READ_OUTSTANDING_W'(1);
        2'b01: load_outstanding_r <= load_outstanding_r - READ_OUTSTANDING_W'(1);
        default: begin
        end
      endcase

      dump_rd_req_active_r <=
          (state_r == S_DUMP_FILL) && spm_rd_valid_o[pe_id_r];

      if (dump_rd_req_active_r && !spm_rd_ready_i[pe_id_r] &&
          !dump_issue_retry) begin
        dump_rd_retry_pending_r <= 1'b1;
      end else if (dump_issue_retry || dump_rsp_valid) begin
        dump_rd_retry_pending_r <= 1'b0;
      end

      if (dump_issue_new) begin
        dump_rd_issued_addr_r <= dump_new_addr;
      end

      if (dump_rsp_valid) begin
        load_fifo_data_r[load_fifo_wr_ptr_r] <= spm_rd_data_i[pe_id_r];
        load_fifo_wr_ptr_r <= load_fifo_wr_ptr_r + LOAD_FIFO_PTR_W'(1);
        load_fifo_count_r <= load_fifo_count_r + LOAD_FIFO_COUNT_W'(1);
        dump_fill_count_r <= dump_fill_count_r + DUMP_BURST_COUNT_W'(1);
      end

      if (dump_w_fire) begin
        load_fifo_rd_ptr_r <= load_fifo_rd_ptr_r + LOAD_FIFO_PTR_W'(1);
        load_fifo_count_r <= load_fifo_count_r - LOAD_FIFO_COUNT_W'(1);
        dump_w_count_r <= dump_w_count_r + DUMP_BURST_COUNT_W'(1);
      end

      if (state_r == S_DUMP_B && axi_bvalid_i) begin
        load_fifo_wr_ptr_r <= '0;
        load_fifo_rd_ptr_r <= '0;
        load_fifo_count_r <= '0;
        dump_fill_count_r <= '0;
        dump_w_count_r <= '0;
        dump_rd_req_active_r <= 1'b0;
        dump_rd_retry_pending_r <= 1'b0;
        if (beat_idx_r + dump_burst_beats != beats_total_r) begin
          beat_idx_r <= beat_idx_r + dump_burst_beats;
        end
      end
    end
  end

endmodule
