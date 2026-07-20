// read_stream_engine.sv
// New-architecture read stream engine.
// Accepts a stream_descriptor_t, drives an internal AGU to generate beat
// addresses, issues SPM reads via the arbiter, and returns 64-bit beats
// to the compute unit.
//
// No META handling — metadata is read independently by metadata_scanner.
// No SystemVerilog interfaces — all explicit valid/ready ports.

module read_stream_engine
  import gbp_pkg::*;
(
    input logic clk_i,
    input logic rst_n_i,

    // ── Descriptor from Compute Unit ──
    input  logic                  desc_valid_i,
    output logic                  desc_ready_o,
    input  logic [SPM_ADDR_W-1:0] desc_base_addr_i,
    input  logic [          15:0] desc_word_count_i,
    input  logic                  desc_is_staging_i,  // informational, unused internally

    // ── Data beats to Compute Unit ──
    output logic                 beat_valid_o,
    input  logic                 beat_ready_i,
    output logic [BEAT_BITS-1:0] beat_data_o,

    // ── SPM read port (to SPM Arbiter) ──
    output logic                  spm_rd_valid_o,
    input  logic                  spm_rd_ready_i,
    output logic [SPM_ADDR_W-1:0] spm_rd_addr_o,
    input  logic [ BEAT_BITS-1:0] spm_rd_data_i
);

  localparam int WORDS_PER_BEAT = BEAT_BITS / FP32_W;
  localparam int BEAT_ADDR_SHIFT = $clog2(WORDS_PER_BEAT);

  // ------------------------------------------------------------------
  // Descriptor latch
  // ------------------------------------------------------------------
  logic [15:0] desc_count_r;
  logic        desc_staging_r;
  logic        odd_base_r;

  // ------------------------------------------------------------------
  // Activity / completion tracking
  // ------------------------------------------------------------------
  logic        active_r;
  logic        all_issued_r;
  logic        drain_r;

  // AGU and output-path signals are declared before the sequential control
  // block because DC requires declarations before use.
  logic                  agu_start;
  logic [SPM_ADDR_W-1:0] agu_base_addr;
  logic [          15:0] agu_beat_count;
  logic                  agu_addr_valid;
  logic                  agu_addr_ready;
  logic [SPM_ADDR_W-1:0] agu_addr;
  logic                  agu_last_addr;
  logic                  skid_valid_r;
  logic [BEAT_BITS-1:0] skid_data_r;

  // Outstanding request tracking.  The SPM arbiter returns read data one
  // cycle after accepting a request, and its ready output is the registered
  // response pulse rather than a same-cycle accept signal.  The response may
  // therefore select the next registered AGU address or the saved retry
  // address without forming a combinational path through current arbitration.
  logic                  rd_req_active_r;
  logic                  rd_retry_pending_r;
  logic [SPM_ADDR_W-1:0] issued_addr_r;
  logic                  issued_last_r;
  logic                  rsp_output_valid;
  logic [BEAT_BITS-1:0] rsp_output_data;

  assign desc_ready_o = ~active_r && ~drain_r;

  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      active_r     <= 1'b0;
      all_issued_r <= 1'b0;
      drain_r      <= 1'b0;
      odd_base_r   <= 1'b0;
    end else begin
      if (drain_r) begin
        drain_r <= 1'b0;
      end

      if (desc_valid_i && desc_ready_o) begin
        active_r       <= 1'b1;
        all_issued_r   <= 1'b0;
        desc_count_r   <= desc_word_count_i;
        desc_staging_r <= desc_is_staging_i;
        odd_base_r     <= desc_base_addr_i[0];
      end else begin
        if (agu_last_addr && agu_addr_ready) begin
          all_issued_r <= 1'b1;
        end
        if (active_r && all_issued_r && !rd_req_active_r && !beat_valid_o) begin
          active_r <= 1'b0;
          drain_r  <= 1'b1;
        end
      end
    end
  end

  // ------------------------------------------------------------------
  // AGU (beat-level addressing)
  // ------------------------------------------------------------------

  // AGU uses combinational desc_base_addr_i (stable from assembler's register)
  // instead of desc_base_r, to avoid the same-edge race condition.
  assign agu_start      = desc_valid_i && desc_ready_o;
  assign agu_base_addr  = desc_base_addr_i >> BEAT_ADDR_SHIFT;
  assign agu_beat_count = (desc_word_count_i + 16'(desc_base_addr_i[0])
                           + WORDS_PER_BEAT[15:0] - 16'd1) >> BEAT_ADDR_SHIFT;

  agu #(
      .SPM_ADDR_W(SPM_ADDR_W)
  ) u_agu (
      .clk_i       (clk_i),
      .rst_n_i     (rst_n_i),
      .start_i     (agu_start),
      .base_addr_i (agu_base_addr),
      .word_count_i(agu_beat_count),
      .addr_valid_o(agu_addr_valid),
      .addr_ready_i(agu_addr_ready),
      .addr_o      (agu_addr),
      .last_addr_o (agu_last_addr)
  );

  // ------------------------------------------------------------------
  // SPM read issue (matches spm_arbiter delayed-ready protocol)
  // ------------------------------------------------------------------
  // The SPM arbiter grants a request combinationally and returns data one
  // cycle later. Its rd_ready_o is therefore a "response valid" indicator
  // in cycle N+1, not a same-cycle request-accept signal in cycle N.
  //
  // We issue requests speculatively (advance the AGU on issue) and retry
  // the same address if the arbiter does not return data in the following
  // cycle (e.g. due to round-robin contention).

  // A response in this cycle reports whether the request presented in the
  // preceding cycle was granted.  On a grant, the next AGU address may be
  // presented in this same cycle; on a denial, the saved address is retried.
  // This retains the delayed-ready arbiter contract while removing the former
  // mandatory request/wait alternation.
  logic                  rsp_valid;
  logic                  retry_request;
  logic                  output_room_next;
  logic                  issue_retry;
  assign rsp_valid = spm_rd_ready_i & rd_req_active_r;
  assign retry_request = rd_retry_pending_r
                       | (rd_req_active_r & ~spm_rd_ready_i);

  // Reserve the one-entry skid buffer for a response that cannot bypass to the
  // consumer.  A held skid beat may be replaced only when it is accepted; a
  // same-cycle unaccepted response also blocks the next request.
  logic can_issue_read;
  logic issue_new;
  assign output_room_next = (~skid_valid_r | beat_ready_i)
                          & (~rsp_output_valid | beat_ready_i);
  assign can_issue_read = output_room_next;
  assign issue_retry = active_r & retry_request & can_issue_read;
  assign issue_new = active_r & ~retry_request & ~all_issued_r
                   & agu_addr_valid & can_issue_read;

  assign spm_rd_valid_o = issue_retry | issue_new;
  assign spm_rd_addr_o  = issue_retry ? issued_addr_r
                                      : (agu_addr << BEAT_ADDR_SHIFT);
  assign agu_addr_ready = issue_new;

  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      rd_req_active_r  <= 1'b0;
      rd_retry_pending_r <= 1'b0;
      issued_addr_r    <= '0;
      issued_last_r    <= 1'b0;
    end else begin
      rd_req_active_r <= spm_rd_valid_o;

      if (rd_req_active_r && !spm_rd_ready_i && !issue_retry) begin
        rd_retry_pending_r <= 1'b1;
      end else if (issue_retry || rsp_valid) begin
        rd_retry_pending_r <= 1'b0;
      end

      if (issue_new) begin
        issued_addr_r <= agu_addr << BEAT_ADDR_SHIFT;
        issued_last_r <= agu_last_addr;
      end
    end
  end

  // ------------------------------------------------------------------
  // Output skid buffer and odd-base realignment.  Even-base responses retain
  // the original combinational bypass.  For an odd word base, retain the
  // first high word and combine it with the next aligned beat's low word so
  // the consumer observes a stream beginning exactly at desc_base_addr_i.
  // ------------------------------------------------------------------

  logic [FP32_W-1:0] odd_carry_r;
  logic              odd_have_carry_r;
  logic              odd_tail_pending_r;
  logic [BEAT_BITS-1:0] odd_tail_data_r;
  assign rsp_output_valid = rsp_valid
                            && (!odd_base_r || odd_have_carry_r
                                || (issued_last_r && desc_count_r[0]));
  assign rsp_output_data = !odd_base_r ? spm_rd_data_i
                         : !odd_have_carry_r
                           ? {{(BEAT_BITS-FP32_W){1'b0}},
                              spm_rd_data_i[2*FP32_W-1:FP32_W]}
                           : {spm_rd_data_i[FP32_W-1:0], odd_carry_r};

  always_ff @(posedge clk_i) begin
    if (!rst_n_i) begin
      skid_valid_r <= 1'b0;
      skid_data_r <= '0;
      odd_carry_r <= '0;
      odd_have_carry_r <= 1'b0;
      odd_tail_pending_r <= 1'b0;
      odd_tail_data_r <= '0;
    end else begin
      if (desc_valid_i && desc_ready_o) begin
        odd_have_carry_r <= 1'b0;
        odd_tail_pending_r <= 1'b0;
      end

      if (beat_valid_o && beat_ready_i) begin
        if (odd_tail_pending_r) begin
          skid_valid_r <= 1'b1;
          skid_data_r <= odd_tail_data_r;
          odd_tail_pending_r <= 1'b0;
        end else begin
          skid_valid_r <= 1'b0;
        end
      end

      if (rsp_valid && odd_base_r) begin
        if (!odd_have_carry_r) begin
          odd_carry_r <= spm_rd_data_i[2*FP32_W-1:FP32_W];
          odd_have_carry_r <= 1'b1;
          if (issued_last_r && desc_count_r[0] && !beat_ready_i) begin
            skid_valid_r <= 1'b1;
            skid_data_r <= rsp_output_data;
          end
        end else begin
          odd_carry_r <= spm_rd_data_i[2*FP32_W-1:FP32_W];
          if (issued_last_r && desc_count_r[0]) begin
            if (beat_ready_i) begin
              skid_valid_r <= 1'b1;
              skid_data_r <= {{(BEAT_BITS-FP32_W){1'b0}},
                              spm_rd_data_i[2*FP32_W-1:FP32_W]};
            end else begin
              skid_valid_r <= 1'b1;
              skid_data_r <= rsp_output_data;
              odd_tail_pending_r <= 1'b1;
              odd_tail_data_r <= {{(BEAT_BITS-FP32_W){1'b0}},
                                  spm_rd_data_i[2*FP32_W-1:FP32_W]};
            end
          end else if (!beat_ready_i) begin
            skid_valid_r <= 1'b1;
            skid_data_r <= rsp_output_data;
          end
        end
      end else if (rsp_valid && !beat_ready_i) begin
        skid_valid_r <= 1'b1;
        skid_data_r <= spm_rd_data_i;
      end
    end
  end

  assign beat_valid_o = skid_valid_r | rsp_output_valid;
  assign beat_data_o  = skid_valid_r ? skid_data_r : rsp_output_data;

endmodule
