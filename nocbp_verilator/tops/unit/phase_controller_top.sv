// phase_controller_top.sv
// Unit test wrapper for phase_controller

module phase_controller_top (
    input  logic clk
    , input  logic rst_n
    , input  logic sched_valid_i
    , input  logic no_schedulable_nodes_i
    , input  logic wb_done_i
    , output logic phase_factor_first_o
    , output logic phase_switch_pulse_o
);

  phase_controller dut (
    .clk_i(clk)
    ,.rst_n_i(rst_n)
    ,.sched_valid_i(sched_valid_i)
    ,.no_schedulable_nodes_i(no_schedulable_nodes_i)
    ,.wb_done_i(wb_done_i)
    ,.phase_factor_first_o(phase_factor_first_o)
    ,.phase_switch_pulse_o(phase_switch_pulse_o)
  );

endmodule
