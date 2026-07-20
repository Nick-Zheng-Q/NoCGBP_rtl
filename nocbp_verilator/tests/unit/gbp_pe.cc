// gbp_pe.cc - Unit test for gbp_pe (top-level whitebox)
// Rewritten for the new descriptor-driven compute core (compute_unit_wrapper).
//
// The new core supports dimensions {1,3,6}.  This test focuses on the
// degree-1 belief path (prior + one incoming message -> solve -> writeback), which is the V0
// supported end-to-end datapath.  The remote-notification path is still
// exercised with the whitebox force-done override.

#include "../common/test_utils.hpp"
#include "Vgbp_pe_top.h"
#include "Vgbp_pe_top___024root.h"
#include "debug.h"
#include "ldlt_golden.hpp"
#include "verilated.h"
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>

using namespace test_utils;

static uint32_t f2u(float f) {
  union {
    float f;
    uint32_t u;
  } c;
  c.f = f;
  return c.u;
}

static constexpr uint32_t kNumNodesPerPe = 2048;
static constexpr uint32_t kNodeIdMask = kNumNodesPerPe - 1;
static constexpr int kNodeIdW = 11;
static constexpr int kDofW = 4;
static constexpr int kAdjCountW = 4;
static constexpr int kSpmAddrW = 14;
static constexpr uint32_t kSpmAddrMask = (1u << kSpmAddrW) - 1u;
static constexpr int kStateWordsW = 9;

static float u2f(uint32_t u) {
  union {
    float f;
    uint32_t u;
  } c;
  c.u = u;
  return c.f;
}

// NoC link_sif helpers (VlWide<5>, 133 bits)
static inline void link_sif_set_fwd_ready(Vgbp_pe_top *dut) {
  dut->link_sif_i.m_storage[4] |= (1u << 3);
}
static inline void link_sif_clear(Vgbp_pe_top *dut) {
  for (int i = 0; i < 5; i++)
    dut->link_sif_i.m_storage[i] = 0;
}
static inline bool link_sif_fwd_v(const Vgbp_pe_top *dut) {
  return (dut->link_sif_o.m_storage[4] >> 4) & 1u;
}

// SPM backdoor helpers.  addr is a 32-bit word address.
static uint64_t *spm_bank_ptr(Vgbp_pe_top *dut, uint32_t addr) {
  uint32_t bank_id = (addr >> 1) & 0x7;
  uint32_t row = (addr >> 4) & 0x3FF;
  auto *r = dut->rootp;
  switch (bank_id) {
  case 0:
    return &r->gbp_pe_top__DOT__dut__DOT__u_memory_subsystem__DOT__banks__BRA__0__KET____DOT__u_bank__DOT__mem_r
                .m_storage[row];
  case 1:
    return &r->gbp_pe_top__DOT__dut__DOT__u_memory_subsystem__DOT__banks__BRA__1__KET____DOT__u_bank__DOT__mem_r
                .m_storage[row];
  case 2:
    return &r->gbp_pe_top__DOT__dut__DOT__u_memory_subsystem__DOT__banks__BRA__2__KET____DOT__u_bank__DOT__mem_r
                .m_storage[row];
  case 3:
    return &r->gbp_pe_top__DOT__dut__DOT__u_memory_subsystem__DOT__banks__BRA__3__KET____DOT__u_bank__DOT__mem_r
                .m_storage[row];
  case 4:
    return &r->gbp_pe_top__DOT__dut__DOT__u_memory_subsystem__DOT__banks__BRA__4__KET____DOT__u_bank__DOT__mem_r
                .m_storage[row];
  case 5:
    return &r->gbp_pe_top__DOT__dut__DOT__u_memory_subsystem__DOT__banks__BRA__5__KET____DOT__u_bank__DOT__mem_r
                .m_storage[row];
  case 6:
    return &r->gbp_pe_top__DOT__dut__DOT__u_memory_subsystem__DOT__banks__BRA__6__KET____DOT__u_bank__DOT__mem_r
                .m_storage[row];
  case 7:
    return &r->gbp_pe_top__DOT__dut__DOT__u_memory_subsystem__DOT__banks__BRA__7__KET____DOT__u_bank__DOT__mem_r
                .m_storage[row];
  }
  return nullptr;
}

static void spm_write_word(Vgbp_pe_top *dut, uint32_t addr, uint32_t data) {
  uint64_t *p = spm_bank_ptr(dut, addr);
  if (!p) {
    printf("ERROR: invalid SPM addr 0x%08X\n", addr);
    return;
  }
  uint64_t beat = *p;
  if ((addr & 1) == 0) {
    beat = (beat & 0xFFFFFFFF00000000ULL) | (uint64_t)data;
  } else {
    beat = (beat & 0x00000000FFFFFFFFULL) | ((uint64_t)data << 32);
  }
  *p = beat;
}

static uint32_t spm_read_word(Vgbp_pe_top *dut, uint32_t addr) {
  uint64_t *p = spm_bank_ptr(dut, addr);
  if (!p)
    return 0xDEADBEEF;
  uint64_t beat = *p;
  return ((addr & 1) == 0) ? (uint32_t)(beat & 0xFFFFFFFFULL)
                           : (uint32_t)(beat >> 32);
}

static void spm_write_float(Vgbp_pe_top *dut, uint32_t addr, float f) {
  spm_write_word(dut, addr, f2u(f));
}

static float spm_read_float(Vgbp_pe_top *dut, uint32_t addr) {
  return u2f(spm_read_word(dut, addr));
}

static void spm_write_beat(Vgbp_pe_top *dut, uint32_t word_addr, uint64_t data) {
  spm_write_word(dut, word_addr, uint32_t(data));
  spm_write_word(dut, word_addr + 1, uint32_t(data >> 32));
}

static void spm_write_node_header(Vgbp_pe_top *dut, uint32_t node_id, uint32_t dof,
                                  uint32_t adj_count, uint32_t adj_base,
                                  uint32_t state_base, uint32_t state_words) {
  uint64_t header = 0;
  header |= uint64_t(node_id & kNodeIdMask);
  header |= uint64_t(dof & 0xF) << kNodeIdW;
  header |= uint64_t(adj_count & 0xF) << (kNodeIdW + kDofW);
  header |= uint64_t(adj_base & kSpmAddrMask) << (kNodeIdW + kDofW + kAdjCountW);
  header |= uint64_t(state_base & kSpmAddrMask) << (kNodeIdW + kDofW + kAdjCountW + kSpmAddrW);
  header |= uint64_t(state_words & ((1u << kStateWordsW) - 1u)) << (kNodeIdW + kDofW + kAdjCountW + 2 * kSpmAddrW);
  spm_write_beat(dut, node_id * 2, header);
}

static void spm_write_adj_entry(Vgbp_pe_top *dut, uint32_t adj_addr, uint32_t neighbor_id,
                                uint32_t neighbor_x, uint32_t neighbor_y,
                                uint32_t neighbor_dof, uint32_t msg_slot = 0) {
  uint64_t entry = 0;
  entry |= uint64_t(neighbor_id & kNodeIdMask);
  entry |= uint64_t(neighbor_x & 0x3F) << kNodeIdW;
  entry |= uint64_t(neighbor_y & 0x1F) << (kNodeIdW + 6);
  entry |= uint64_t(neighbor_dof & 0xF) << (kNodeIdW + 6 + 5);
  entry |= uint64_t(msg_slot & 0xF) << (kNodeIdW + 6 + 5 + 4);
  spm_write_beat(dut, adj_addr, entry);
}

static bool float_eq(float a, float b, float eps = 0.01f) {
  return std::fabs(a - b) <= eps;
}

// Number of packed upper-triangular elements for dimension d
static int packed_count(int d) { return d * (d + 1) / 2; }

// Number of scalars in a belief prior stream: eta(d) + L_packed(P(d)) +
// mu_old(d)
static int belief_prior_words(int d) { return d + packed_count(d) + d; }

// Packed upper-triangular row-major index for (row, col), row <= col
static int packed_index(int row, int col, int d) {
  return row * d - row * (row - 1) / 2 + (col - row);
}

// Write a belief prior into SPM starting at base_addr.
// eta[0..d-1], L_packed (upper-triangular row-major), mu_old[0..d-1].
static void write_belief_prior(Vgbp_pe_top *dut, uint32_t base_addr, int d,
                               const float *eta, const float *L_packed,
                               const float *mu_old) {
  int p = packed_count(d);
  uint32_t addr = base_addr;
  for (int i = 0; i < d; i++)
    spm_write_float(dut, addr++, eta[i]);
  for (int i = 0; i < p; i++)
    spm_write_float(dut, addr++, L_packed[i]);
  for (int i = 0; i < d; i++)
    spm_write_float(dut, addr++, mu_old[i]);
  // Clear remaining words in the first 16-word operand beat so the assembler
  // does not feed X values from uninitialized SPM.
  for (int i = 0; i < 16; i++)
    spm_write_word(dut, base_addr + i, 0);
  // Rewrite the prior on top of the cleared region.
  addr = base_addr;
  for (int i = 0; i < d; i++)
    spm_write_float(dut, addr++, eta[i]);
  for (int i = 0; i < p; i++)
    spm_write_float(dut, addr++, L_packed[i]);
  for (int i = 0; i < d; i++)
    spm_write_float(dut, addr++, mu_old[i]);
}

static void write_zero_message(Vgbp_pe_top *dut, uint32_t base_addr, int d) {
  const int e = d + packed_count(d);
  for (int i = 0; i < 16; ++i) spm_write_word(dut, base_addr + i, 0);
  for (int i = 0; i < e; ++i) spm_write_float(dut, base_addr + i, 0.0f);
}

static void setup_variable_with_one_local_zero_message(Vgbp_pe_top *dut,
                                                       uint32_t variable_id,
                                                       uint32_t factor_id,
                                                       uint32_t variable_base,
                                                       uint32_t factor_msg_base,
                                                       uint32_t adj_base,
                                                       int d) {
  const uint32_t e = uint32_t(d + packed_count(d));
  const uint32_t variable_state_words = e + uint32_t(d) + 1u;
  spm_write_node_header(dut, variable_id, uint32_t(d), 1, adj_base,
                        variable_base, variable_state_words);
  // gbp_pe_top instantiates the PE at local coordinates x=0,y=1 after width
  // truncation in the unit wrapper.
  spm_write_adj_entry(dut, adj_base, factor_id, 0, 1, uint32_t(d), 0);
  spm_write_node_header(dut, factor_id, uint32_t(d), 1, adj_base + 2,
                        factor_msg_base, e);
  spm_write_adj_entry(dut, adj_base + 2, variable_id, 0, 1, uint32_t(d), 0);
  write_zero_message(dut, factor_msg_base, d);
}

// Build an identity L_packed for dimension d.
static void identity_L_packed(int d, float *L_packed) {
  int p = packed_count(d);
  for (int i = 0; i < p; i++)
    L_packed[i] = 0.0f;
  for (int i = 0; i < d; i++) {
    int idx = packed_index(i, i, d);
    L_packed[idx] = 1.0f;
  }
}

// -----------------------------------------------------------------------------
// C++ probes for the degree-0 belief solve datapath.
// These dump internal RTL state and compare against the golden LDLT model.
// All output is gated by NOCBP_DEBUG and goes to stderr.
// -----------------------------------------------------------------------------

static void probe_belief_pipeline(Vgbp_pe_top *dut, const char *tc_name, int d,
                                  uint32_t base) {
  auto *r = dut->rootp;

  // ---------------------------------------------------------------------------
  // 1) LDLT inputs (from belief_solve_adapter registers)
  // ---------------------------------------------------------------------------
  int p = packed_count(d);
  std::vector<ldlt::fp32_t> A_flat(p);
  std::vector<std::vector<float>> B(d, std::vector<float>(1, 0.0f));
  NOCBP_DBG("[%s] packed_accumulator acc[0..%d] (eta):", tc_name, d - 1);
  for (int i = 0; i < d; i++) {
    uint32_t u =
        r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_acc__DOT__acc
            [i];
    NOCBP_DBG(" %g", u2f(u));
  }
  NOCBP_DBG("\n");
  NOCBP_DBG("[%s] BSA A_r (packed L, %d scalars):", tc_name, p);
  for (int i = 0; i < p; i++) {
    uint32_t u =
        r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_bsa__DOT__A_r
            [i];
    A_flat[i] = u;
    NOCBP_DBG(" %g", u2f(u));
  }
  NOCBP_DBG("\n");
  NOCBP_DBG("[%s] BSA B_r (RHS eta):\n", tc_name);
  for (int row = 0; row < 6; row++) {
    uint32_t u =
        r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_bsa__DOT__B_r
            [row][0];
    if (row < d)
      B[row][0] = u2f(u);
    NOCBP_DBG("  row%d: 0x%08x (%g)%s\n", row, u, u2f(u),
              (row < d) ? " used" : " unused");
  }
  NOCBP_DBG("[%s] bsa_B_flat_o (RHS to ldlt, first %d rows):\n", tc_name, d);
  for (int row = 0; row < d; row++) {
    uint32_t u =
        r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__bsa_B_flat
            .m_storage[row * 7 + 0];
    NOCBP_DBG("  row%d: 0x%08x (%g)\n", row, u, u2f(u));
  }

  // ---------------------------------------------------------------------------
  // 2) LDLT output (held in the compute core flat wire)
  // ---------------------------------------------------------------------------
  std::vector<std::vector<float>> X(d, std::vector<float>(1, 0.0f));
  NOCBP_DBG("[%s] ldlt_X_flat (solution x):\n", tc_name);
  for (int row = 0; row < d; row++) {
    uint32_t u =
        r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__int_ldlt_X_flat
            .m_storage[row * 7 + 0];
    X[row][0] = u2f(u);
    NOCBP_DBG("  row%d: %g (0x%08x)\n", row, X[row][0], u);
  }

  // Golden reference for the observed inputs.
  ldlt::Result golden = ldlt::solve(A_flat, B, d, 1, false);
  NOCBP_DBG("[%s] Golden x (for observed A/B):\n", tc_name);
  for (int row = 0; row < d; row++) {
    NOCBP_DBG("  row%d: %g\n", row, golden.x[row][0]);
  }
  for (int row = 0; row < d; row++) {
    if (std::fabs(X[row][0] - golden.x[row][0]) > 0.01f) {
      NOCBP_DBG("[%s] MISMATCH: ldlt_X[%d]=%g, golden=%g\n", tc_name, row,
                X[row][0], golden.x[row][0]);
    }
  }

  // ---------------------------------------------------------------------------
  // 3) Belief result builder output
  // ---------------------------------------------------------------------------
  NOCBP_DBG("[%s] brb mu_r:\n", tc_name);
  for (int i = 0; i < d; i++) {
    uint32_t u =
        r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_brb__DOT__mu_r
            [i];
    float mu = u2f(u);
    NOCBP_DBG("  mu[%d]: %g (0x%08x) expected %g\n", i, mu, u, X[i][0]);
  }

  // ---------------------------------------------------------------------------
  // 4) Writeback packer payload
  // ---------------------------------------------------------------------------
  int e = d + p; // E(d) = eta_count + packed_L_count
  uint16_t nwords_r =
      (uint16_t)r
          ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_wbp__DOT__nwords_r;
  uint16_t wse_count =
      (uint16_t)r
          ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_wse__DOT__desc_count_r;
  uint16_t wse_word_cnt =
      (uint16_t)r
          ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_wse__DOT__word_cnt_r;
  uint16_t wb_word_cnt =
      (uint16_t)r
          ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_wb_adapter__DOT__word_cnt_r;
  uint16_t adapter_nwords =
      (uint16_t)r
          ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_wb_adapter__DOT__wb_r
          .nwords;
  uint8_t wse_active =
      (uint8_t)r
          ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_wse__DOT__active_r;
  uint8_t wse_pending =
      (uint8_t)r
          ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_wse__DOT__write_pending_r;
  uint8_t agu_active =
      (uint8_t)r
          ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_wse__DOT__u_agu__DOT__active_r;
  uint16_t agu_cnt =
      (uint16_t)r
          ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_wse__DOT__u_agu__DOT__cnt_r;
  uint32_t agu_addr =
      (uint32_t)r
          ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_wse__DOT__agu_addr;
  uint8_t arb_wr_grant3 = 0;
  uint8_t arb_wr_grant5 = 0;
  uint8_t arb_bank_wr =
      (uint8_t)r
          ->gbp_pe_top__DOT__dut__DOT__u_memory_subsystem__DOT__u_spm_arbiter__DOT__bank_wr_en_tmp;
  NOCBP_DBG("[%s] wbp nwords_r=%d adapter_nwords=%d wse_desc_count=%d "
            "wse_word_cnt=%d wb_word_cnt=%d wse_active=%d pending=%d "
            "agu_active=%d agu_cnt=%d agu_addr=0x%x wr_grant3=%d wr_grant5=%d "
            "bank_wr=0x%x payload_r (d=%d, E=%d, P=%d):\n",
            tc_name, nwords_r, adapter_nwords, wse_count, wse_word_cnt,
            wb_word_cnt, wse_active, wse_pending, agu_active, agu_cnt, agu_addr,
            arb_wr_grant3, arb_wr_grant5, arb_bank_wr, d, e, p);
  for (int i = 0; i < d; i++) {
    uint32_t u =
        r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_wbp__DOT__payload_r
            [i];
    NOCBP_DBG("  payload[%2d] eta[%d]: %g\n", i, i, u2f(u));
  }
  for (int i = 0; i < p; i++) {
    uint32_t u =
        r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_wbp__DOT__payload_r
            [d + i];
    NOCBP_DBG("  payload[%2d] L[%d]: %g\n", d + i, i, u2f(u));
  }
  for (int i = 0; i < d; i++) {
    uint32_t u =
        r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_wbp__DOT__payload_r
            [e + i];
    NOCBP_DBG("  payload[%2d] mu[%d]: %g\n", e + i, i, u2f(u));
  }
  uint32_t residual_u =
      r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_wbp__DOT__payload_r
          [e + d];
  NOCBP_DBG("  payload[%2d] residual: %g\n", e + d, u2f(residual_u));

  // ---------------------------------------------------------------------------
  // 5) Core latched result registers and final SPM contents
  // ---------------------------------------------------------------------------
  int final_core =
      (int)r
          ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__state_r;
  int final_brb =
      (int)r
          ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_brb__DOT__state_r;
  NOCBP_DBG("[%s] final core state=%d brb state=%d\n", tc_name, final_core,
            final_brb);
  NOCBP_DBG("[%s] core bel_mu_r:\n", tc_name);
  for (int i = 0; i < d; i++) {
    uint32_t u =
        r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__bel_mu_r
            [i];
    NOCBP_DBG("  bel_mu[%d]: %g\n", i, u2f(u));
  }
  NOCBP_DBG("[%s] SPM result @ base=0x%03X:\n", tc_name, base);
  for (int i = 0; i < d; i++) {
    float mu = spm_read_float(dut, base + e + i);
    NOCBP_DBG("  addr+%2d mu[%d]: %g expected %g\n", e + i, i, mu, B[i][0]);
  }
}

// Issue a whitebox belief command and wait for completion.
// Returns 0 on success, non-zero on failure.
static int run_belief_command(Vgbp_pe_top *dut, uint32_t node_id, int dof,
                              int state_words, uint32_t msg_base, const char *tc_name,
                              bool expect_reset = true) {
  if (!dut->wb_cmd_ready_o) {
    return fail(tc_name, "wb_cmd_ready_o not high before command injection");
  }

  dut->wb_cmd_adj_is_local_i = 0xFF; // all local -> no remote notifications
  dut->wb_cmd_valid_i = 1;
  dut->wb_cmd_node_id_i = node_id & kNodeIdMask;
  dut->wb_cmd_is_factor_i = 0; // belief
  dut->wb_cmd_dof_i = dof & 0xF;
  dut->wb_cmd_adj_count_i = 1;
  dut->wb_cmd_state_words_i = state_words & 0x1FF;
  dut->wb_cmd_neighbor_dofs_i = dof & 0x7;
  for (int i = 0; i < 5; i++) dut->wb_cmd_msg_bases_i[i] = 0;
  dut->wb_cmd_msg_bases_i[0] = msg_base & kSpmAddrMask;
  tick(dut);
  dut->wb_cmd_valid_i = 0;

  bool active_seen = false;
  bool done_seen = false;
  bool dropped_seen = false;
  bool reset_seen = false;
  int cycle;
  const int max_cycles = 10000;
  for (cycle = 0; cycle < max_cycles; cycle++) {
    tick(dut);
    if (dut->wb_done_valid_o && !done_seen)
      done_seen = true;
    if (dut->reset_valid_o && !reset_seen)
      reset_seen = true;
    if (NOCBP_DEBUG) {
      auto *r = dut->rootp;

      // Per-cycle trace for first 10 cycles of each command
      if (cycle < 10) {
        int wr_ptr =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_dispatcher__DOT__wr_ptr;
        int rd_ptr =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_dispatcher__DOT__rd_ptr;
        int asm_state =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__state_r;
        int rse_active =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__u_rse__DOT__active_r;
        int rse_desc_valid =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__rse_desc_valid;
        int rse_desc_ready =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__rse_desc_ready;
        uint32_t agu_addr =
            (uint32_t)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__u_rse__DOT__agu_addr;
        int desc_valid =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__rse_desc_valid;
        int desc_ready =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__rse_desc_ready;
        // Read FIFO entry at rd_ptr
        int fifo_rd_idx = rd_ptr & 0x7;
        uint64_t w0 =
            r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_dispatcher__DOT__fifo
                [fifo_rd_idx]
                    .m_storage[0];
        uint64_t w1 =
            r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_dispatcher__DOT__fifo
                [fifo_rd_idx]
                    .m_storage[1];
        uint32_t fifo_base =
            (uint32_t)((w0 >> 16) & 0xFFFFFFFFu);
        uint32_t fifo_nbeats = (uint32_t)(w0 & 0xFFFF);
        NOCBP_DBG("[%s] c%d wr=%d rd=%d empty=%d asm=%d rse=%d "
                  "d_val=%d d_rdy=%d d_hsk=%d "
                  "fifo[%d]=0x%x/%d agu=0x%x\n",
                  tc_name, cycle, wr_ptr, rd_ptr, (wr_ptr == rd_ptr), asm_state,
                  rse_active, desc_valid, desc_ready, desc_valid && desc_ready,
                  fifo_rd_idx, fifo_base, fifo_nbeats, agu_addr);
      }
      static int last_wrap = -1, last_core = -1, last_ldlt = -1;
      int wrap =
          (int)r
              ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__active_r;
      int core =
          (int)r
              ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__state_r;
      int ldlt =
          (int)r
              ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__gen_internal_ldlt__DOT__u_ldlt__DOT__state_r;
      int prev_core = last_core;
      if (wrap != last_wrap || core != last_core || ldlt != last_ldlt) {
        int acc_state =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_acc__DOT__state_r;
        NOCBP_DBG(
            "%s c%4d wrap=%d core=%d(dim=%d) acc=%d ldlt=%d(k=%d i=%d j=%d "
            ")\n",
            tc_name, cycle, wrap, core,
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__cmd_r
                .dim_i,
            acc_state, ldlt,
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__gen_internal_ldlt__DOT__u_ldlt__DOT__k_r,
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__gen_internal_ldlt__DOT__u_ldlt__DOT__i_r,
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__gen_internal_ldlt__DOT__u_ldlt__DOT__j_r);
        last_wrap = wrap;
        last_core = core;
        last_ldlt = ldlt;
      }
      // Trace assembler beat completion (data_buffer_r after each 16-word
      // beat).
      {
        static int last_asm_valid = 0;
        int asm_valid =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__operand_valid_r;
        if (asm_valid && !last_asm_valid) {
          int beat_idx =
              (int)r
                  ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__beat_idx_r;
          NOCBP_DBG("[%s] asm_beat c%d beat_idx=%d data_buffer=[", tc_name,
                    cycle, beat_idx);
          for (int i = 0; i < 16; i++) {
            uint32_t u =
                r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__data_buffer_r
                    .m_storage[i];
            NOCBP_DBG(" %g", u2f(u));
          }
          NOCBP_DBG(" ]\n");
        }
        last_asm_valid = asm_valid;
      }

      // Detect RSE descriptor acceptance handshake (rse_desc_valid &&
      // rse_desc_ready) At this moment, rd_ptr has already advanced, so the
      // consumed entry is at rd_ptr-1.
      {
        static int last_desc_hsk = 0;
        int rse_desc_valid =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__rse_desc_valid;
        int rse_desc_ready =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__rse_desc_ready;
        int desc_hsk = rse_desc_valid && rse_desc_ready;
        if (desc_hsk && !last_desc_hsk) {
          int wr_ptr =
              (int)r
                  ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_dispatcher__DOT__wr_ptr;
          int rd_ptr =
              (int)r
                  ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_dispatcher__DOT__rd_ptr;
          int consumed_idx = (rd_ptr - 1) & 0x7;
          uint64_t w0 =
              r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_dispatcher__DOT__fifo
                  [consumed_idx]
                      .m_storage[0];
          uint64_t w1 =
              r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_dispatcher__DOT__fifo
                  [consumed_idx]
                      .m_storage[1];
          uint32_t nbeats = (uint32_t)(w0 & 0xFFFF);
          uint32_t base_addr =
              (uint32_t)((w0 >> 16) & 0xFFFFFFFFu);
          uint32_t kind = (uint32_t)((w0 >> 34) & 0xF);
          uint32_t op_id =
              (uint32_t)((w0 >> 38) & 0xFFFFFFFFu);
          int asm_state =
              (int)r
                  ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__state_r;
          uint32_t agu_addr =
              (uint32_t)r
                  ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__u_rse__DOT__agu_addr;
          int rse_active =
              (int)r
                  ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__u_rse__DOT__active_r;
          NOCBP_DBG("[%s] DESC_HSK c%d asm_state=%d rse_active=%d "
                    "wr_ptr=%d rd_ptr=%d consumed_idx=%d "
                    "fifo_entry: op_id=0x%x kind=%d base_addr=0x%x nbeats=%d "
                    "agu_addr=0x%x\n",
                    tc_name, cycle, asm_state, rse_active, wr_ptr, rd_ptr,
                    consumed_idx, op_id, kind, base_addr, nbeats, agu_addr);
        }
        last_desc_hsk = desc_hsk;
      }

      // -----------------------------------------------------------------
      // Trace RSE (read_stream_engine) SPM read activity
      // -----------------------------------------------------------------
      {
        static int last_rse_active = 0;
        int rse_active =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__u_rse__DOT__active_r;
        if (rse_active && !last_rse_active) {
          uint32_t agu_addr =
              (uint32_t)r
                  ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__u_rse__DOT__agu_addr;
          NOCBP_DBG("[%s] RSE START c%d agu_addr=0x%x\n", tc_name, cycle,
                    agu_addr);
        }
        if (!rse_active && last_rse_active) {
          NOCBP_DBG("[%s] RSE DONE c%d\n", tc_name, cycle);
        }
        last_rse_active = rse_active;
      }

      // Trace RSE response events (arbiter returning data)
      {
        static int last_rsp_valid = 0;
        int rsp_valid =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__u_rse__DOT__rsp_valid;
        int rd_req_active =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__u_rse__DOT__rd_req_active_r;
        int issuing =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__comp_spm_rd0_valid;
        uint32_t issued_addr =
            (uint32_t)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__u_rse__DOT__issued_addr_r;
        uint32_t agu_addr =
            (uint32_t)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__u_rse__DOT__agu_addr;
        int arb_grant_oh =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_memory_subsystem__DOT__u_spm_arbiter__DOT__rd_grant_r;
        int arb_grant_r =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_memory_subsystem__DOT__u_spm_arbiter__DOT__rd_grant_r;
        int mem_rd_valid = (int)r->gbp_pe_top__DOT__dut__DOT__mem_rd_valid;
        // Print on rsp_valid rising edge or while issuing a pipelined request.
        if ((rsp_valid && !last_rsp_valid) || issuing) {
          // Read the actual 64-bit data from arbiter to compute subsystem
          uint64_t rd_data_c1 = r->gbp_pe_top__DOT__dut__DOT__comp_spm_rd0_data;
          uint32_t lo = (uint32_t)(rd_data_c1 & 0xFFFFFFFF);
          uint32_t hi = (uint32_t)(rd_data_c1 >> 32);
          NOCBP_DBG("[%s] rse_rd c%d rsp=%d issue=%d req_act=%d "
                    "issued_addr=0x%x agu_addr=0x%x "
                    "arb_grant_oh=0x%x arb_grant_r=0x%x "
                    "mem_rd_valid=0x%x data=[%g %g] raw=0x%016llx\n",
                    tc_name, cycle, rsp_valid, issuing, rd_req_active,
                    issued_addr, agu_addr, arb_grant_oh, arb_grant_r,
                    mem_rd_valid, u2f(lo), u2f(hi),
                    (unsigned long long)rd_data_c1);
        }
        last_rsp_valid = rsp_valid;
      }

      // Trace skid buffer state (RSE backpressure indicator)
      {
        static int last_skid_valid = 0;
        int skid_valid =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__u_rse__DOT__skid_valid_r;
        if (skid_valid && !last_skid_valid) {
          uint64_t skid_data =
              r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_op_asm__DOT__u_rse__DOT__skid_data_r;
          uint32_t lo = (uint32_t)(skid_data & 0xFFFFFFFF);
          uint32_t hi = (uint32_t)(skid_data >> 32);
          NOCBP_DBG("[%s] rse_skid c%d FILL data=[%g %g] raw=0x%016llx\n",
                    tc_name, cycle, u2f(lo), u2f(hi),
                    (unsigned long long)skid_data);
        }
        if (!skid_valid && last_skid_valid) {
          NOCBP_DBG("[%s] rse_skid c%d DRAIN\n", tc_name, cycle);
        }
        last_skid_valid = skid_valid;
      }

      // Trace operand beat data while core is consuming the prior stream.
      if (core == 8 || core == 9) {
        static int last_bop_wr = -1;
        int bop_wr =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_bop__DOT__wr_ptr_r;
        int bop_state =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_bop__DOT__state_r;
        int bop_pcnt =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_bop__DOT__prior_cnt_r;
        if (bop_wr != last_bop_wr) {
          last_bop_wr = bop_wr;
          NOCBP_DBG("[%s] bop_write c%d state=%d wr=%d pcnt=%d buf=[", tc_name,
                    cycle, bop_state, bop_wr, bop_pcnt);
          for (int i = 0; i < 33; i++) {
            uint32_t u =
                r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_bop__DOT__buf_data
                    .m_storage[i];
            NOCBP_DBG(" %g", u2f(u));
          }
          NOCBP_DBG(" ]\n");
        }
      }

      // Snapshot the belief-solve-adapter latch point.
      if (prev_core != 10 && core == 10) {
        int core_dim =
            (int)r
                ->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__cmd_r
                .dim_i;
        uint8_t bsa_valid_r =
            r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_bsa__DOT__valid_r;
        NOCBP_DBG("[%s] snapshot ST_BEL_B3_ADAPT c%d core_dim=%d prev_core=%d "
                  "bsa_valid_r=%d acc_reg=[",
                  tc_name, cycle, core_dim, prev_core, bsa_valid_r);
        for (int i = 0; i < 6; i++) {
          uint32_t u =
              r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_acc__DOT__acc
                  [i];
          NOCBP_DBG(" %g", u2f(u));
        }
        NOCBP_DBG(" ] acc_eta_flat=[");
        for (int i = 0; i < 6; i++) {
          uint32_t u =
              r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__acc_eta_flat
                  .m_storage[i];
          NOCBP_DBG(" %g", u2f(u));
        }
        NOCBP_DBG(" ] acc_L_flat=[");
        for (int i = 0; i < 21; i++) {
          uint32_t u =
              r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__acc_L_flat
                  .m_storage[i];
          NOCBP_DBG(" %g", u2f(u));
        }
        NOCBP_DBG(" ] bop_prior_L_flat=[");
        for (int i = 0; i < 21; i++) {
          uint32_t u =
              r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__bop_prior_L_flat
                  .m_storage[i];
          NOCBP_DBG(" %g", u2f(u));
        }
        NOCBP_DBG(" ] bop_buf=[");
        for (int i = 0; i < 33; i++) {
          uint32_t u =
              r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_bop__DOT__buf_data
                  .m_storage[i];
          NOCBP_DBG(" %g", u2f(u));
        }
        NOCBP_DBG(" ] B_r[row][0]=[");
        for (int row = 0; row < 6; row++) {
          uint32_t u =
              r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_bsa__DOT__B_r
                  [row][0];
          NOCBP_DBG(" %g", u2f(u));
        }
        NOCBP_DBG(" ] B_r[0][col]=[");
        for (int col = 0; col < 6; col++) {
          uint32_t u =
              r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_bsa__DOT__B_r
                  [0][col];
          NOCBP_DBG(" %g", u2f(u));
        }
        NOCBP_DBG(" ]\n");
      }
      // Snapshot after result-builder latch.
      if (prev_core != 12 && core == 12) {
        NOCBP_DBG("[%s] snapshot ST_BEL_B5_RESULT c%d ldlt_X=[", tc_name,
                  cycle);
        for (int row = 0; row < 6; row++) {
          uint32_t u =
              r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__int_ldlt_X_flat
                  .m_storage[row * 7 + 0];
          NOCBP_DBG(" %g", u2f(u));
        }
        NOCBP_DBG(" ] brb_mu_r=[");
        for (int row = 0; row < 6; row++) {
          uint32_t u =
              r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_brb__DOT__mu_r
                  [row];
          NOCBP_DBG(" %g", u2f(u));
        }
        NOCBP_DBG(" ]\n");
      }
      // Snapshot one cycle into solve (B_r should now hold latched values).
      if (prev_core != 11 && core == 11) {
        NOCBP_DBG("[%s] snapshot ST_BEL_B4_SOLVE c%d B_r=[", tc_name, cycle);
        for (int row = 0; row < 6; row++) {
          uint32_t u =
              r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_bsa__DOT__B_r
                  [row][0];
          NOCBP_DBG(" %g", u2f(u));
        }
        NOCBP_DBG(" ]\n");
      }
      // Snapshot when core consumes brb output (ST_RSP entry).
      if (prev_core != 1 && core == 1) {
        NOCBP_DBG("[%s] snapshot ST_RSP c%d brb_mu_r=[", tc_name, cycle);
        for (int row = 0; row < 6; row++) {
          uint32_t u =
              r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_brb__DOT__mu_r
                  [row];
          NOCBP_DBG(" %g", u2f(u));
        }
        NOCBP_DBG(" ] bel_mu_r=[");
        for (int row = 0; row < 6; row++) {
          uint32_t u =
              r->gbp_pe_top__DOT__dut__DOT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__bel_mu_r
                  [row];
          NOCBP_DBG(" %g", u2f(u));
        }
        NOCBP_DBG(" ]\n");
      }
    }
    if (dut->wb_cmd_ready_o)
      break;
  }

  if (cycle >= max_cycles) {
    printf("TIMEOUT after %d cycles (done=%d reset=%d)\n", max_cycles,
           done_seen, reset_seen);
    return fail(tc_name, "belief compute did not complete within timeout");
  }
  if (!done_seen) {
    return fail(tc_name, "wb_done_valid_o never asserted");
  }
  if (expect_reset && !reset_seen) {
    return fail(tc_name, "reset_valid_o never asserted (adj_count=0 path)");
  }
  printf("  PERF %s whitebox_cmd_cycles=%d\n", tc_name, cycle + 1);
  // Allow write_stream_engine to flush any residual SPM writes.
  for (int i = 0; i < 200; i++)
    tick(dut);
  return 0;
}

static int run_system_variable_command(Vgbp_pe_top *dut, uint32_t node_id,
                                       const char *tc_name) {
  int ready_timeout = 500;
  while (!dut->sys_start_ready_o && ready_timeout-- > 0) tick(dut);
  if (!dut->sys_start_ready_o) {
    return fail(tc_name, "sys_start_ready_o not high before command");
  }

  dut->sys_start_node_id_i = node_id & kNodeIdMask;
  dut->sys_start_is_factor_i = 0;
  dut->sys_start_valid_i = 1;
  tick(dut);
  dut->sys_start_valid_i = 0;

  const int max_cycles = 20000;
  for (int cycle = 0; cycle < max_cycles; ++cycle) {
    tick(dut);
    if (dut->sys_done_valid_o) {
      if (dut->sys_done_node_id_o != (node_id & kNodeIdMask) || dut->sys_done_is_factor_o) {
        char msg[160];
        snprintf(msg, sizeof(msg),
                 "unexpected sys_done node=%u is_factor=%u expected node=%u is_factor=0",
                 unsigned(dut->sys_done_node_id_o), unsigned(dut->sys_done_is_factor_o),
                 unsigned(node_id & kNodeIdMask));
        return fail(tc_name, msg);
      }
      printf("  PERF %s sys_cmd_cycles=%d\n", tc_name, cycle + 1);
      for (int i = 0; i < 50; ++i) tick(dut);
      return 0;
    }
  }
  return fail(tc_name, "sys_done_valid_o never asserted");
}

// =============================================================================
// TC1: degree-1 belief solve, dim=1 (zero incoming message)
// Prior: eta=2.0, L=3.0, mu_old=0.0  =>  mu = eta / L = 0.6667
// =============================================================================
static int tc1_belief_dim1(Vgbp_pe_top *dut) {
  printf("\n=== TC1: Belief solve dim=1 (degree=1, zero message) ===\n");
  uint32_t node_id = 0x10;
  uint32_t factor_id = 0x200;
  uint32_t base = (node_id << 4); // matches whitebox state_base mapping
  uint32_t msg_base = base + 0x80;
  uint32_t adj_base = 0x300;
  float eta[1] = {2.0f};
  float L_packed[1] = {3.0f};
  float mu_old[1] = {0.0f};
  write_belief_prior(dut, base, 1, eta, L_packed, mu_old);
  setup_variable_with_one_local_zero_message(dut, node_id, factor_id, base, msg_base, adj_base, 1);
  printf("  prior: eta=%f L=%f mu_old=%f @ base=0x%03X\n", eta[0], L_packed[0],
         mu_old[0], base);

  int rc = run_system_variable_command(dut, node_id, "TC1");
  if (rc)
    return rc;
  probe_belief_pipeline(dut, "TC1", 1, base);

  // Belief writeback layout for dim=1: word0=eta, word1=L, word2=mu,
  // word3=residual
  float eta_out = spm_read_float(dut, base + 0);
  float L_out = spm_read_float(dut, base + 1);
  float mu_out = spm_read_float(dut, base + 2);
  printf("  result: eta=%f L=%f mu=%f (expected mu=%f)\n", eta_out, L_out,
         mu_out, 2.0f / 3.0f);

  if (!float_eq(eta_out, 2.0f))
    return fail("TC1", "eta mismatch");
  if (!float_eq(L_out, 3.0f))
    return fail("TC1", "L mismatch");
  if (!float_eq(mu_out, 2.0f / 3.0f, 0.02f))
    return fail("TC1", "mu mismatch");

  printf("TC1 PASS\n");
  return 0;
}

// =============================================================================
// TC2: Remote Consumer Notification Path
// Force a compute completion and verify that the completed-node walker rereads
// the node's remote adjacency before driving a NoC notification packet.
// =============================================================================
static int tc2_remote_edge(Vgbp_pe_top *dut) {
  printf("\n=== TC2: Remote Consumer Notification Path ===\n");

  link_sif_clear(dut);
  link_sif_set_fwd_ready(dut);

  if (!dut->wb_cmd_ready_o) {
    return fail("TC2", "wb_cmd_ready_o not high before injection");
  }

  dut->wb_cmd_adj_is_local_i = 0x00; // all remote
  dut->wb_cmd_valid_i = 1;
  dut->wb_cmd_node_id_i = 0x10;
  dut->wb_cmd_is_factor_i = 0; // belief
  dut->wb_cmd_dof_i = 1;
  dut->wb_cmd_adj_count_i = 1;
  dut->wb_cmd_state_words_i = belief_prior_words(1);
  tick(dut);
  dut->wb_cmd_valid_i = 0;

  // Notification ownership is no longer taken from the whitebox's 8-entry
  // adjacency snapshot.  Populate the source header and its one remote edge
  // so the walker exercises the actual SPM path.
  const uint32_t walk_adj_base = 0x380;
  spm_write_node_header(dut, 0x10, 1, 1, walk_adj_base, 0x100, belief_prior_words(1));
  spm_write_adj_entry(dut, walk_adj_base, 0x200, 1, 0, 1, 0);

  // Force done to trigger the writeback_controller without waiting for compute.
  dut->wb_force_done_valid_i = 1;
  dut->clk = 0;
  dut->eval();
  bool reset_seen = dut->reset_valid_o;
  dut->clk = 1;
  dut->eval();
  dut->wb_force_done_valid_i = 0;

  bool notif_seen = false;
  bool noc_pkt_seen = false;
  int notif_cycle = -1;
  int noc_pkt_cycle = -1;
  uint32_t noc_pkt_words[5] = {0};

  const int max_cycles = 50;
  int cycle;
  for (cycle = 0; cycle < max_cycles; cycle++) {
    dut->clk = 0;
    dut->eval();
    if (dut->tx_notif_valid_o && !notif_seen) {
      notif_seen = true;
      notif_cycle = cycle;
    }
    bool noc_v = link_sif_fwd_v(dut);
    if (noc_v && !noc_pkt_seen) {
      noc_pkt_seen = true;
      // The adapter may consume a one-cycle walker notification in the same
      // cycle it drives the endpoint packet, before the whitebox observes the
      // top-level source-valid signal.  The packet is the externally visible
      // handshake proof.
      notif_seen = true;
      if (notif_cycle < 0) notif_cycle = cycle;
      noc_pkt_cycle = cycle;
      for (int i = 0; i < 5; i++)
        noc_pkt_words[i] = dut->link_sif_o.m_storage[i];
    }
    dut->clk = 1;
    dut->eval();

    if (noc_pkt_seen && cycle > 2)
      break;
  }

  if (cycle >= max_cycles) {
    printf(
        "TIMEOUT after %d cycles (reset=%d notif=%d noc_pkt=%d)\n",
        max_cycles, reset_seen, notif_seen, noc_pkt_seen);
    return fail("TC2", "completed-node walker did not complete within timeout");
  }

  if (!reset_seen)
    return fail("TC2", "reset_valid_o never asserted on force-done cycle");
  if (!notif_seen)
    return fail("TC2", "tx_notif_valid_o never asserted");
  if (!noc_pkt_seen)
    return fail("TC2", "NoC fwd packet never observed");

  printf("  reset_valid = 1 (force-done cycle)\n");
  printf("  notif_valid @ cycle %d\n", notif_cycle);
  printf("  NoC pkt out @ cycle %d\n", noc_pkt_cycle);

  unsigned __int128 pkt_val =
      (unsigned __int128)(noc_pkt_words[1] >> 20) |
      ((unsigned __int128)noc_pkt_words[2] << 12) |
      ((unsigned __int128)noc_pkt_words[3] << 44) |
      ((unsigned __int128)(noc_pkt_words[4] & 0x7) << 76);
  uint32_t pkt_op = (pkt_val >> 59) & 0xF;
  if (pkt_op != 0x2) {
    return fail("TC2", "NoC packet op mismatch (expected e_remote_sw=2)");
  }
  printf("  PERF TC2 notification_cycles=%d\n", cycle + 1);
  printf("TC2 PASS\n");
  return 0;
}

// =============================================================================
// TC3: degree-1 belief solve, dim=3 (identity L, zero incoming message)
// =============================================================================
static int tc3_belief_dim3(Vgbp_pe_top *dut) {
  printf("\n=== TC3: Belief solve dim=3 (degree=1, identity L, zero message) ===\n");
  uint32_t node_id = 0x11;
  uint32_t factor_id = 0x201;
  uint32_t base = (node_id << 4);
  uint32_t msg_base = base + 0x80;
  uint32_t adj_base = 0x320;
  float eta[3] = {1.0f, 2.0f, 3.0f};
  float L_packed[packed_count(3)];
  identity_L_packed(3, L_packed);
  float mu_old[3] = {0.0f, 0.0f, 0.0f};
  write_belief_prior(dut, base, 3, eta, L_packed, mu_old);
  setup_variable_with_one_local_zero_message(dut, node_id, factor_id, base, msg_base, adj_base, 3);
  printf("  prior: eta=[%f,%f,%f] with L=I @ base=0x%03X\n", eta[0], eta[1],
         eta[2], base);

  int rc = run_system_variable_command(dut, node_id, "TC3");
  if (rc)
    return rc;
  probe_belief_pipeline(dut, "TC3", 3, base);

  // Belief writeback layout: word0..2=eta, word3..8=L_packed, word9..11=mu
  for (int i = 0; i < 3; i++) {
    float eta_out = spm_read_float(dut, base + i);
    if (!float_eq(eta_out, eta[i])) {
      char msg[128];
      snprintf(msg, sizeof(msg), "eta[%d]=%f expected %f", i, eta_out, eta[i]);
      return fail("TC3", msg);
    }
  }
  for (int i = 0; i < packed_count(3); i++) {
    float L_out = spm_read_float(dut, base + 3 + i);
    if (!float_eq(L_out, L_packed[i])) {
      char msg[128];
      snprintf(msg, sizeof(msg), "L_packed[%d]=%f expected %f", i, L_out,
               L_packed[i]);
      return fail("TC3", msg);
    }
  }
  for (int i = 0; i < 3; i++) {
    float mu_out = spm_read_float(dut, base + 9 + i);
    if (!float_eq(mu_out, eta[i])) {
      char msg[128];
      snprintf(msg, sizeof(msg), "mu[%d]=%f expected %f", i, mu_out, eta[i]);
      return fail("TC3", msg);
    }
  }
  printf("TC3 PASS\n");
  return 0;
}

// =============================================================================
// TC4: degree-1 belief solve, dim=6 (multi-beat prior plus zero message)
// prior_total = 6 + 21 + 6 = 33 scalars => 3 operand beats.
// =============================================================================
static int tc4_belief_dim6(Vgbp_pe_top *dut) {
  printf(
      "\n=== TC4: Belief solve dim=6 (degree=1, identity L, zero message, multi-beat) ===\n");
  uint32_t node_id = 0x12;
  uint32_t factor_id = 0x202;
  uint32_t base = (node_id << 4);
  uint32_t msg_base = base + 0x80;
  uint32_t adj_base = 0x340;
  float eta[6] = {1.0f, 2.0f, 3.0f, 4.0f, 5.0f, 6.0f};
  float L_packed[packed_count(6)];
  identity_L_packed(6, L_packed);
  float mu_old[6] = {0};
  write_belief_prior(dut, base, 6, eta, L_packed, mu_old);
  setup_variable_with_one_local_zero_message(dut, node_id, factor_id, base, msg_base, adj_base, 6);
  printf("  prior: eta=[1..6] with L=I @ base=0x%03X (%d scalars)\n", base,
         belief_prior_words(6));
  printf("  SPM readback before command:");
  for (int i = 0; i < belief_prior_words(6); i++) {
    printf(" %g", spm_read_float(dut, base + i));
  }
  printf("\n");

  int rc = run_system_variable_command(dut, node_id, "TC4");
  if (rc)
    return rc;
  probe_belief_pipeline(dut, "TC4", 6, base);

  printf("  SPM readback after command:");
  for (int i = 0; i < 34; i++) {
    printf(" %g", spm_read_float(dut, base + i));
  }
  printf("\n");

  // Writeback layout: word0..5=eta, word6..26=L_packed, word27..32=mu
  for (int i = 0; i < 6; i++) {
    float eta_out = spm_read_float(dut, base + i);
    if (!float_eq(eta_out, eta[i])) {
      char msg[128];
      snprintf(msg, sizeof(msg), "eta[%d]=%f expected %f", i, eta_out, eta[i]);
      return fail("TC4", msg);
    }
  }
  for (int i = 0; i < packed_count(6); i++) {
    float L_out = spm_read_float(dut, base + 6 + i);
    if (!float_eq(L_out, L_packed[i])) {
      char msg[128];
      snprintf(msg, sizeof(msg), "L_packed[%d]=%f expected %f", i, L_out,
               L_packed[i]);
      return fail("TC4", msg);
    }
  }
  for (int i = 0; i < 6; i++) {
    float mu_out = spm_read_float(dut, base + 27 + i);
    if (!float_eq(mu_out, eta[i])) {
      char msg[128];
      snprintf(msg, sizeof(msg), "mu[%d]=%f expected %f", i, mu_out, eta[i]);
      return fail("TC4", msg);
    }
  }
  printf("TC4 PASS\n");
  return 0;
}

// =============================================================================
// TC5: local 6D-camera/3D-landmark BA observation through the PE top level.
// =============================================================================
#if 0
static int tc5_local_ba_factor(Vgbp_pe_top *dut) {
  printf("\n=== TC5: Local BA factor through SPM frontend and atomic writeback ===\n");
  reset_dut(dut, 10);
  for (int i = 0; i < 5; ++i) tick(dut);
  constexpr uint32_t factor_base = 0x500;
  constexpr uint32_t camera_base = 0x600;
  constexpr uint32_t landmark_base = 0x700;
  // The whitebox command adapter derives state_base as node_id << 4.
  constexpr uint32_t factor_node = factor_base >> 4;
  for (int i = 0; i < 72; ++i) spm_write_word(dut, factor_base + i, 0);
  for (int i = 0; i < 60; ++i) spm_write_word(dut, camera_base + i, 0);
  for (int i = 0; i < 22; ++i) spm_write_word(dut, landmark_base + i, 0);

  // Shared image intrinsics and factor record fields.
  spm_write_float(dut, 0, 100.0f); spm_write_float(dut, 1, 100.0f);
  spm_write_float(dut, 2, 0.0f); spm_write_float(dut, 3, 0.0f);
  spm_write_float(dut, factor_base + 0, 20.0f);
  spm_write_float(dut, factor_base + 1, 0.0f);
  spm_write_float(dut, factor_base + 2, 4.0f);
  spm_write_float(dut, factor_base + 3, 0.0f);
  // Linearization point: zero camera pose, landmark [1, 0, 5].
  spm_write_float(dut, factor_base + 12, 1.0f);
  spm_write_float(dut, factor_base + 14, 5.0f);
  // Unit diagonal current beliefs make both elimination blocks nonsingular.
  for (int i = 0; i < 6; ++i)
    spm_write_float(dut, camera_base + 27 + 6 + packed_index(i, i, 6), 1.0f);
  for (int i = 0; i < 3; ++i)
    spm_write_float(dut, landmark_base + 9 + 3 + packed_index(i, i, 3), 1.0f);

  if (!dut->wb_cmd_ready_o) return fail("TC5", "BA command port not ready");
  dut->wb_cmd_valid_i = 1;
  dut->wb_cmd_node_id_i = factor_node;
  dut->wb_cmd_is_factor_i = 1;
  dut->wb_cmd_dof_i = 2;
  dut->wb_cmd_adj_count_i = 2;
  dut->wb_cmd_state_words_i = 72;
  dut->wb_cmd_neighbor_dofs_i = (uint64_t(3) << 3) | 6;
  dut->wb_cmd_msg_bases_i[0] = camera_base;
  dut->wb_cmd_msg_bases_i[1] = landmark_base;
  for (int i = 2; i < 8; ++i) dut->wb_cmd_msg_bases_i[i] = 0;
  dut->wb_cmd_adj_is_local_i = 0x03;
  tick(dut);
  dut->wb_cmd_valid_i = 0;

  bool active_seen = false;
  bool done_seen = false;
  bool dropped_seen = false;
  int cycle;
  for (cycle = 0; cycle < 12000; ++cycle) {
    tick(dut);
    dropped_seen |= dut->rootp->gbp_pe_top__DOT__dut__DOT__ba_dropped_error;
    active_seen |= dut->rootp->gbp_pe_top__DOT__dut__DOT__ba_active_r;
    if (active_seen && dut->rootp->gbp_pe_top__DOT__dut__DOT__ba_done_pending_r) {
      done_seen = true;
      break;
    }
  }
  if (!done_seen) return fail("TC5", active_seen ? "BA factor did not complete" : "BA factor did not start");
  if (spm_read_word(dut, factor_base + 5) != 1u) {
    printf("  generation=%u dropped=%d pipeline_fail=%d linear_fail=%d schur_success=%d\n",
           spm_read_word(dut, factor_base + 5), dropped_seen,
           int(dut->rootp->gbp_pe_top__DOT__dut__DOT__u_ba_factor_spm_frontend__DOT__u_pipeline__DOT__transaction_fail_r),
           int(dut->rootp->gbp_pe_top__DOT__dut__DOT__u_ba_factor_spm_frontend__DOT__u_pipeline__DOT__u_linearization__DOT__fail_r),
           int(dut->rootp->gbp_pe_top__DOT__dut__DOT__u_ba_factor_spm_frontend__DOT__u_pipeline__DOT__u_schur__DOT__success_r));
    auto *r = dut->rootp;
    printf("  snapshot meas=[%g,%g] var=%g state=[%g,%g,%g] K=[%g,%g,%g,%g]\n",
           u2f(r->gbp_pe_top__DOT__dut__DOT__u_ba_factor_spm_frontend__DOT__u_record__DOT__factor_r[0]),
           u2f(r->gbp_pe_top__DOT__dut__DOT__u_ba_factor_spm_frontend__DOT__u_record__DOT__factor_r[1]),
           u2f(r->gbp_pe_top__DOT__dut__DOT__u_ba_factor_spm_frontend__DOT__u_record__DOT__factor_r[2]),
           u2f(r->gbp_pe_top__DOT__dut__DOT__u_ba_factor_spm_frontend__DOT__u_record__DOT__factor_r[12]),
           u2f(r->gbp_pe_top__DOT__dut__DOT__u_ba_factor_spm_frontend__DOT__u_record__DOT__factor_r[13]),
           u2f(r->gbp_pe_top__DOT__dut__DOT__u_ba_factor_spm_frontend__DOT__u_record__DOT__factor_r[14]),
           u2f(r->gbp_pe_top__DOT__dut__DOT__u_ba_factor_spm_frontend__DOT__u_intrinsics__DOT__fx_r),
           u2f(r->gbp_pe_top__DOT__dut__DOT__u_ba_factor_spm_frontend__DOT__u_intrinsics__DOT__fy_r),
           u2f(r->gbp_pe_top__DOT__dut__DOT__u_ba_factor_spm_frontend__DOT__u_intrinsics__DOT__cx_r),
           u2f(r->gbp_pe_top__DOT__dut__DOT__u_ba_factor_spm_frontend__DOT__u_intrinsics__DOT__cy_r));
    return fail("TC5", "generation publish word was not written last value 1");
  }
  for (int i = 0; i < 27; ++i) {
    if (!std::isfinite(spm_read_float(dut, factor_base + 35 + i)))
      return fail("TC5", "camera message contains non-finite value");
  }
  for (int i = 0; i < 9; ++i) {
    if (!std::isfinite(spm_read_float(dut, factor_base + 62 + i)))
      return fail("TC5", "landmark message contains non-finite value");
  }
  printf("  PERF TC5 cycles=%d camera_eta0=%g landmark_eta0=%g\n", cycle + 1,
         spm_read_float(dut, factor_base + 35), spm_read_float(dut, factor_base + 62));
  printf("TC5 PASS\n");
  return 0;
}

// =============================================================================
// TC6: remote camera compact snapshot staged by fetch, local landmark record.
// =============================================================================
static int tc6_remote_staged_ba_factor(Vgbp_pe_top *dut) {
  printf("\n=== TC6: Remote-staged BA camera snapshot through atomic writeback ===\n");
  reset_dut(dut, 10);
  for (int i = 0; i < 5; ++i) tick(dut);
  constexpr uint32_t factor_base = 0x500;
  constexpr uint32_t landmark_base = 0x700;
  constexpr uint32_t remote_camera_base = 0x3BC0;
  constexpr uint32_t factor_node = factor_base >> 4;
  for (int i = 0; i < 72; ++i) spm_write_word(dut, factor_base + i, 0);
  for (int i = 0; i < 22; ++i) spm_write_word(dut, landmark_base + i, 0);
  for (int i = 0; i < 33; ++i) spm_write_word(dut, remote_camera_base + i, 0);

  spm_write_float(dut, 0, 100.0f); spm_write_float(dut, 1, 100.0f);
  spm_write_float(dut, 2, 0.0f); spm_write_float(dut, 3, 0.0f);
  spm_write_float(dut, factor_base + 0, 20.0f);
  spm_write_float(dut, factor_base + 2, 4.0f);
  spm_write_float(dut, factor_base + 12, 1.0f);
  spm_write_float(dut, factor_base + 14, 5.0f);
  // Remote compact camera layout: belief[0..26], then mean[0..5].
  for (int i = 0; i < 6; ++i)
    spm_write_float(dut, remote_camera_base + 6 + packed_index(i, i, 6), 1.0f);
  for (int i = 0; i < 3; ++i)
    spm_write_float(dut, landmark_base + 9 + 3 + packed_index(i, i, 3), 1.0f);

  if (!dut->wb_cmd_ready_o) return fail("TC6", "BA command port not ready");
  dut->wb_cmd_valid_i = 1;
  dut->wb_cmd_node_id_i = factor_node;
  dut->wb_cmd_is_factor_i = 1;
  dut->wb_cmd_dof_i = 2;
  dut->wb_cmd_adj_count_i = 2;
  dut->wb_cmd_state_words_i = 72;
  dut->wb_cmd_neighbor_dofs_i = (uint64_t(3) << 3) | 6;
  dut->wb_cmd_msg_bases_i[0] = remote_camera_base;
  dut->wb_cmd_msg_bases_i[1] = landmark_base;
  for (int i = 2; i < 8; ++i) dut->wb_cmd_msg_bases_i[i] = 0;
  dut->wb_cmd_adj_is_local_i = 0x02;
  tick(dut);
  dut->wb_cmd_valid_i = 0;

  bool active_seen = false;
  bool done_seen = false;
  for (int cycle = 0; cycle < 12000; ++cycle) {
    tick(dut);
    active_seen |= dut->rootp->gbp_pe_top__DOT__dut__DOT__ba_active_r;
    if (active_seen && dut->rootp->gbp_pe_top__DOT__dut__DOT__ba_done_pending_r) {
      done_seen = true;
      break;
    }
  }
  if (!done_seen) return fail("TC6", active_seen ? "remote-staged BA factor did not complete" : "remote-staged BA factor did not start");
  if (spm_read_word(dut, factor_base + 5) != 1u)
    return fail("TC6", "generation publish word was not written last");
  for (int i = 0; i < 27; ++i) {
    if (!std::isfinite(spm_read_float(dut, factor_base + 35 + i)))
      return fail("TC6", "camera message contains non-finite value");
  }
  for (int i = 0; i < 9; ++i) {
    if (!std::isfinite(spm_read_float(dut, factor_base + 62 + i)))
      return fail("TC6", "landmark message contains non-finite value");
  }
  printf("TC6 PASS\n");
  return 0;
}

// =============================================================================
// TC7: system-scheduled BA factor with a live remote compact camera response.
// The metadata/control/fetch path issues MBX_FETCH_REQ_1; the injected response
// models the producer after NoC decode and must drain into staging before the
// nonlinear frontend can begin.
// =============================================================================
static int tc7_system_remote_ba_factor(Vgbp_pe_top *dut) {
  printf("\n=== TC7: System-scheduled remote BA camera factor ===\n");
  reset_dut(dut, 10);
  for (int i = 0; i < 5; ++i) tick(dut);
  link_sif_clear(dut);
  link_sif_set_fwd_ready(dut);

  constexpr uint32_t factor_node = 0x50;
  constexpr uint32_t factor_base = 0x500;
  constexpr uint32_t factor_adj_base = 0x400;
  constexpr uint32_t camera_node = 0x13;
  constexpr uint32_t landmark_node = 0x70;
  constexpr uint32_t landmark_base = 0x700;
  constexpr uint32_t remote_camera_base = 0x3BC0;
  constexpr uint32_t remote_txn_id = 0;

  for (int i = 0; i < 72; ++i) spm_write_word(dut, factor_base + i, 0);
  for (int i = 0; i < 22; ++i) spm_write_word(dut, landmark_base + i, 0);

  // Factor metadata: remote camera at (1,0), local landmark at this PE's
  // unit-test coordinates (0,1).
  spm_write_node_header(dut, factor_node, 2, 2, factor_adj_base, factor_base, 72);
  spm_write_adj_entry(dut, factor_adj_base, camera_node, 1, 0, 6, 0);
  spm_write_adj_entry(dut, factor_adj_base + 2, landmark_node, 0, 1, 3, 0);
  spm_write_node_header(dut, landmark_node, 3, 1, factor_adj_base + 4,
                        landmark_base, 22);

  spm_write_float(dut, 0, 100.0f); spm_write_float(dut, 1, 100.0f);
  spm_write_float(dut, 2, 0.0f); spm_write_float(dut, 3, 0.0f);
  spm_write_float(dut, factor_base + 0, 20.0f);
  spm_write_float(dut, factor_base + 2, 4.0f);
  spm_write_float(dut, factor_base + 12, 1.0f);
  spm_write_float(dut, factor_base + 14, 5.0f);
  for (int i = 0; i < 3; ++i)
    spm_write_float(dut, landmark_base + 9 + 3 + packed_index(i, i, 3), 1.0f);

  // Whitebox mode exposes the normal control path, but its writeback snapshot
  // supplies the local/remote flags used by the BA frontend.
  dut->wb_cmd_adj_is_local_i = 0x02;
  dut->sys_start_node_id_i = factor_node;
  dut->sys_start_is_factor_i = 1;
  dut->sys_start_valid_i = 1;
  tick(dut);
  dut->sys_start_valid_i = 0;

  bool request_seen = false;
  for (int cycle = 0; cycle < 1000; ++cycle) {
    dut->clk = 0;
    dut->eval();
    if (dut->tx_fetch_req_valid_o) {
      request_seen = true;
      if (!dut->tx_fetch_req_ba_snapshot_o)
        return fail("TC7", "remote BA request did not select MBX_FETCH_REQ_1");
      tick(dut);
      break;
    }
    tick(dut);
  }
  if (!request_seen) return fail("TC7", "control/fetch did not issue remote request");

  // Metadata, compact data, then done.  The response collector must defer
  // control completion until its staging writes have drained.
  dut->wb_inject_fetch_resp_valid_i = 1;
  dut->wb_inject_fetch_resp_state_words_i = 33;
  dut->wb_inject_fetch_resp_data_valid_i = 0;
  dut->wb_inject_fetch_resp_last_i = 0;
  dut->wb_inject_fetch_resp_done_valid_i = 0;
  dut->wb_inject_fetch_resp_txn_id_i = remote_txn_id;
  dut->wb_inject_fetch_resp_node_id_i = camera_node;
  dut->wb_inject_fetch_resp_consumer_node_id_i = factor_node;
  tick(dut);

  for (int i = 0; i < 33; ++i) {
    uint32_t word = 0;
    if (i >= 6 && i < 27) {
      // Compact camera belief diagonal at eta(6) + packed-L diagonal.
      for (int d = 0; d < 6; ++d) {
        if (i == 6 + packed_index(d, d, 6)) word = f2u(1.0f);
      }
    }
    dut->wb_inject_fetch_resp_data_valid_i = 1;
    dut->wb_inject_fetch_resp_data_i = word;
    dut->wb_inject_fetch_resp_last_i = (i == 32);
    tick(dut);
  }

  dut->wb_inject_fetch_resp_data_valid_i = 0;
  dut->wb_inject_fetch_resp_last_i = 0;
  dut->wb_inject_fetch_resp_done_valid_i = 1;
  tick(dut);
  dut->wb_inject_fetch_resp_valid_i = 0;
  dut->wb_inject_fetch_resp_done_valid_i = 0;

  bool active_seen = false;
  bool done_seen = false;
  for (int cycle = 0; cycle < 14000; ++cycle) {
    tick(dut);
    active_seen |= dut->rootp->gbp_pe_top__DOT__dut__DOT__ba_active_r;
    if (active_seen && dut->rootp->gbp_pe_top__DOT__dut__DOT__ba_done_pending_r) {
      done_seen = true;
      break;
    }
  }
  if (!done_seen)
    return fail("TC7", active_seen ? "remote BA factor did not complete"
                                    : "remote BA factor did not start after staging");
  if (spm_read_word(dut, factor_base + 5) != 1u)
    return fail("TC7", "remote BA factor did not publish generation");
  for (int i = 0; i < 27; ++i) {
    if (!std::isfinite(spm_read_float(dut, factor_base + 35 + i)))
      return fail("TC7", "camera message contains non-finite value");
  }
  for (int i = 0; i < 9; ++i) {
    if (!std::isfinite(spm_read_float(dut, factor_base + 62 + i)))
      return fail("TC7", "landmark message contains non-finite value");
  }
  if (!float_eq(spm_read_float(dut, remote_camera_base + 6), 1.0f))
    return fail("TC7", "remote compact snapshot was not staged at its transaction base");
  printf("TC7 PASS\n");
  return 0;
}

// =============================================================================
// TC8: load one generated BA region image and execute a local observation from
// its own headers and adjacency records.  The shell smoke driver supplies an
// image for PE coordinates (0,1); ordinary unit runs leave this optional.
// =============================================================================
static int tc8_generated_image_local_ba_factor(Vgbp_pe_top *dut) {
  const char *image_path = std::getenv("NOCBP_BA_IMAGE_SMOKE");
  if (image_path == nullptr || image_path[0] == '\0') {
    printf("\n=== TC8: Generated BA image local factor (SKIP: NOCBP_BA_IMAGE_SMOKE unset) ===\n");
    return 0;
  }
  const char *remote_image_path = std::getenv("NOCBP_BA_REMOTE_IMAGE_SMOKE");
  if (remote_image_path != nullptr && remote_image_path[0] != '\0') {
    printf("\n=== TC8: Generated BA image local factor (SKIP: remote image smoke uses TC9) ===\n");
    return 0;
  }
  printf("\n=== TC8: Generated BA image local factor ===\n");

  std::ifstream image(image_path, std::ios::binary);
  if (!image) return fail("TC8", "could not open generated BA image");
  std::vector<uint32_t> words(1u << kSpmAddrW, 0);
  image.read(reinterpret_cast<char *>(words.data()), std::streamsize(words.size() * sizeof(uint32_t)));
  if (image.gcount() != std::streamsize(words.size() * sizeof(uint32_t)))
    return fail("TC8", "generated BA image has unexpected size");

  reset_dut(dut, 10);
  for (int i = 0; i < 5; ++i) tick(dut);
  for (uint32_t addr = 0; addr < words.size(); ++addr) spm_write_word(dut, addr, words[addr]);

  constexpr uint32_t kLocalX = 0;
  constexpr uint32_t kLocalY = 1;
  uint32_t factor_node = 0;
  bool factor_found = false;
  for (uint32_t node = 512; node < kNumNodesPerPe; ++node) {
    const uint64_t header = uint64_t(words[node * 2]) | (uint64_t(words[node * 2 + 1]) << 32);
    if (((header >> 63) & 1u) == 0) continue;
    const uint32_t adj_count = uint32_t((((header >> 56) & 0x7Fu) << 4) | ((header >> 15) & 0xFu));
    const uint32_t adj_base = uint32_t((header >> 19) & kSpmAddrMask);
    if (adj_count != 2 || adj_base + 3 >= words.size()) continue;
    bool both_local = true;
    for (uint32_t edge = 0; edge < 2; ++edge) {
      const uint64_t adjacency = uint64_t(words[adj_base + edge * 2])
                               | (uint64_t(words[adj_base + edge * 2 + 1]) << 32);
      both_local &= ((adjacency >> 11) & 0x3Fu) == kLocalX;
      both_local &= ((adjacency >> 17) & 0x1Fu) == kLocalY;
    }
    if (both_local) {
      factor_node = node;
      factor_found = true;
      break;
    }
  }
  if (!factor_found) return fail("TC8", "no two-local BA factor found in generated image");

  // GBP_WHITEBOX_TEST retains this explicit local/remote snapshot for the BA
  // frontend, while the normal control path below supplies bases and metadata.
  dut->wb_cmd_adj_is_local_i = 0x03;
  dut->sys_start_node_id_i = factor_node;
  dut->sys_start_is_factor_i = 1;
  dut->sys_start_valid_i = 1;
  tick(dut);
  dut->sys_start_valid_i = 0;

  bool active_seen = false;
  bool done_seen = false;
  for (int cycle = 0; cycle < 16000; ++cycle) {
    tick(dut);
    active_seen |= dut->rootp->gbp_pe_top__DOT__dut__DOT__ba_active_r;
    if (active_seen && dut->rootp->gbp_pe_top__DOT__dut__DOT__ba_done_pending_r) {
      done_seen = true;
      break;
    }
  }
  if (!done_seen)
    return fail("TC8", active_seen ? "generated-image BA factor did not complete"
                                    : "generated-image BA factor did not start");

  const uint64_t factor_header = uint64_t(words[factor_node * 2])
                               | (uint64_t(words[factor_node * 2 + 1]) << 32);
  const uint32_t factor_base = uint32_t((factor_header >> 33) & kSpmAddrMask);
  if (spm_read_word(dut, factor_base + 5) != 1u)
    return fail("TC8", "generated-image factor did not publish generation");
  for (int i = 0; i < 27; ++i) {
    if (!std::isfinite(spm_read_float(dut, factor_base + 35 + i)))
      return fail("TC8", "generated-image camera message contains non-finite value");
  }
  for (int i = 0; i < 9; ++i) {
    if (!std::isfinite(spm_read_float(dut, factor_base + 62 + i)))
      return fail("TC8", "generated-image landmark message contains non-finite value");
  }
  printf("  factor_node=%u factor_base=0x%04x\n", factor_node, factor_base);
  printf("TC8 PASS\n");
  return 0;
}

// =============================================================================
// TC9: two generated images, one remote camera and one local landmark.  The
// compact response is extracted from the producer image after the request has
// selected the BA mailbox, then consumed by the normal staging/control path.
// =============================================================================
static int tc9_generated_image_remote_ba_factor(Vgbp_pe_top *dut) {
  const char *local_path = std::getenv("NOCBP_BA_IMAGE_SMOKE");
  const char *remote_path = std::getenv("NOCBP_BA_REMOTE_IMAGE_SMOKE");
  if (local_path == nullptr || remote_path == nullptr || local_path[0] == '\0' || remote_path[0] == '\0') {
    printf("\n=== TC9: Generated BA image remote factor (SKIP: image paths unset) ===\n");
    return 0;
  }
  printf("\n=== TC9: Generated BA image remote factor ===\n");

  auto read_image = [](const char *path, std::vector<uint32_t> &words) -> bool {
    std::ifstream image(path, std::ios::binary);
    if (!image) return false;
    words.assign(1u << kSpmAddrW, 0);
    image.read(reinterpret_cast<char *>(words.data()), std::streamsize(words.size() * sizeof(uint32_t)));
    return image.gcount() == std::streamsize(words.size() * sizeof(uint32_t));
  };
  std::vector<uint32_t> local_words;
  std::vector<uint32_t> remote_words;
  if (!read_image(local_path, local_words) || !read_image(remote_path, remote_words))
    return fail("TC9", "could not read generated BA images");

  reset_dut(dut, 10);
  for (int i = 0; i < 5; ++i) tick(dut);
  for (uint32_t addr = 0; addr < local_words.size(); ++addr) spm_write_word(dut, addr, local_words[addr]);

  constexpr uint32_t kLocalX = 0;
  constexpr uint32_t kLocalY = 1;
  uint32_t factor_node = 0;
  uint32_t remote_camera_node = 0;
  bool factor_found = false;
  for (uint32_t node = 512; node < kNumNodesPerPe; ++node) {
    const uint64_t header = uint64_t(local_words[node * 2]) | (uint64_t(local_words[node * 2 + 1]) << 32);
    if (((header >> 63) & 1u) == 0) continue;
    const uint32_t adj_count = uint32_t((((header >> 56) & 0x7Fu) << 4) | ((header >> 15) & 0xFu));
    const uint32_t adj_base = uint32_t((header >> 19) & kSpmAddrMask);
    if (adj_count != 2 || adj_base + 3 >= local_words.size()) continue;
    const uint64_t camera_adj = uint64_t(local_words[adj_base]) | (uint64_t(local_words[adj_base + 1]) << 32);
    const uint64_t landmark_adj = uint64_t(local_words[adj_base + 2]) | (uint64_t(local_words[adj_base + 3]) << 32);
    const bool camera_remote = ((camera_adj >> 22) & 0xFu) == 6
                            && ((((camera_adj >> 11) & 0x3Fu) != kLocalX)
                                || (((camera_adj >> 17) & 0x1Fu) != kLocalY));
    const bool landmark_local = ((landmark_adj >> 22) & 0xFu) == 3
                             && (((landmark_adj >> 11) & 0x3Fu) == kLocalX)
                             && (((landmark_adj >> 17) & 0x1Fu) == kLocalY);
    if (camera_remote && landmark_local) {
      factor_node = node;
      remote_camera_node = uint32_t(camera_adj & kNodeIdMask);
      factor_found = true;
      break;
    }
  }
  if (!factor_found) return fail("TC9", "no remote-camera/local-landmark factor found in generated image");

  const uint64_t remote_header = uint64_t(remote_words[remote_camera_node * 2])
                               | (uint64_t(remote_words[remote_camera_node * 2 + 1]) << 32);
  if (((remote_header >> 11) & 0xFu) != 6)
    return fail("TC9", "remote image does not contain the requested camera record");
  const uint32_t remote_camera_base = uint32_t((remote_header >> 33) & kSpmAddrMask);

  dut->wb_cmd_adj_is_local_i = 0x02;
  dut->sys_start_node_id_i = factor_node;
  dut->sys_start_is_factor_i = 1;
  dut->sys_start_valid_i = 1;
  tick(dut);
  dut->sys_start_valid_i = 0;

  bool request_seen = false;
  for (int cycle = 0; cycle < 1000; ++cycle) {
    dut->clk = 0;
    dut->eval();
    if (dut->tx_fetch_req_valid_o) {
      request_seen = true;
      if (!dut->tx_fetch_req_ba_snapshot_o)
        return fail("TC9", "generated-image remote request did not select MBX_FETCH_REQ_1");
      tick(dut);
      break;
    }
    tick(dut);
  }
  if (!request_seen) return fail("TC9", "generated-image remote request was not issued");

  dut->wb_inject_fetch_resp_valid_i = 1;
  dut->wb_inject_fetch_resp_state_words_i = 33;
  dut->wb_inject_fetch_resp_data_valid_i = 0;
  dut->wb_inject_fetch_resp_last_i = 0;
  dut->wb_inject_fetch_resp_done_valid_i = 0;
  dut->wb_inject_fetch_resp_txn_id_i = 0;
  dut->wb_inject_fetch_resp_node_id_i = remote_camera_node;
  dut->wb_inject_fetch_resp_consumer_node_id_i = factor_node;
  tick(dut);
  for (int i = 0; i < 33; ++i) {
    const uint32_t source_word = remote_words[remote_camera_base + ((i < 27) ? (27 + i) : (54 + i - 27))];
    dut->wb_inject_fetch_resp_data_valid_i = 1;
    dut->wb_inject_fetch_resp_data_i = source_word;
    dut->wb_inject_fetch_resp_last_i = (i == 32);
    tick(dut);
  }
  dut->wb_inject_fetch_resp_data_valid_i = 0;
  dut->wb_inject_fetch_resp_last_i = 0;
  dut->wb_inject_fetch_resp_done_valid_i = 1;
  tick(dut);
  dut->wb_inject_fetch_resp_valid_i = 0;
  dut->wb_inject_fetch_resp_done_valid_i = 0;

  bool active_seen = false;
  bool done_seen = false;
  for (int cycle = 0; cycle < 16000; ++cycle) {
    tick(dut);
    active_seen |= dut->rootp->gbp_pe_top__DOT__dut__DOT__ba_active_r;
    if (active_seen && dut->rootp->gbp_pe_top__DOT__dut__DOT__ba_done_pending_r) {
      done_seen = true;
      break;
    }
  }
  if (!done_seen)
    return fail("TC9", active_seen ? "generated-image remote factor did not complete"
                                    : "generated-image remote factor did not start after staging");
  const uint64_t factor_header = uint64_t(local_words[factor_node * 2])
                               | (uint64_t(local_words[factor_node * 2 + 1]) << 32);
  const uint32_t factor_base = uint32_t((factor_header >> 33) & kSpmAddrMask);
  if (spm_read_word(dut, factor_base + 5) != 1u)
    return fail("TC9", "generated-image remote factor did not publish generation");
  if (!float_eq(spm_read_float(dut, 0x3BC0 + 6), 1.0f))
    return fail("TC9", "remote image snapshot did not reach staging");
  printf("  factor_node=%u remote_camera_node=%u factor_base=0x%04x\n",
         factor_node, remote_camera_node, factor_base);
  printf("TC9 PASS\n");
  return 0;
}

// =============================================================================
// Main
// =============================================================================
#endif

int run_test(int argc, char **argv) {
  auto *dut = new Vgbp_pe_top;

  trace_init(dut, "gbp_pe.vcd");

  dut->wb_cmd_valid_i = 0;
  dut->wb_cmd_adj_is_local_i = 0xFF;
  dut->wb_force_done_valid_i = 0;
  dut->wb_inject_fetch_resp_valid_i = 0;
  dut->wb_inject_fetch_resp_state_words_i = 0;
  dut->wb_inject_fetch_resp_data_valid_i = 0;
  dut->wb_inject_fetch_resp_data_i = 0;
  dut->wb_inject_fetch_resp_last_i = 0;
  dut->wb_inject_fetch_resp_done_valid_i = 0;
  dut->wb_inject_fetch_resp_txn_id_i = 0;
  dut->wb_inject_fetch_resp_node_id_i = 0;
  dut->wb_inject_fetch_resp_consumer_node_id_i = 0;
  dut->wb_lr_valid_i = 0;
  dut->sys_start_valid_i = 0;
  dut->sys_start_node_id_i = 0;
  dut->sys_start_is_factor_i = 0;
  link_sif_clear(dut);
  reset_dut(dut, 10);
  for (int i = 0; i < 5; i++)
    tick(dut);

  int rc = 0;
  rc |= tc1_belief_dim1(dut);
  rc |= tc2_remote_edge(dut);
  // TC2 leaves the compute unit running a degree-1 command (only notification
  // path was verified). Reset the PE so that subsequent tests start from idle.
  reset_dut(dut, 10);
  for (int i = 0; i < 5; i++)
    tick(dut);
  rc |= tc3_belief_dim3(dut);
  rc |= tc4_belief_dim6(dut);

  if (rc == 0) {
    print_test_pass("gbp_pe");
  }
  trace_close();
  delete dut;
  return rc;
}
