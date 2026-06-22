// dma_engine.sv
// Shared DMA for a 4-PE tile. One descriptor at a time, one AXI master,
// direct 64-bit SPM beat read/write ports per PE.

module dma_engine #(
    parameter int NUM_PE      = 4,
    parameter int SPM_ADDR_W  = gbp_pkg::SPM_ADDR_W,
    parameter int AXI_ADDR_W  = 32,
    parameter int AXI_DATA_W  = gbp_pkg::BEAT_BITS,
    parameter int TAG_W       = 8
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

    // AXI4 read address/data, one outstanding burst in this V0.
    output logic [AXI_ADDR_W-1:0]        axi_araddr_o,
    output logic [7:0]                   axi_arlen_o,
    output logic [2:0]                   axi_arsize_o,
    output logic                         axi_arvalid_o,
    input  logic                         axi_arready_i,
    input  logic [AXI_DATA_W-1:0]        axi_rdata_i,
    input  logic                         axi_rvalid_i,
    output logic                         axi_rready_o,
    input  logic                         axi_rlast_i,

    // AXI4 write address/data/response, one outstanding burst in this V0.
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

  typedef enum logic [3:0] {
    S_IDLE,
    S_LOAD_AR,
    S_LOAD_R,
    S_LOAD_SPM_WRITE,
    S_DUMP_SPM_REQ,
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
  logic [AXI_DATA_W-1:0] load_data_r;
  logic [AXI_DATA_W-1:0] dump_data_r;
  logic dump_data_valid_r;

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
    desc_ready_o = 1'b0;
    done_valid_o = 1'b0;
    done_tag_o = tag_r;
    done_pe_id_o = pe_id_r;
    error_o = 1'b0;

    axi_araddr_o = dram_addr_r + AXI_ADDR_W'(beat_idx_r * AXI_BYTES);
    axi_arlen_o = 8'd0;
    axi_arsize_o = 3'd3; // 8 bytes
    axi_arvalid_o = 1'b0;
    axi_rready_o = 1'b0;

    axi_awaddr_o = dram_addr_r + AXI_ADDR_W'(beat_idx_r * AXI_BYTES);
    axi_awlen_o = 8'd0;
    axi_awsize_o = 3'd3; // 8 bytes
    axi_awvalid_o = 1'b0;
    axi_wdata_o = dump_data_r;
    axi_wstrb_o = (is_last_beat(beat_idx_r, beats_total_r)) ? last_wstrb(length_words_r) : {AXI_DATA_W/8{1'b1}};
    axi_wlast_o = 1'b1;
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
      S_LOAD_AR: begin
        axi_arvalid_o = 1'b1;
      end
      S_LOAD_R: begin
        axi_rready_o = 1'b1;
      end
      S_LOAD_SPM_WRITE: begin
        spm_wr_valid_o[pe_id_r] = 1'b1;
        spm_wr_addr_o[pe_id_r] = spm_addr_r + SPM_ADDR_W'(beat_idx_r * WORDS_PER_BEAT);
        spm_wr_data_o[pe_id_r] = load_data_r;
        spm_wr_wstrb_o[pe_id_r] = (is_last_beat(beat_idx_r, beats_total_r)) ? last_wstrb(length_words_r) : {AXI_DATA_W/8{1'b1}};
      end
      S_DUMP_SPM_REQ: begin
        spm_rd_valid_o[pe_id_r] = !dump_data_valid_r;
        spm_rd_addr_o[pe_id_r] = spm_addr_r + SPM_ADDR_W'(beat_idx_r * WORDS_PER_BEAT);
      end
      S_DUMP_AW: begin
        axi_awvalid_o = 1'b1;
      end
      S_DUMP_W: begin
        axi_wvalid_o = dump_data_valid_r;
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
            state_n = S_LOAD_AR;
          end else begin
            state_n = S_DUMP_SPM_REQ;
          end
        end
      end
      S_LOAD_AR: begin
        if (axi_arready_i) state_n = S_LOAD_R;
      end
      S_LOAD_R: begin
        if (axi_rvalid_i) state_n = S_LOAD_SPM_WRITE;
      end
      S_LOAD_SPM_WRITE: begin
        if (spm_wr_ready_i[pe_id_r]) begin
          if (is_last_beat(beat_idx_r, beats_total_r)) state_n = S_DONE;
          else state_n = S_LOAD_AR;
        end
      end
      S_DUMP_SPM_REQ: begin
        if (dump_data_valid_r) state_n = S_DUMP_AW;
      end
      S_DUMP_AW: begin
        if (axi_awready_i) state_n = S_DUMP_W;
      end
      S_DUMP_W: begin
        if (dump_data_valid_r && axi_wready_i) state_n = S_DUMP_B;
      end
      S_DUMP_B: begin
        if (axi_bvalid_i) begin
          if (is_last_beat(beat_idx_r, beats_total_r)) state_n = S_DONE;
          else state_n = S_DUMP_SPM_REQ;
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
      load_data_r <= '0;
      dump_data_r <= '0;
      dump_data_valid_r <= 1'b0;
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
        dump_data_valid_r <= 1'b0;
      end

      if (state_r == S_LOAD_R && axi_rvalid_i) begin
        load_data_r <= axi_rdata_i;
      end

      if (state_r == S_LOAD_SPM_WRITE && spm_wr_ready_i[pe_id_r]) begin
        if (!is_last_beat(beat_idx_r, beats_total_r)) begin
          beat_idx_r <= beat_idx_r + 16'd1;
        end
      end

      if (state_r == S_DUMP_SPM_REQ && spm_rd_valid_o[pe_id_r] && spm_rd_ready_i[pe_id_r]) begin
        dump_data_r <= spm_rd_data_i[pe_id_r];
        dump_data_valid_r <= 1'b1;
      end

      if (state_r == S_DUMP_W && dump_data_valid_r && axi_wready_i) begin
        dump_data_valid_r <= 1'b0;
      end

      if (state_r == S_DUMP_B && axi_bvalid_i && !is_last_beat(beat_idx_r, beats_total_r)) begin
        beat_idx_r <= beat_idx_r + 16'd1;
      end
    end
  end

endmodule
