// phase_controller.sv
// Manages factor/variable phase alternation.
// phase_switch_pulse = combinational (same cycle as no_schedulable_nodes)
// phase_factor_first = registered (changes next cycle after pulse)

module phase_controller
  import gbp_pkg::*;
(
    input  logic clk_i
    , input  logic rst_n_i

    // Node Scheduler feedback
    , input  logic sched_valid_i           // scheduler selected a node this cycle
    , input  logic no_schedulable_nodes_i  // current phase has no ready nodes

    // Writeback Controller feedback
    , input  logic wb_done_i               // node update complete

    // Phase output
    , output logic phase_factor_first_o     // 1 = factor phase, 0 = variable phase
    , output logic phase_switch_pulse_o     // combinational pulse, same cycle as no_sched
);

  logic rst_i;
  assign rst_i = ~rst_n_i;

  logic phase_factor_r;
  logic no_schedulable_nodes_r;

  // Pulse for one cycle when the current phase first reports no schedulable
  // nodes.  Holding this high for multiple cycles can make region-level
  // completion count the next phase before the scheduler has had a chance to
  // scan it.
  assign phase_switch_pulse_o = no_schedulable_nodes_i && !no_schedulable_nodes_r;

  // Registered: phase toggles on next clock edge
  assign phase_factor_first_o = phase_factor_r;

  wire unused_inputs = sched_valid_i ^ wb_done_i;

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      phase_factor_r <= 1'b1;  // start in FACTOR_PHASE
      no_schedulable_nodes_r <= 1'b0;
    end else begin
      no_schedulable_nodes_r <= no_schedulable_nodes_i;

      if (phase_switch_pulse_o) begin
        phase_factor_r <= ~phase_factor_r;
      end
    end
  end

endmodule
