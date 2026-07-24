// gbp_pe_compute_subsystem.cc
// Functional tests for the new descriptor-driven compute subsystem.
// V0 supported path: OP_BELIEF with degree == 0 (prior-only SPM read).

#include <cstdint>
#include <cstdio>
#include <cmath>
#include <vector>

#include "verilated.h"
#include "Vgbp_pe_compute_subsystem_top.h"
#include "Vgbp_pe_compute_subsystem_top___024root.h"

static int error_count = 0;
static int test_count  = 0;
static uint64_t sim_cycle = 0;

struct SharedFpProfile {
  uint64_t cycles = 0;
  uint64_t physical_fma_lane_issues = 0;
  uint64_t extra_add_mul_lane_issues = 0;
  uint64_t max_same_cycle_demand = 0;
  uint64_t over_9_cycles = 0;
};
static SharedFpProfile shared_fp_profile;

static void check(bool condition, const char* msg) {
  test_count++;
  if (!condition) {
    error_count++;
    std::fprintf(stderr, "  [FAIL] %s\n", msg);
  } else {
    std::fprintf(stdout, "  [PASS] %s\n", msg);
  }
}

static uint32_t f2u(float f) {
  union { float f; uint32_t u; } c; c.f = f; return c.u;
}
static float u2f(uint32_t u) {
  union { float f; uint32_t u; } c; c.u = u; return c.f;
}

static void tick(Vgbp_pe_compute_subsystem_top* d) {
  d->clk = 0;
  d->eval();
  auto* root = d->rootp;
  const unsigned physical_fma = __builtin_popcount(unsigned(
      root->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_shared_fp_fabric__DOT__selected_fma_valid));
  const unsigned extra = __builtin_popcount(unsigned(
      root->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__core_aux_fma_req_valid));
  const unsigned aux_rsp = unsigned(
      root->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__core_aux_fma_rsp_valid);
  (void)aux_rsp;
  const unsigned total_demand = physical_fma;
  shared_fp_profile.cycles++;
  shared_fp_profile.physical_fma_lane_issues += physical_fma;
  shared_fp_profile.extra_add_mul_lane_issues += extra;
  if (total_demand > shared_fp_profile.max_same_cycle_demand)
    shared_fp_profile.max_same_cycle_demand = total_demand;
  shared_fp_profile.over_9_cycles += total_demand > 9;
  d->clk = 1; d->eval();
  ++sim_cycle;
}

static void clear_msg_bases(Vgbp_pe_compute_subsystem_top* d) {
  for (int i = 0; i < 4; i++) d->cmd_msg_bases_i[i] = 0;
}

static void set_msg_base(Vgbp_pe_compute_subsystem_top* d, int slot, uint32_t addr) {
  const int SPM_ADDR_W = 14;
  int bit = slot * SPM_ADDR_W;
  int word = bit / 32;
  int shift = bit % 32;
  uint32_t mask = (uint32_t(1) << SPM_ADDR_W) - 1;
  d->cmd_msg_bases_i[word] |= (addr & mask) << shift;
  if (shift + SPM_ADDR_W > 32) {
    d->cmd_msg_bases_i[word + 1] |= (addr & mask) >> (32 - shift);
  }
}

static void reset_dut(Vgbp_pe_compute_subsystem_top* d) {
  d->rst_n = 0;
  d->cmd_valid_i = 0;
  d->cmd_is_ba_factor_i = 0;
  d->cmd_stream_messages_i = 0;
  d->stream_msg_valid_i = 0;
  d->stream_msg_base_i = 0;
  d->stream_msg_nbeats_i = 0;
  d->spm_rd0_ready_i = 1;
  d->done_ready_i = 1;
  d->spm_backdoor_wr_valid_i = 0;
  clear_msg_bases(d);
  for (int i = 0; i < 5; i++) tick(d);
  d->rst_n = 1;
  for (int i = 0; i < 3; i++) tick(d);
}

static void spm_write_word(Vgbp_pe_compute_subsystem_top* d,
                           uint32_t addr, uint32_t data) {
  d->spm_backdoor_wr_addr_i  = addr;
  d->spm_backdoor_wr_data_i  = data;
  d->spm_backdoor_wr_valid_i = 1;
  tick(d);
  d->spm_backdoor_wr_valid_i = 0;
}

static uint32_t spm_read_word(Vgbp_pe_compute_subsystem_top* d, uint32_t addr) {
  d->spm_backdoor_rd_addr_i = addr;
  d->eval();
  uint64_t beat = d->spm_backdoor_rd_data_o;
  return (addr & 1) ? uint32_t(beat >> 32) : uint32_t(beat);
}

static int packed_count(int d) { return d * (d + 1) / 2; }
static int message_words(int d) { return d + packed_count(d); }
static int factor_static_words(int d) { return 2 * message_words(d) + d * d; }
static int factor_static_words_asym(int dim_i, int dim_o) {
  return 2 * message_words(dim_i) + dim_i * dim_o;
}
static int stream_stride_words(int words) { return ((words + 15) / 16) * 16; }
static int factor_static_stride_words(int d) { return stream_stride_words(factor_static_words(d)); }
static int factor_static_stride_words_asym(int dim_i, int dim_o) {
  return stream_stride_words(factor_static_words_asym(dim_i, dim_o));
}
static int factor_msg_stride_words(int d) { return stream_stride_words(message_words(d)); }
static int factor_state_words(int d) {
  return factor_static_stride_words(d) + 3 * factor_msg_stride_words(d);
}
static int factor_state_words_asym(int dim_i, int dim_o) {
  return factor_static_stride_words_asym(dim_i, dim_o) + 3 * factor_msg_stride_words(dim_i);
}
static int packed_index(int row, int col, int d) {
  return row * d - row * (row - 1) / 2 + (col - row);
}

static void identity_L_packed(int d, float* L) {
  int p = packed_count(d);
  for (int i = 0; i < p; i++) L[i] = 0.0f;
  for (int i = 0; i < d; i++) L[packed_index(i, i, d)] = 1.0f;
}

static void write_belief_prior(Vgbp_pe_compute_subsystem_top* d,
                               uint32_t base, int dim,
                               const float* eta,
                               const float* L_packed,
                               const float* mu_old) {
  int p = packed_count(dim);
  // Clear the first 16-word operand beat to avoid X propagation.
  for (int i = 0; i < 16; i++) spm_write_word(d, base + i, 0);
  uint32_t addr = base;
  for (int i = 0; i < dim; i++) spm_write_word(d, addr++, f2u(eta[i]));
  for (int i = 0; i < p;    i++) spm_write_word(d, addr++, f2u(L_packed[i]));
  for (int i = 0; i < dim; i++) spm_write_word(d, addr++, f2u(mu_old[i]));
}

static int issue_command_ex(Vgbp_pe_compute_subsystem_top* d,
                            uint32_t node_id, int is_factor, int dof, int adj_count,
                            uint32_t state_words, uint32_t state_base,
                            int neighbor_dof = 0) {
  d->cmd_valid_i        = 1;
  d->cmd_node_id_i      = node_id;
  d->cmd_is_factor_i    = is_factor;
  d->cmd_is_ba_factor_i = is_factor && neighbor_dof && neighbor_dof != dof;
  d->cmd_dof_i          = dof;
  d->cmd_adj_count_i    = adj_count;
  d->cmd_state_words_i  = state_words;
  d->cmd_state_base_i   = state_base;
  d->cmd_neighbor_dofs_i= neighbor_dof & 0xF;
  int wait_cycles = 0;
  while (!d->cmd_ready_o && wait_cycles < 5000) {
    tick(d);
    ++wait_cycles;
  }
  if (!d->cmd_ready_o) {
    const auto* root = d->rootp;
    std::fprintf(stderr,
        "  [FAIL] command 0x%x ready timeout: ba=%u policy=%u lin=%u "
        "jac=%u rot=%u deriv=%u huber=%u canonical=%u core=%u "
        "jac_div_req=%u\n",
        node_id,
        root->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__ba_state_r,
        root->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_ba_relinearize_policy__DOT__state_r,
        root->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_ba_linearization__DOT__state_r,
        root->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_ba_linearization__DOT__u_jacobian__DOT__state_r,
        root->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_ba_linearization__DOT__u_jacobian__DOT__u_rotation__DOT__state_r,
        root->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_ba_linearization__DOT__u_jacobian__DOT__u_rotation_derivative__DOT__state_r,
        root->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_ba_linearization__DOT__u_huber__DOT__state_r,
        root->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_ba_linearization__DOT__u_canonical__DOT__state_r,
        root->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__ba_core_state_r,
        root->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_ba_linearization__DOT__jac_div_req);
    d->cmd_valid_i = 0;
    ++error_count;
    return -1;
  }
  tick(d);
  d->cmd_valid_i = 0;
  return wait_cycles;
}

static void issue_stream_message(Vgbp_pe_compute_subsystem_top* d,
                                 uint32_t base, uint32_t nbeats) {
  d->stream_msg_valid_i = 1;
  d->stream_msg_base_i = base;
  d->stream_msg_nbeats_i = nbeats;
  int cycles = 0;
  while (!d->stream_msg_ready_o && cycles++ < 5000) tick(d);
  check(d->stream_msg_ready_o, "stream descriptor: ready");
  if (d->stream_msg_ready_o) {
    tick(d);
  }
  d->stream_msg_valid_i = 0;
}

static void issue_command(Vgbp_pe_compute_subsystem_top* d,
                          uint32_t node_id, int dof, int adj_count,
                          uint32_t state_words, uint32_t state_base) {
  issue_command_ex(d, node_id, 0, dof, adj_count, state_words, state_base);
}

static bool wait_done(Vgbp_pe_compute_subsystem_top* d, int max_cycles) {
  int cycles = 0;
  while (!d->done_valid_o && cycles < max_cycles) {
    tick(d);
    cycles++;
  }
  if (!d->done_valid_o) {
    const auto* r = d->rootp;
    std::fprintf(stderr,
        "  timeout state: core=%u cav=%u acc=%u brb=%u ldlt=%u "
        "aux_req=%02x aux_ready=%02x aux_rsp=%02x "
        "cav_idx=%u cav_base=%u cav_e=%u cav_n=%u cav_lanes=%02x cav_issue=%u "
        "ldlt_uop=%u wait=%u wait_uop=%u done=%u\n",
        r->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__state_r,
        r->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_cav__DOT__state_r,
        r->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_acc__DOT__state_r,
        r->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_brb__DOT__state_r,
        r->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__gen_internal_ldlt__DOT__u_ldlt__DOT__state_r,
        r->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__core_aux_fma_req_valid,
        r->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__core_aux_fma_req_ready,
        r->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__core_aux_fma_rsp_valid,
        r->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_cav__DOT__global_idx_r,
        r->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_cav__DOT__beat_base_r,
        r->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_cav__DOT__e_o,
        r->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_cav__DOT__scalars_in_beat,
        r->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_cav__DOT__lane_valid_w,
        r->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_cav__DOT__issue_wave_w,
        r->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__gen_internal_ldlt__DOT__u_ldlt__DOT__uop_r,
        r->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__gen_internal_ldlt__DOT__u_ldlt__DOT__wait_kind_r,
        r->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__gen_internal_ldlt__DOT__u_ldlt__DOT__wait_uop_r,
        r->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__gen_internal_ldlt__DOT__u_ldlt__DOT__fpu_wait_done);
  }
  return d->done_valid_o;
}

static bool float_eq(float a, float b, float eps = 0.02f) {
  return std::fabs(a - b) <= eps;
}

static void write_ba_snapshot(Vgbp_pe_compute_subsystem_top* d,
                              uint32_t base, int dim, const float* mean) {
  const int e = message_words(dim);
  const int words = e + dim;
  for (int i = 0; i < ((words + 15) / 16) * 16; ++i) {
    spm_write_word(d, base + i, 0);
  }
  for (int i = 0; i < dim; ++i) {
    spm_write_word(d, base + dim + packed_index(i, i, dim), f2u(1.0f));
    spm_write_word(d, base + e + i, f2u(mean[i]));
  }
}

static int test_ba_two_directed_messages(Vgbp_pe_compute_subsystem_top* d) {
  std::printf("\n=== Compute Subsystem: BA shared record, two directions ===\n");
  reset_dut(d);

  constexpr uint32_t factor_base = 0x400;
  constexpr uint32_t landmark_snapshot = 0x600;
  // A dim-6 compact mean can begin at an odd word address in the local SPM
  // (for example, after its 27-word packed information matrix).
  constexpr uint32_t camera_snapshot = 0x681;
  const float intrinsics[4] = {517.306408f, 516.469215f, 318.64304f, 255.313989f};
  const float camera[6] = {
      .41741678f, .05913809f, .08906686f,
      -.17701466f, .5149315f, .55290824f};
  const float landmark[3] = {.04606426f, -.03407480f, .84376311f};
  const float prediction[2] = {
      intrinsics[0] * .1f + intrinsics[2],
      intrinsics[1] * -.2f + intrinsics[3]};

  for (int i = 0; i < 4; ++i) spm_write_word(d, i, f2u(intrinsics[i]));
  spm_write_word(d, 6, f2u(0.44f));
  spm_write_word(d, 7, f2u(0.30f));
  for (int i = 0; i < 80; ++i) spm_write_word(d, factor_base + i, 0);
  spm_write_word(d, factor_base + 36, f2u(prediction[0] + 1.0f));
  spm_write_word(d, factor_base + 37, f2u(prediction[1] - 0.5f));
  spm_write_word(d, factor_base + 38, f2u(4.0f));
  spm_write_word(d, factor_base + 39, f2u(0.30f));
  spm_write_word(d, factor_base + 40, f2u(0.30f));
  write_ba_snapshot(d, camera_snapshot, 6, camera);
  write_ba_snapshot(d, landmark_snapshot, 3, landmark);

  clear_msg_bases(d);
  set_msg_base(d, 0, landmark_snapshot);
  set_msg_base(d, 1, camera_snapshot);
  const uint64_t pair_start_cycle = sim_cycle;
  issue_command_ex(d, 0x300, 1, 6, 2, 72, factor_base, 3);
  const uint64_t camera_accept_cycle = sim_cycle;

  // The one-entry BA FIFO must accept the complementary direction while the
  // first command still owns the nonlinear work bank.
  clear_msg_bases(d);
  set_msg_base(d, 0, camera_snapshot);
  set_msg_base(d, 1, landmark_snapshot);
  const int pair_accept_wait =
      issue_command_ex(d, 0x301, 1, 3, 2, 72, factor_base + 27, 6);
  const uint64_t landmark_accept_cycle = sim_cycle;
  check(!d->done_valid_o,
        "BA FIFO: complementary command accepted before first completion");
  check(pair_accept_wait == 0,
        "BA FIFO: complementary command accepted without scheduler stall");
  check(d->rootp->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__ba_pending_valid_r,
        "BA FIFO: complementary command retained while work bank is busy");
  check(d->rootp->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__ba_state_r != 0,
        "BA FIFO: first command is active when complement is retained");
  std::printf("  BA pair complementary accept wait=%d cycles\n", pair_accept_wait);

  // The complementary direction must leave the nonlinear work bank and enter
  // the reusable core bank before the first direction completes.
  bool prefetched_before_first_done = false;
  for (int cycles = 0; cycles < 10000 && !d->done_valid_o; ++cycles) {
    prefetched_before_first_done |=
        d->rootp->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__ba_core_prefetched_r;
    if (prefetched_before_first_done) break;
    tick(d);
  }
  check(prefetched_before_first_done,
        "BA core bank: complementary direction prefetched before first completion");
  check(d->rootp->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__ba_state_r == 0,
        "BA core bank: nonlinear work bank released after prefetch");

  bool camera_done = wait_done(d, 10000);
  const uint64_t camera_done_cycle = sim_cycle;
  check(camera_done, "BA 6->3: common-core completion");
  check(!d->rootp->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_fail_r,
        "BA 6->3: common core fail=0");
  check(!d->rootp->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_stream_error_r,
        "BA 6->3: common core stream_error=0");
  bool camera_finite = camera_done;
  bool camera_nonzero = false;
  for (int i = 0; i < message_words(6); ++i) {
    const float value = u2f(spm_read_word(d, factor_base + i));
    camera_finite &= std::isfinite(value);
    camera_nonzero |= std::fabs(value) > 1.0e-7f;
  }
  check(camera_finite && camera_nonzero, "BA 6->3: finite independent message writeback");
  check(spm_read_word(d, factor_base + 41) == 0,
        "BA 6->3: relinearization resets cache age");
  check(spm_read_word(d, factor_base + 42) == 1,
        "BA 6->3: relinearization creates one shared cache generation");
  check(spm_read_word(d, factor_base + 39) == f2u(0.30f) &&
        spm_read_word(d, factor_base + 40) == f2u(0.30f),
        "BA 6->3: relinearization restores undamped core coefficient");
  check(d->rootp->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__ba_intrinsics_valid_r,
        "BA 6->3: first full path caches intrinsics");
  const uint32_t cached_prediction0 = spm_read_word(d, factor_base + 52);
  check(std::isfinite(u2f(cached_prediction0)),
        "BA 6->3: projection cache persisted through common write engine");
  tick(d);

  bool landmark_done = wait_done(d, 10000);
  const uint64_t landmark_done_cycle = sim_cycle;
  check(landmark_done, "BA 3->6: common-core completion");
  check(!d->rootp->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_fail_r,
        "BA 3->6: common core fail=0");
  check(!d->rootp->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_stream_error_r,
        "BA 3->6: common core stream_error=0");
  bool landmark_finite = landmark_done;
  bool landmark_nonzero = false;
  for (int i = 0; i < message_words(3); ++i) {
    const float value = u2f(spm_read_word(d, factor_base + 27 + i));
    landmark_finite &= std::isfinite(value);
    landmark_nonzero |= std::fabs(value) > 1.0e-7f;
  }
  check(landmark_finite && landmark_nonzero,
        "BA 3->6: finite independent message writeback");
  check(spm_read_word(d, factor_base + 41) == 0,
        "BA 3->6: retained result does not age shared cache twice");
  check(spm_read_word(d, factor_base + 42) == 1,
        "BA 3->6: opposite direction reuses shared cache generation");
  check(spm_read_word(d, factor_base + 52) == cached_prediction0,
        "BA 3->6: cache hit preserves projection model");

  // Exercise the exact undamped-to-steady boundary through the complete SPM,
  // policy, command, and state-maintenance path. The retained model remains
  // valid because the variable means are unchanged.
  tick(d);
  spm_write_word(d, factor_base + 41, 5);
  clear_msg_bases(d);
  set_msg_base(d, 0, landmark_snapshot);
  set_msg_base(d, 1, camera_snapshot);
  issue_command_ex(d, 0x302, 1, 6, 2, 72, factor_base, 3);
  const bool steady_done = wait_done(d, 10000);
  check(steady_done, "BA damping: sixth factor update completes");
  check(spm_read_word(d, factor_base + 41) == 6,
        "BA damping: sixth update advances retained iteration count");
  check(spm_read_word(d, factor_base + 39) == f2u(0.44f) &&
        spm_read_word(d, factor_base + 40) == f2u(0.44f),
        "BA damping: sixth update persists steady core coefficient");
  // BA operands are emitted directly from the retained frontend bank. Its
  // wrapper descriptors must not leak through the SPM dispatcher afterward.
  tick(d);
  constexpr uint32_t belief_base = 0xf00;
  const float belief_eta[1] = {2.0f};
  const float belief_L[1] = {4.0f};
  const float belief_mu_old[1] = {0.0f};
  write_belief_prior(d, belief_base, 1, belief_eta, belief_L, belief_mu_old);
  issue_command(d, 0x306, 1, 0, 3, belief_base);
  const bool belief_done = wait_done(d, 10000);
  check(belief_done, "BA-to-variable: following belief completes");
  check(!d->rootp->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_stream_error_r,
        "BA-to-variable: no stale operand stream error");
  check(float_eq(u2f(spm_read_word(d, belief_base + 2)), 0.5f),
        "BA-to-variable: following belief uses its own prior");
  std::printf("  PERF BA pair setup_to_first_accept=%llu first_accept_to_done=%llu "
              "second_accept_to_done=%llu pair_accept_to_both_done=%llu\n",
              static_cast<unsigned long long>(camera_accept_cycle - pair_start_cycle),
              static_cast<unsigned long long>(camera_done_cycle - camera_accept_cycle),
              static_cast<unsigned long long>(landmark_done_cycle - landmark_accept_cycle),
              static_cast<unsigned long long>(landmark_done_cycle - camera_accept_cycle));
  return 0;
}

static int test_ba_invalid_geometry_drops_neutral_messages(
    Vgbp_pe_compute_subsystem_top* d) {
  std::printf("\n=== Compute Subsystem: BA invalid geometry drops neutral messages ===\n");
  reset_dut(d);

  constexpr uint32_t factor_base = 0x880;
  constexpr uint32_t landmark_snapshot = 0xa00;
  constexpr uint32_t camera_snapshot = 0xa80;
  const float intrinsics[4] = {517.306408f, 516.469215f, 318.64304f, 255.313989f};
  const float zero_camera[6] = {0};
  const float zero_landmark[3] = {0};

  for (int i = 0; i < 4; ++i) spm_write_word(d, i, f2u(intrinsics[i]));
  for (int i = 0; i < 80; ++i) spm_write_word(d, factor_base + i, 0);
  // Mark only the two output message slots, leaving cache metadata invalid.
  for (int i = 0; i < message_words(6) + message_words(3); ++i)
    spm_write_word(d, factor_base + i, 0xffffffffu);
  spm_write_word(d, factor_base + 36, f2u(1.0f));
  spm_write_word(d, factor_base + 37, f2u(1.0f));
  spm_write_word(d, factor_base + 38, f2u(4.0f));
  spm_write_word(d, factor_base + 39, f2u(0.4f));
  spm_write_word(d, factor_base + 40, f2u(0.4f));
  write_ba_snapshot(d, camera_snapshot, 6, zero_camera);
  write_ba_snapshot(d, landmark_snapshot, 3, zero_landmark);

  clear_msg_bases(d);
  set_msg_base(d, 0, landmark_snapshot);
  set_msg_base(d, 1, camera_snapshot);
  issue_command_ex(d, 0x303, 1, 6, 2, 72, factor_base, 3);
  bool camera_done = wait_done(d, 10000);
  check(camera_done, "BA invalid 6->3: completion after neutral writeback");
  check(d->done_node_id_o == 0x303, "BA invalid 6->3: done node id");
  check(d->done_is_factor_o == 1, "BA invalid 6->3: done is factor");
  for (int i = 0; i < message_words(6); ++i) {
    char label[96];
    std::snprintf(label, sizeof(label), "BA invalid 6->3: message[%d] is zero", i);
    check(spm_read_word(d, factor_base + i) == 0, label);
  }
  check(spm_read_word(d, factor_base + 42) == 0,
        "BA invalid 6->3: invalid model is not cached");

  clear_msg_bases(d);
  set_msg_base(d, 0, camera_snapshot);
  set_msg_base(d, 1, landmark_snapshot);
  issue_command_ex(d, 0x304, 1, 3, 2, 72, factor_base + 27, 6);
  bool landmark_done = wait_done(d, 10000);
  check(landmark_done, "BA invalid 3->6: completion after neutral writeback");
  check(d->done_node_id_o == 0x304, "BA invalid 3->6: done node id");
  check(d->done_is_factor_o == 1, "BA invalid 3->6: done is factor");
  for (int i = 0; i < message_words(3); ++i) {
    char label[96];
    std::snprintf(label, sizeof(label), "BA invalid 3->6: message[%d] is zero", i);
    check(spm_read_word(d, factor_base + 27 + i) == 0, label);
  }
  check(spm_read_word(d, factor_base + 42) == 0,
        "BA invalid 3->6: invalid model remains uncached");
  return 0;
}

static int test_ba_nonfinite_cavity_keeps_writeback_finite(
    Vgbp_pe_compute_subsystem_top* d) {
  std::printf("\n=== Compute Subsystem: BA non-finite cavity keeps writeback finite ===\n");
  reset_dut(d);

  constexpr uint32_t factor_base = 0xb00;
  constexpr uint32_t landmark_snapshot = 0xd00;
  constexpr uint32_t camera_snapshot = 0xd80;
  const float intrinsics[4] = {517.306408f, 516.469215f, 318.64304f, 255.313989f};
  const float camera[6] = {
      .41741678f, .05913809f, .08906686f,
      -.17701466f, .5149315f, .55290824f};
  const float landmark[3] = {.04606426f, -.03407480f, .84376311f};

  for (int i = 0; i < 4; ++i) spm_write_word(d, i, f2u(intrinsics[i]));
  for (int i = 0; i < 80; ++i) spm_write_word(d, factor_base + i, 0);
  spm_write_word(d, factor_base + 36, f2u(370.0f));
  spm_write_word(d, factor_base + 37, f2u(151.0f));
  spm_write_word(d, factor_base + 38, f2u(4.0f));
  write_ba_snapshot(d, camera_snapshot, 6, camera);
  write_ba_snapshot(d, landmark_snapshot, 3, landmark);
  // A malformed cavity is downstream of the geometry frontend. The shared
  // core may regularize it, but the committed factor message must stay finite.
  spm_write_word(d, landmark_snapshot, 0x7fc00000u);

  clear_msg_bases(d);
  set_msg_base(d, 0, landmark_snapshot);
  set_msg_base(d, 1, camera_snapshot);
  issue_command_ex(d, 0x305, 1, 6, 2, 72, factor_base, 3);
  bool done = wait_done(d, 10000);
  check(done, "BA non-finite cavity: common-core completion");
  for (int i = 0; i < message_words(6); ++i) {
    char label[96];
    std::snprintf(label, sizeof(label), "BA non-finite cavity: message[%d] is finite", i);
    check(std::isfinite(u2f(spm_read_word(d, factor_base + i))), label);
  }
  return 0;
}

// ============================================================
static int test_belief_dim1(Vgbp_pe_compute_subsystem_top* d) {
  std::printf("\n=== Compute Subsystem: belief dim=1 ===\n");
  reset_dut(d);
  int dim = 1;
  uint32_t node_id = 0x10;
  uint32_t base    = 0x100;
  float eta[1]     = {2.0f};
  float L[1]       = {3.0f};
  float mu_old[1]  = {0.0f};
  write_belief_prior(d, base, dim, eta, L, mu_old);

  issue_command(d, node_id, dim, 0, 3, base);

  bool ok = wait_done(d, 5000);
  check(ok, "dim1: done_valid_o asserted");
  if (!ok) return 1;

  check(d->done_node_id_o == node_id, "dim1: done_node_id");
  check(d->done_is_factor_o == 0,     "dim1: done_is_factor=0");
  check(d->batch_done_o,              "dim1: batch_done_o asserted");

  // Allow write_stream_engine to finish writing the result.
  for (int i = 0; i < 200; i++) tick(d);

  std::printf("  dim1 SPM @ 0x%03X:", base);
  for (int i = 0; i < 4; i++) std::printf(" %f", u2f(spm_read_word(d, base + i)));
  std::printf("\n");



  float mu_out = u2f(spm_read_word(d, base + 2));
  std::printf("  dim1: mu=%f (expected %f)\n", mu_out, 2.0f / 3.0f);
  check(float_eq(mu_out, 2.0f / 3.0f), "dim1: mu = eta / L");
  return error_count > 0 ? 1 : 0;
}

// ============================================================
static int test_belief_dim6(Vgbp_pe_compute_subsystem_top* d) {
  std::printf("\n=== Compute Subsystem: belief dim=6 ===\n");
  reset_dut(d);
  int dim = 6;
  uint32_t node_id = 0x12;
  uint32_t base    = 0x120;
  float eta[6] = {1.0f, 2.0f, 3.0f, 4.0f, 5.0f, 6.0f};
  float L_packed[packed_count(6)];
  identity_L_packed(dim, L_packed);
  float mu_old[6] = {0};
  write_belief_prior(d, base, dim, eta, L_packed, mu_old);

  issue_command(d, node_id, dim, 0, 33, base);
  bool ok = wait_done(d, 10000);
  check(ok, "dim6: done_valid_o asserted");
  if (!ok) return 1;

  check(d->done_node_id_o == node_id, "dim6: done_node_id");

  for (int i = 0; i < 200; i++) tick(d);

  int p = packed_count(dim);
  for (int i = 0; i < dim; i++) {
    float mu_out = u2f(spm_read_word(d, base + p + dim + i));
    char msg[64]; snprintf(msg, sizeof(msg), "dim6: mu[%d]=%g", i, mu_out);
    check(float_eq(mu_out, eta[i]), msg);
  }
  float residual = u2f(spm_read_word(d, base + p + dim + dim));
  std::printf("  dim6: residual=%f (expected 91.0)\n", residual);
  check(float_eq(residual, 91.0f, 0.5f), "dim6: residual = 91");
  return error_count > 0 ? 1 : 0;
}

// ============================================================
static int test_ba_variable_layout(Vgbp_pe_compute_subsystem_top* d,
                                   int dim, uint32_t state_words,
                                   uint32_t base, const char* name) {
  std::printf("\n=== Compute Subsystem: %s variable layout ===\n", name);
  reset_dut(d);

  const int e = message_words(dim);
  const int p = packed_count(dim);
  const uint32_t record_sentinel = 0x4f123456u;
  const uint32_t padding_sentinel = 0x4e654321u;
  std::vector<uint32_t> prior(e, 0);

  for (uint32_t i = 0; i <= state_words; ++i) {
    spm_write_word(d, base + i, record_sentinel);
  }

  for (int i = 0; i < dim; ++i) {
    prior[i] = f2u(float(i + 1));
  }
  for (int row = 0; row < dim; ++row) {
    for (int col = row; col < dim; ++col) {
      prior[dim + packed_index(row, col, dim)] =
          f2u(row == col ? 1.0f : 0.0f);
    }
  }
  for (int i = 0; i < e; ++i) {
    spm_write_word(d, base + uint32_t(i), prior[i]);
  }
  if (dim == 3) {
    spm_write_word(d, base + 21, padding_sentinel);
  }

  issue_command(d, 0x180u + uint32_t(dim), dim, 0, state_words, base);
  const uint64_t accept_cycle = sim_cycle;
  const bool ok = wait_done(d, 10000);
  const uint64_t done_cycle = sim_cycle;
  char label[128];
  std::snprintf(label, sizeof(label), "%s variable: completion", name);
  check(ok, label);
  if (!ok) return 1;

  for (int i = 0; i < e; ++i) {
    std::snprintf(label, sizeof(label), "%s variable: prior[%d] unchanged", name, i);
    check(spm_read_word(d, base + uint32_t(i)) == prior[i], label);
  }
  for (int i = 0; i < dim; ++i) {
    const uint32_t eta_raw = spm_read_word(d, base + uint32_t(e + i));
    const float eta = u2f(eta_raw);
    std::snprintf(label, sizeof(label),
                  "%s variable: belief eta[%d]=%g raw=0x%08x expected=%g",
                  name, i, eta, eta_raw, float(i + 1));
    check(float_eq(eta, float(i + 1)), label);
  }
  for (int i = 0; i < p; ++i) {
    const uint32_t expected = prior[dim + i];
    std::snprintf(label, sizeof(label), "%s variable: belief L[%d]", name, i);
    check(spm_read_word(d, base + uint32_t(e + dim + i)) == expected, label);
  }
  for (int i = 0; i < dim; ++i) {
    const float mean = u2f(spm_read_word(d, base + uint32_t(2 * e + i)));
    std::snprintf(label, sizeof(label), "%s variable: mean[%d]", name, i);
    check(float_eq(mean, float(i + 1)), label);
  }

  if (dim == 3) {
    check(spm_read_word(d, base + 21) == padding_sentinel,
          "landmark variable: padding word 21 unchanged");
  }
  std::snprintf(label, sizeof(label), "%s variable: word after record unchanged", name);
  check(spm_read_word(d, base + state_words) == record_sentinel, label);
  std::printf("  PERF BA %s variable accept_to_done=%llu\n", name,
              static_cast<unsigned long long>(done_cycle - accept_cycle));
  return 0;
}

// ============================================================
static int test_ba_variable_failed_solve_preserves_mean(
    Vgbp_pe_compute_subsystem_top* d) {
  std::printf("\n=== Compute Subsystem: failed BA variable solve ===\n");
  reset_dut(d);
  const uint32_t base = 0x260;
  const float old_mean[3] = {4.0f, 5.0f, 6.0f};

  for (int i = 0; i < 23; ++i) spm_write_word(d, base + uint32_t(i), 0);
  for (int i = 0; i < 3; ++i) {
    spm_write_word(d, base + uint32_t(i), f2u(float(i + 1)));
    spm_write_word(d, base + uint32_t(3 + packed_index(i, i, 3)), 0x7fc00000u);
    spm_write_word(d, base + uint32_t(18 + i), f2u(old_mean[i]));
  }
  spm_write_word(d, base + 21, 0x4e654321u);
  spm_write_word(d, base + 22, 0x4f123456u);

  issue_command(d, 0x193, 3, 0, 22, base);
  const bool ok = wait_done(d, 10000);
  check(ok, "failed BA variable: completion");
  if (!ok) return 1;

  for (int i = 0; i < 3; ++i) {
    char label[96];
    std::snprintf(label, sizeof(label),
                  "failed BA variable: mean[%d] preserved", i);
    check(spm_read_word(d, base + uint32_t(18 + i)) == f2u(old_mean[i]), label);
  }
  check(spm_read_word(d, base + 21) == 0x4e654321u,
        "failed BA variable: padding unchanged");
  check(spm_read_word(d, base + 22) == 0x4f123456u,
        "failed BA variable: word after record unchanged");
  return 0;
}

// ============================================================
static int test_spm_read_backpressure(Vgbp_pe_compute_subsystem_top* d) {
  std::printf("\n=== Compute Subsystem: SPM read backpressure ===\n");
  reset_dut(d);
  int dim = 1;
  uint32_t node_id = 0x20;
  uint32_t base    = 0x200;
  float eta[1]     = {2.0f};
  float L[1]       = {3.0f};
  float mu_old[1]  = {0.0f};
  write_belief_prior(d, base, dim, eta, L, mu_old);

  // Stall the SPM read port around command issue.
  d->spm_rd0_ready_i = 0;
  issue_command(d, node_id, dim, 0, 3, base);
  for (int i = 0; i < 10; i++) tick(d);

  // Release stall; compute should still complete.
  d->spm_rd0_ready_i = 1;
  bool ok = wait_done(d, 5000);
  check(ok, "backpressure: done_valid_o after stall release");
  if (ok) check(d->done_node_id_o == node_id, "backpressure: done_node_id");
  return error_count > 0 ? 1 : 0;
}

// ============================================================
static int test_done_backpressure_across_commit(Vgbp_pe_compute_subsystem_top* d) {
  std::printf("\n=== Compute Subsystem: completion backpressure across commit ===\n");
  reset_dut(d);
  constexpr int dim = 1;
  constexpr uint32_t node_id = 0x21;
  constexpr uint32_t base = 0x220;
  const float eta[1] = {2.0f};
  const float L[1] = {3.0f};
  const float mu_old[1] = {0.0f};
  write_belief_prior(d, base, dim, eta, L, mu_old);

  d->done_ready_i = 0;
  issue_command(d, node_id, dim, 0, 3, base);
  for (int i = 0; i < 5000 && !d->done_valid_o; ++i) tick(d);
  check(d->done_valid_o, "done backpressure: valid retained after write commit");
  check(d->done_node_id_o == node_id,
        "done backpressure: retained node_id matches command");
  check(!d->done_is_factor_o,
        "done backpressure: retained completion kind is variable");

  bool stable = d->done_valid_o;
  for (int i = 0; i < 32; ++i) {
    const uint32_t held_node_id = d->done_node_id_o;
    tick(d);
    stable &= d->done_valid_o && d->done_node_id_o == held_node_id
           && !d->done_is_factor_o;
  }
  check(stable, "done backpressure: valid and payload stable while stalled");

  d->done_ready_i = 1;
  tick(d);
  check(!d->done_valid_o, "done backpressure: exactly one completion consumed");
  for (int i = 0; i < 8; ++i) tick(d);
  check(!d->done_valid_o, "done backpressure: no duplicate completion");
  return error_count > 0 ? 1 : 0;
}

// ============================================================
static int test_reset_during_compute(Vgbp_pe_compute_subsystem_top* d) {
  std::printf("\n=== Compute Subsystem: reset during compute ===\n");
  reset_dut(d);
  int dim = 1;
  uint32_t node_id = 0x30;
  uint32_t base    = 0x300;
  float eta[1]     = {2.0f};
  float L[1]       = {3.0f};
  float mu_old[1]  = {0.0f};
  write_belief_prior(d, base, dim, eta, L, mu_old);

  issue_command(d, node_id, dim, 0, 3, base);
  for (int i = 0; i < 20; i++) tick(d);

  // Assert reset in flight
  d->rst_n = 0;
  for (int i = 0; i < 3; i++) tick(d);
  check(!d->done_valid_o, "reset: done cleared during reset");

  // Recover with a fresh command
  d->rst_n = 1;
  for (int i = 0; i < 3; i++) tick(d);

  uint32_t node_id2 = 0x31;
  uint32_t base2    = 0x310;
  write_belief_prior(d, base2, dim, eta, L, mu_old);
  issue_command(d, node_id2, dim, 0, 3, base2);
  bool ok = wait_done(d, 5000);
  check(ok, "reset: done after recovery");
  if (ok) check(d->done_node_id_o == node_id2, "reset: recovered node_id");
  return error_count > 0 ? 1 : 0;
}

// ============================================================
static int test_belief_degree1_dim1(Vgbp_pe_compute_subsystem_top* d) {
  std::printf("\n=== Compute Subsystem: belief degree-1 dim=1 ===\n");
  reset_dut(d);
  int dim = 1;
  uint32_t node_id = 0x13;
  uint32_t base    = 0x130;
  float eta[1]     = {2.0f};
  float L[1]       = {3.0f};
  float mu_old[1]  = {0.0f};
  write_belief_prior(d, base, dim, eta, L, mu_old);

  // Write message data at a separate factor-owned message slot.
  uint32_t msg_base = 0x1b0;
  spm_write_word(d, msg_base + 0, f2u(10.0f));  // message eta
  spm_write_word(d, msg_base + 1, f2u(5.0f));   // message L
  clear_msg_bases(d);
  set_msg_base(d, 0, msg_base);

  // adj_count=1 => degree-1 belief, reads one explicit message base.
  issue_command(d, node_id, dim, 1, 3, base);

  bool ok = wait_done(d, 5000);
  check(ok, "belief_deg1: done_valid_o asserted");
  if (!ok) {
    std::fprintf(stderr, "  BUG: degree-1 belief hangs — OST_BELIEF_MSG descriptor missing\n");
    return 1;
  }

  for (int i = 0; i < 200; i++) tick(d);

  // Combined: eta = 2 + 10 = 12, lam = 3 + 5 = 8, mu = 12/8 = 1.5
  float mu_out = u2f(spm_read_word(d, base + 2));
  std::printf("  belief_deg1: mu=%f (expected 1.5)\n", mu_out);
  check(float_eq(mu_out, 1.5f, 0.05f), "belief_deg1: mu = (eta_prior+eta_msg) / (L_prior+L_msg)");
  return 0;
}

// ============================================================
static int test_streamed_belief_degree9_dim1(Vgbp_pe_compute_subsystem_top* d) {
  std::printf("\n=== Compute Subsystem: streamed belief degree-9 dim=1 ===\n");
  reset_dut(d);
  const uint32_t node_id = 0x73;
  const uint32_t prior_base = 0x730;
  float eta[1] = {2.0f};
  float L[1] = {3.0f};
  float mu_old[1] = {0.0f};
  write_belief_prior(d, prior_base, 1, eta, L, mu_old);

  for (int message = 0; message < 9; message++) {
    uint32_t base = 0x780 + uint32_t(message * 0x20);
    for (int word = 0; word < 16; word++) spm_write_word(d, base + word, 0);
    spm_write_word(d, base + 0, f2u(float(message + 1)));
    spm_write_word(d, base + 1, f2u(1.0f));
  }

  d->cmd_stream_messages_i = 1;
  std::printf("  streamed degree-9 memory:");
  for (int message = 0; message < 9; message++) {
    std::printf(" (%g,%g)",
                u2f(spm_read_word(d, 0x780 + uint32_t(message * 0x20))),
                u2f(spm_read_word(d, 0x781 + uint32_t(message * 0x20))));
  }
  std::printf("\n");
  issue_command(d, node_id, 1, 9, 3, prior_base);
  // The control scheduler may present the next node immediately after the
  // command handshake. Streamed descriptors must retain the accepted op_id.
  d->cmd_node_id_i = node_id + 1;
  for (int message = 0; message < 9; message++) {
    issue_stream_message(d, 0x780 + uint32_t(message * 0x20), 1);
  }

  bool ok = false;
  for (int cycles = 0; cycles < 20000; cycles++) {
    tick(d);
    if (d->done_valid_o) { ok = true; break; }
  }
  check(ok, "streamed degree-9: done_valid_o asserted");
  if (!ok) return 1;
  for (int i = 0; i < 200; i++) tick(d);

  float mu_out = u2f(spm_read_word(d, prior_base + 2));
  // eta = 2 + sum(1..9) = 47, lambda = 3 + 9 = 12.
  std::printf("  streamed degree-9: eta=%f lambda=%f mu=%f (expected %f)\n",
              u2f(spm_read_word(d, prior_base + 0)),
              u2f(spm_read_word(d, prior_base + 1)), mu_out, 47.0f / 12.0f);
  check(float_eq(mu_out, 47.0f / 12.0f, 0.05f),
        "streamed degree-9: all dynamic messages accumulated");
  return 0;
}


// ============================================================
static int test_two_sequential_belief_dim1(Vgbp_pe_compute_subsystem_top* d) {
  std::printf("\n=== Compute Subsystem: two sequential belief dim=1 commands ===\n");
  reset_dut(d);

  int dim = 1;
  uint32_t node_a = 0x40;
  uint32_t base_a = 0x400;
  float eta_a[1] = {2.0f};
  float L_a[1] = {3.0f};
  float mu_old_a[1] = {0.0f};
  write_belief_prior(d, base_a, dim, eta_a, L_a, mu_old_a);

  uint32_t node_b = 0x50;
  uint32_t base_b = 0x500;
  float eta_b[1] = {8.0f};
  float L_b[1] = {4.0f};
  float mu_old_b[1] = {0.0f};
  write_belief_prior(d, base_b, dim, eta_b, L_b, mu_old_b);

  issue_command(d, node_a, dim, 0, 3, base_a);
  bool ok_a = wait_done(d, 5000);
  check(ok_a, "seq_belief: first done_valid_o asserted");
  if (ok_a) {
    check(d->done_node_id_o == node_a, "seq_belief: first done_node_id");
    check(d->done_is_factor_o == 0, "seq_belief: first done_is_factor=0");
  }
  for (int i = 0; i < 200; i++) tick(d);
  float mu_a = u2f(spm_read_word(d, base_a + 2));
  check(float_eq(mu_a, 2.0f / 3.0f), "seq_belief: first mu = eta / L");

  issue_command(d, node_b, dim, 0, 3, base_b);
  bool ok_b = wait_done(d, 5000);
  check(ok_b, "seq_belief: second done_valid_o asserted");
  if (ok_b) {
    check(d->done_node_id_o == node_b, "seq_belief: second done_node_id");
    check(d->done_is_factor_o == 0, "seq_belief: second done_is_factor=0");
  }
  for (int i = 0; i < 200; i++) tick(d);
  float mu_b = u2f(spm_read_word(d, base_b + 2));
  check(float_eq(mu_b, 2.0f), "seq_belief: second mu = eta / L");

  return error_count > 0 ? 1 : 0;
}

static void write_scalar_factor_input(Vgbp_pe_compute_subsystem_top* d,
                                      uint32_t base,
                                      float lambda, float eta) {
  for (int i = 0; i < factor_state_words(1); i++) spm_write_word(d, base + uint32_t(i), 0);

  // Full dim=1 factor state layout:
  //   static: eta_i, L_ii, L_io, old_eta_i, old_L_i
  //   cavity factor_o: eta_o, L_oo
  //   cavity belief_o: eta_o, L_oo
  //   old_to_o: eta_o, L_oo
  spm_write_word(d, base + 0, f2u(eta));
  spm_write_word(d, base + 1, f2u(lambda));
  spm_write_word(d, base + 2, f2u(1.0f));
  spm_write_word(d, base + 3, f2u(0.0f));
  spm_write_word(d, base + 4, f2u(0.0f));
  const uint32_t cav_factor_base = base + uint32_t(factor_static_stride_words(1));
  const uint32_t cav_belief_base = cav_factor_base + uint32_t(factor_msg_stride_words(1));
  const uint32_t old_to_o_base   = cav_belief_base + uint32_t(factor_msg_stride_words(1));
  spm_write_word(d, cav_factor_base + 0, f2u(1.0f));
  spm_write_word(d, cav_factor_base + 1, f2u(1.0f));
  spm_write_word(d, cav_belief_base + 0, f2u(1.0f));
  spm_write_word(d, cav_belief_base + 1, f2u(1.0f));
  spm_write_word(d, old_to_o_base + 0, f2u(0.0f));
  spm_write_word(d, old_to_o_base + 1, f2u(0.0f));
}

static void write_scalar_factor_input_custom(Vgbp_pe_compute_subsystem_top* d,
                                             uint32_t base,
                                             float eta_i,
                                             float L_ii,
                                             float L_io,
                                             float old_eta_i,
                                             float old_L_i,
                                             float cav_factor_eta,
                                             float cav_factor_L,
                                             float cav_belief_eta,
                                             float cav_belief_L,
                                             float old_to_o_eta,
                                             float old_to_o_L) {
  for (int i = 0; i < factor_state_words(1); i++) spm_write_word(d, base + uint32_t(i), 0);

  spm_write_word(d, base + 0, f2u(eta_i));
  spm_write_word(d, base + 1, f2u(L_ii));
  spm_write_word(d, base + 2, f2u(L_io));
  spm_write_word(d, base + 3, f2u(old_eta_i));
  spm_write_word(d, base + 4, f2u(old_L_i));

  const uint32_t cav_factor_base = base + uint32_t(factor_static_stride_words(1));
  const uint32_t cav_belief_base = cav_factor_base + uint32_t(factor_msg_stride_words(1));
  const uint32_t old_to_o_base   = cav_belief_base + uint32_t(factor_msg_stride_words(1));
  spm_write_word(d, cav_factor_base + 0, f2u(cav_factor_eta));
  spm_write_word(d, cav_factor_base + 1, f2u(cav_factor_L));
  spm_write_word(d, cav_belief_base + 0, f2u(cav_belief_eta));
  spm_write_word(d, cav_belief_base + 1, f2u(cav_belief_L));
  spm_write_word(d, old_to_o_base + 0, f2u(old_to_o_eta));
  spm_write_word(d, old_to_o_base + 1, f2u(old_to_o_L));
}

static int test_factor_dim1_nonzero_lio_golden(Vgbp_pe_compute_subsystem_top* d) {
  std::printf("\n=== Compute Subsystem: factor dim=1 nonzero L_io golden ===\n");
  reset_dut(d);

  const uint32_t node_id = 0x93;
  const uint32_t base = 0x1c00;

  const float eta_i = 3.0f;
  const float L_ii = 4.0f;
  const float L_io = 1.5f;
  const float old_eta_i = 0.0f;
  const float old_L_i = 0.0f;
  const float cav_factor_eta = 2.0f;
  const float cav_factor_L = 5.0f;
  const float cav_belief_eta = 1.0f;
  const float cav_belief_L = 3.0f;
  const float old_to_o_eta = 0.5f;
  const float old_to_o_L = 1.0f;

  write_scalar_factor_input_custom(d, base,
                                   eta_i, L_ii, L_io, old_eta_i, old_L_i,
                                   cav_factor_eta, cav_factor_L,
                                   cav_belief_eta, cav_belief_L,
                                   old_to_o_eta, old_to_o_L);

  issue_command_ex(d, node_id, 1, 1, 1, uint32_t(factor_state_words(1)), base);
  bool ok = wait_done(d, 10000);
  check(ok, "factor_dim1_lio: done_valid_o asserted");
  if (!ok) return 1;
  check(d->done_node_id_o == node_id, "factor_dim1_lio: done_node_id");
  check(d->done_is_factor_o == 1, "factor_dim1_lio: done_is_factor=1");
  check(!d->rootp->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_fail_r,
        "factor_dim1_lio: core fail=0");
  check(!d->rootp->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_stream_error_r,
        "factor_dim1_lio: stream_error=0");
  check(!d->rootp->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_nan_guard_r,
        "factor_dim1_lio: nan_guard=0");
  for (int i = 0; i < 200; i++) tick(d);

  const float cav_eta = cav_factor_eta + cav_belief_eta - old_to_o_eta;
  const float cav_L = cav_factor_L + cav_belief_L - old_to_o_L;
  const float solve_eta = cav_eta / cav_L;
  const float solve_L = L_io / cav_L;
  const float expected_eta = eta_i - L_io * solve_eta;
  const float expected_L = L_ii - L_io * solve_L;
  const float got_eta = u2f(spm_read_word(d, base + 0));
  const float got_L = u2f(spm_read_word(d, base + 1));

  std::printf("  got eta=%f L=%f expected eta=%f L=%f\n",
              got_eta, got_L, expected_eta, expected_L);
  check(std::fabs(got_eta - expected_eta) < 0.08f, "factor_dim1_lio: eta matches golden");
  check(std::fabs(got_L - expected_L) < 0.08f, "factor_dim1_lio: L matches golden");

  return error_count > 0 ? 1 : 0;
}

static void append_identity_message(std::vector<uint32_t>& out, int dim, float eta0) {
  for (int i = 0; i < dim; i++) out.push_back(f2u(i == 0 ? eta0 : 0.0f));
  for (int row = 0; row < dim; row++) {
    for (int col = row; col < dim; col++) {
      out.push_back(f2u((row == col) ? 1.0f : 0.0f));
    }
  }
}

static void write_words(Vgbp_pe_compute_subsystem_top* d,
                        uint32_t base,
                        const std::vector<uint32_t>& words) {
  for (uint32_t i = 0; i < words.size(); ++i) spm_write_word(d, base + i, words[i]);
}

static void write_identity_factor_input(Vgbp_pe_compute_subsystem_top* d,
                                        uint32_t base,
                                        int dim) {
  const int total_words = factor_state_words(dim);
  for (int i = 0; i < total_words + 16; i++) spm_write_word(d, base + uint32_t(i), 0);

  std::vector<uint32_t> static_stream;
  static_stream.reserve(factor_static_words(dim));

  // OST_MSG_STATIC:
  // eta_i=[1,0,...], L_ii=I, L_io=I dense, old_msg_to_i=0.
  append_identity_message(static_stream, dim, 1.0f);
  for (int r = 0; r < dim; r++) {
    for (int c = 0; c < dim; c++) {
      static_stream.push_back(f2u((r == c) ? 1.0f : 0.0f));
    }
  }
  for (int i = 0; i < message_words(dim); i++) static_stream.push_back(f2u(0.0f));
  write_words(d, base, static_stream);

  // Cavity factor_o and belief_o are both eta=[1,0,...], L=I.
  std::vector<uint32_t> cav;
  append_identity_message(cav, dim, 1.0f);
  const uint32_t cav_factor_base = base + uint32_t(factor_static_stride_words(dim));
  const uint32_t cav_belief_base = cav_factor_base + uint32_t(factor_msg_stride_words(dim));
  const uint32_t old_to_o_base   = cav_belief_base + uint32_t(factor_msg_stride_words(dim));
  write_words(d, cav_factor_base, cav);
  write_words(d, cav_belief_base, cav);

  // old_to_o = 0.
  std::vector<uint32_t> old_msg(message_words(dim), f2u(0.0f));
  write_words(d, old_to_o_base, old_msg);
}

static int check_factor_identity_output(Vgbp_pe_compute_subsystem_top* d,
                                        uint32_t base,
                                        int dim,
                                        const char* label) {
  int local_errors = 0;
  const int p = packed_count(dim);
  for (int i = 0; i < dim; i++) {
    float eta = u2f(spm_read_word(d, base + uint32_t(i)));
    char msg[96]; std::snprintf(msg, sizeof(msg), "%s: eta[%d]=0", label, i);
    int before = error_count;
    check(std::fabs(eta) < 0.08f, msg);
    local_errors += (error_count > before);
  }
  int idx = 0;
  for (int row = 0; row < dim; row++) {
    for (int col = row; col < dim; col++) {
      float L = u2f(spm_read_word(d, base + uint32_t(dim + idx)));
      float expected = (row == col) ? 0.5f : 0.0f;
      char msg[96]; std::snprintf(msg, sizeof(msg), "%s: L[%d,%d]", label, row, col);
      int before = error_count;
      check(std::fabs(L - expected) < 0.08f, msg);
      local_errors += (error_count > before);
      idx++;
    }
  }
  check(idx == p, "factor identity: checked packed L count");
  return local_errors;
}

static int check_factor_finite_output(Vgbp_pe_compute_subsystem_top* d,
                                      uint32_t base,
                                      int dim,
                                      const char* label) {
  int local_errors = 0;
  const int total = message_words(dim);
  for (int i = 0; i < total; i++) {
    float v = u2f(spm_read_word(d, base + uint32_t(i)));
    char msg[96]; std::snprintf(msg, sizeof(msg), "%s: output[%d] finite", label, i);
    int before = error_count;
    check(std::isfinite(v), msg);
    local_errors += (error_count > before);
  }
  return local_errors;
}

static int test_factor_dim3_full_static_layout(Vgbp_pe_compute_subsystem_top* d) {
  std::printf("\n=== Compute Subsystem: factor dim=3 full static layout ===\n");
  reset_dut(d);

  const int dim = 3;
  const uint32_t node_id = 0x91;
  const uint32_t base = 0x1000;
  write_identity_factor_input(d, base, dim);

  issue_command_ex(d, node_id, 1, dim, 1, uint32_t(factor_state_words(dim)), base);
  bool ok = wait_done(d, 10000);
  check(ok, "factor_dim3: done_valid_o asserted");
  if (!ok) return 1;
  check(d->done_node_id_o == node_id, "factor_dim3: done_node_id");
  check(d->done_is_factor_o == 1, "factor_dim3: done_is_factor=1");
  check(!d->rootp->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_fail_r,
        "factor_dim3: core fail=0");
  check(!d->rootp->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_stream_error_r,
        "factor_dim3: stream_error=0");
  check(!d->rootp->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_nan_guard_r,
        "factor_dim3: nan_guard=0");
  for (int i = 0; i < 300; i++) tick(d);

  return check_factor_identity_output(d, base, dim, "factor_dim3");
}

static int test_factor_dim6_full_static_layout(Vgbp_pe_compute_subsystem_top* d) {
  std::printf("\n=== Compute Subsystem: factor dim=6 full static layout ===\n");
  reset_dut(d);

  const int dim = 6;
  const uint32_t node_id = 0x92;
  const uint32_t base = 0x1800;
  write_identity_factor_input(d, base, dim);

  issue_command_ex(d, node_id, 1, dim, 1, uint32_t(factor_state_words(dim)), base);
  bool ok = wait_done(d, 20000);
  check(ok, "factor_dim6: done_valid_o asserted");
  if (!ok) return 1;
  check(d->done_node_id_o == node_id, "factor_dim6: done_node_id");
  check(d->done_is_factor_o == 1, "factor_dim6: done_is_factor=1");
  check(!d->rootp->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_fail_r,
        "factor_dim6: core fail=0");
  check(!d->rootp->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_stream_error_r,
        "factor_dim6: stream_error=0");
  check(!d->rootp->gbp_pe_compute_subsystem_top__DOT__u_dut__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_nan_guard_r,
        "factor_dim6: nan_guard=0");
  for (int i = 0; i < 500; i++) tick(d);

  return check_factor_finite_output(d, base, dim, "factor_dim6");
}

// ============================================================
static int test_two_sequential_factor_dim1(Vgbp_pe_compute_subsystem_top* d) {
  std::printf("\n=== Compute Subsystem: two sequential factor dim=1 commands ===\n");
  reset_dut(d);

  uint32_t node_a = 0x60;
  uint32_t base_a = 0x600;
  uint32_t node_b = 0x70;
  uint32_t base_b = 0x700;
  write_scalar_factor_input(d, base_a, 3.0f, 2.0f);
  write_scalar_factor_input(d, base_b, 4.0f, 8.0f);

  issue_command_ex(d, node_a, 1, 1, 1, uint32_t(factor_state_words(1)), base_a);
  bool ok_a = wait_done(d, 10000);
  check(ok_a, "seq_factor: first done_valid_o asserted");
  if (ok_a) {
    check(d->done_node_id_o == node_a, "seq_factor: first done_node_id");
    check(d->done_is_factor_o == 1, "seq_factor: first done_is_factor=1");
  }
  for (int i = 0; i < 200; i++) tick(d);

  issue_command_ex(d, node_b, 1, 1, 1, uint32_t(factor_state_words(1)), base_b);
  bool ok_b = wait_done(d, 10000);
  check(ok_b, "seq_factor: second done_valid_o asserted");
  if (ok_b) {
    check(d->done_node_id_o == node_b, "seq_factor: second done_node_id");
    check(d->done_is_factor_o == 1, "seq_factor: second done_is_factor=1");
  }
  for (int i = 0; i < 200; i++) tick(d);

  return error_count > 0 ? 1 : 0;
}


// ============================================================
static int test_two_sequential_belief_degree1_dim1(Vgbp_pe_compute_subsystem_top* d) {
  std::printf("\n=== Compute Subsystem: two sequential belief degree-1 dim=1 commands ===\n");
  reset_dut(d);

  int dim = 1;
  uint32_t node_a = 0x81;
  uint32_t base_a = 0x800;
  float eta_a[1] = {0.25f};
  float L_a[1] = {1.0f};
  float mu_old_a[1] = {0.0f};
  write_belief_prior(d, base_a, dim, eta_a, L_a, mu_old_a);
  uint32_t msg_a = 0x900;
  spm_write_word(d, msg_a + 0, f2u(-1.0f));
  spm_write_word(d, msg_a + 1, f2u(-0.5f));

  uint32_t node_b = 0x82;
  uint32_t base_b = 0x880;
  float eta_b[1] = {1.25f};
  float L_b[1] = {1.4f};
  float mu_old_b[1] = {0.0f};
  write_belief_prior(d, base_b, dim, eta_b, L_b, mu_old_b);
  uint32_t msg_b = 0x940;
  spm_write_word(d, msg_b + 0, f2u(-1.0f));
  spm_write_word(d, msg_b + 1, f2u(-0.5f));

  clear_msg_bases(d);
  set_msg_base(d, 0, msg_a);
  issue_command(d, node_a, dim, 1, 3, base_a);
  bool ok_a = wait_done(d, 5000);
  check(ok_a, "seq_belief_deg1: first done_valid_o asserted");
  if (ok_a) check(d->done_node_id_o == node_a, "seq_belief_deg1: first done_node_id");
  for (int i = 0; i < 200; i++) tick(d);

  clear_msg_bases(d);
  set_msg_base(d, 0, msg_b);
  issue_command(d, node_b, dim, 1, 3, base_b);
  bool ok_b = wait_done(d, 5000);
  check(ok_b, "seq_belief_deg1: second done_valid_o asserted");
  if (ok_b) check(d->done_node_id_o == node_b, "seq_belief_deg1: second done_node_id");
  for (int i = 0; i < 200; i++) tick(d);

  return error_count > 0 ? 1 : 0;
}


// ============================================================
static int test_belief_degree2_dim1(Vgbp_pe_compute_subsystem_top* d) {
  std::printf("\n=== Compute Subsystem: belief degree-2 dim=1 ===\n");
  reset_dut(d);
  int dim = 1;
  uint32_t node_id = 0x14;
  uint32_t base    = 0x140;
  float eta[1]     = {1.0f};
  float L[1]       = {2.0f};
  float mu_old[1]  = {0.0f};
  write_belief_prior(d, base, dim, eta, L, mu_old);

  uint32_t msg0 = 0x1c0;
  uint32_t msg1 = 0x1d0;
  spm_write_word(d, msg0 + 0, f2u(0.5f));
  spm_write_word(d, msg0 + 1, f2u(1.0f));
  spm_write_word(d, msg1 + 0, f2u(2.0f));
  spm_write_word(d, msg1 + 1, f2u(3.0f));
  clear_msg_bases(d);
  set_msg_base(d, 0, msg0);
  set_msg_base(d, 1, msg1);

  issue_command(d, node_id, dim, 2, 3, base);

  bool ok = wait_done(d, 5000);
  check(ok, "belief_deg2: done_valid_o asserted");
  if (!ok) return 1;
  for (int i = 0; i < 200; i++) tick(d);

  float eta_out = u2f(spm_read_word(d, base + 0));
  float lam_out = u2f(spm_read_word(d, base + 1));
  float mu_out = u2f(spm_read_word(d, base + 2));
  std::printf("  belief_deg2: eta=%f lambda=%f mu=%f (expected 3.5, 6.0, 0.5833)\n", eta_out, lam_out, mu_out);
  check(float_eq(eta_out, 3.5f, 0.05f), "belief_deg2: eta sum");
  check(float_eq(lam_out, 6.0f, 0.05f), "belief_deg2: lambda sum");
  check(float_eq(mu_out, 3.5f/6.0f, 0.05f), "belief_deg2: mu sum");
  return 0;
}

// ============================================================
int run_test(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* dut = new Vgbp_pe_compute_subsystem_top;

  std::printf("========================================\n");
  std::printf("gbp_pe_compute_subsystem functional tests\n");
  std::printf("========================================\n");

  int failures = 0;
  int start_err;

  start_err = error_count;
  test_belief_dim1(dut);
  failures += (error_count > start_err);

  start_err = error_count;
  test_belief_dim6(dut);
  failures += (error_count > start_err);

  start_err = error_count;
  test_ba_variable_layout(dut, 6, 60, 0x180, "camera");
  failures += (error_count > start_err);

  start_err = error_count;
  test_ba_variable_layout(dut, 3, 22, 0x200, "landmark");
  failures += (error_count > start_err);

  start_err = error_count;
  test_ba_variable_failed_solve_preserves_mean(dut);
  failures += (error_count > start_err);

  start_err = error_count;
  test_spm_read_backpressure(dut);
  failures += (error_count > start_err);

  start_err = error_count;
  test_done_backpressure_across_commit(dut);
  failures += (error_count > start_err);

  start_err = error_count;
  test_reset_during_compute(dut);
  failures += (error_count > start_err);

  start_err = error_count;
  test_belief_degree1_dim1(dut);
  failures += (error_count > start_err);

  start_err = error_count;
  test_streamed_belief_degree9_dim1(dut);
  failures += (error_count > start_err);

  start_err = error_count;
  test_belief_degree2_dim1(dut);
  failures += (error_count > start_err);

  start_err = error_count;
  test_two_sequential_belief_dim1(dut);
  failures += (error_count > start_err);

  start_err = error_count;
  test_two_sequential_belief_degree1_dim1(dut);
  failures += (error_count > start_err);

  start_err = error_count;
  test_two_sequential_factor_dim1(dut);
  failures += (error_count > start_err);

  start_err = error_count;
  test_factor_dim1_nonzero_lio_golden(dut);
  failures += (error_count > start_err);

  start_err = error_count;
  test_factor_dim3_full_static_layout(dut);
  failures += (error_count > start_err);

  start_err = error_count;
  test_factor_dim6_full_static_layout(dut);
  failures += (error_count > start_err);

  start_err = error_count;
  test_ba_two_directed_messages(dut);
  failures += (error_count > start_err);

  start_err = error_count;
  test_ba_invalid_geometry_drops_neutral_messages(dut);
  failures += (error_count > start_err);

  start_err = error_count;
  test_ba_nonfinite_cavity_keeps_writeback_finite(dut);
  failures += (error_count > start_err);

  std::printf("\n========================================\n");
  std::printf("Test Summary: %d tests, %d errors\n", test_count, error_count);
  const double shared_util = shared_fp_profile.cycles == 0
      ? 0.0
      : 100.0 * double(shared_fp_profile.physical_fma_lane_issues)
          / double(shared_fp_profile.cycles * 9);
  std::printf("Shared 9-lane use: cycles=%llu physical_fma_ops=%llu "
              "converted_add_mul_requests=%llu max_same_cycle=%llu over_9_cycles=%llu "
              "average_lane_util=%.2f%%\n",
              (unsigned long long)shared_fp_profile.cycles,
              (unsigned long long)shared_fp_profile.physical_fma_lane_issues,
              (unsigned long long)shared_fp_profile.extra_add_mul_lane_issues,
              (unsigned long long)shared_fp_profile.max_same_cycle_demand,
              (unsigned long long)shared_fp_profile.over_9_cycles,
              shared_util);
  if (error_count == 0)
    std::printf("ALL TESTS PASSED!\n");
  else
    std::printf("SOME TESTS FAILED!\n");
  std::printf("========================================\n");

  delete dut;
  return error_count > 0 ? 1 : 0;
}
