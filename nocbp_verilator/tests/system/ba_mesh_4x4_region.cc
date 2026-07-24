#include <array>
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <limits>
#include <map>
#include <memory>
#include <set>
#include <sstream>
#include <string>
#include <vector>

#include <svdpi.h>
#include "verilated.h"
#include "Vba_mesh_4x4_region_top.h"
#include "Vba_mesh_4x4_region_top_gbp_pe__pi1.h"
#include "../../common/ramulator_axi_read_bfm.hpp"

namespace {

constexpr int kMeshX = 4;
constexpr int kMeshY = 4;
constexpr int kNumPe = kMeshX * kMeshY;
constexpr int kPhysicalFmaLanes = 9;
constexpr int kFmaPipelineStages = 2;
constexpr int kNumDmaTile = 4;
constexpr int kNumBanks = 8;
constexpr uint32_t kSpmWords = 1u << 14;
constexpr uint32_t kBankWords = 4096;
constexpr uint32_t kDramImageBytes = kNumPe * kSpmWords * sizeof(uint32_t);
constexpr uint32_t kRegionCount = 3;
constexpr uint32_t kDramTotalBytes = kRegionCount * kDramImageBytes;
constexpr uint32_t kVarNodeBase = 128;
constexpr uint32_t kFacNodeBase = 512;
constexpr int kCtxDepth = 8;
constexpr unsigned kRemoteMessageFifoDepth = 4;
constexpr uint32_t kCameraStateWords = 60;
constexpr uint32_t kLandmarkStateWords = 22;
constexpr uint32_t kFactorStateWords = 72;
constexpr uint64_t kTargetMaxCycles = 30000000;
constexpr double kTargetAre = 1.7;

enum SchedulerReason : size_t {
  kSchedLocalReader,
  kSchedMetadataScan,
  kSchedRangeSeed,
  kSchedCmdBackpressure,
  kSchedRemoteBaseWait,
  kSchedRemoteDataWait,
  kSchedLocalBaseWait,
  kSchedReadyQueue,
  kSchedInCompute,
  kSchedMetadataQueue,
  kSchedNodeQueue,
  kSchedUnclassified,
  kSchedulerReasonCount,
};

using PeModel = Vba_mesh_4x4_region_top_gbp_pe__pi1;

using Spm = std::array<std::array<std::vector<uint32_t>, kNumBanks>, kNumPe>;
Spm g_spm;
std::vector<uint64_t> g_dma_dram;
std::array<std::unique_ptr<RamulatorAxiReadBfm>, kNumDmaTile> g_dma_ramulator;
uint64_t g_time = 0;
uint64_t g_last_dma_load_cycles = 0;
uint64_t g_last_dma_store_cycles = 0;
uint32_t g_num_cameras = 20;

bool use_dma_ramulator() {
  const char* value = std::getenv("NOCBP_BA_DMA_RAMULATOR");
  return value != nullptr && std::strcmp(value, "1") == 0;
}

int positive_env_or(const char* name, int fallback) {
  const char* value = std::getenv(name);
  if (value == nullptr) return fallback;
  const int parsed = std::atoi(value);
  return parsed > 0 ? parsed : fallback;
}

struct PerfStats {
  uint64_t pe_slots = 0;
  uint64_t shared_core = 0;
  uint64_t ba_frontend = 0;
  uint64_t fetch = 0;
  uint64_t scheduler_wait = 0;
  uint64_t done_wait = 0;
  uint64_t other = 0;
  uint64_t fetch_req = 0;
  uint64_t fetch_resp = 0;
  uint64_t ba_dispatches = 0;
  uint64_t ba_core_responses = 0;
  uint64_t ba_core_failures = 0;
  uint64_t ba_core_stream_errors = 0;
  uint64_t variable_responses = 0;
  uint64_t variable_failures = 0;
  uint64_t variable_stream_errors = 0;
  uint64_t variable_degree_mismatches = 0;
  std::array<uint64_t, 15> ba_state{};
  std::array<bool, kNumPe> previous_bop_stream_error{};
  std::array<uint8_t, kNumPe> previous_bop_state{};
  std::array<uint64_t, 14> ba_core_state{};
  std::array<uint64_t, 5> ba_load_reason{};
  uint64_t ba_load_issue = 0;
  uint64_t ba_load_response = 0;
  uint64_t ba_load_retry = 0;
  std::array<uint64_t, 12> ba_linearization_state{};
  std::array<uint64_t, 32> ba_huber_state{};
  std::array<uint64_t, 13> ba_huber_exclusive_state{};
  uint64_t huber_lane_wait = 0;
  uint64_t huber_repack_opportunity = 0;
  uint64_t ba_fresh_linearizations = 0;
  uint64_t ba_cached_linearizations = 0;
  std::array<uint64_t, 9> scoreboard_occupancy{};
  uint64_t same_source_parallel = 0;
  uint8_t max_scoreboard_occupancy = 0;
  uint8_t max_same_source_requests = 0;
  std::array<uint64_t, kSchedulerReasonCount> scheduler_reason{};
  std::array<uint64_t, kSchedulerReasonCount> scheduler_raw{};
  std::array<uint64_t, kSchedulerReasonCount> scheduler_factor_reason{};
  std::array<uint64_t, kSchedulerReasonCount> scheduler_variable_reason{};
  uint64_t scheduler_factor_phase = 0;
  uint64_t scheduler_variable_phase = 0;
  std::array<uint8_t, kNumPe> previous_ba_state{};
  std::array<uint8_t, kNumPe> previous_core_state{};
  std::array<uint64_t, kNumPe> pe_shared_core{};
  std::array<uint64_t, kNumPe> pe_ba_frontend{};
  std::array<uint64_t, kNumPe> pe_fetch{};
  std::array<uint64_t, kNumPe> pe_scheduler{};
  std::array<uint64_t, kNumPe> pe_done_wait{};
  std::array<uint64_t, kNumPe> pe_other{};
  std::array<std::array<uint64_t, kSchedulerReasonCount>, kNumPe> pe_scheduler_reason{};
  std::array<std::array<uint64_t, 7>, kNumPe> pull_server_state{};
  std::array<uint64_t, kNumPe> pull_req_fifo_occupancy_sum{};
  std::array<uint64_t, kNumPe> pull_req_fifo_full_cycles{};
  std::array<uint8_t, kNumPe> pull_req_fifo_peak{};
  std::array<uint64_t, kNumPe> pe8_remote_wait_source{};
  uint64_t pe8_remote_wait_unattributed = 0;
  uint64_t fma_lane_issues = 0;
  uint64_t fma_core_lane_issues = 0;
  uint64_t fma_ba_lane_issues = 0;
  uint64_t converted_add_mul_requests = 0;
  uint64_t converted_add_mul_blocked_lane_cycles = 0;
  uint64_t converted_add_mul_blocked_pe_cycles = 0;
  uint8_t physical_fma_peak_issues = 0;
  uint64_t fma_active_lane_cycles = 0;
  uint64_t fma_active_stage_cycles = 0;
  uint64_t fma_any_active_cycles = 0;
  std::array<uint64_t, 13> fma_issue_width{};
  std::array<uint64_t, 16> fma_ba_client_issues{};
  uint64_t div_busy_cycles = 0;
  uint64_t div_core_busy_cycles = 0;
  uint64_t div_ba_busy_cycles = 0;
  uint64_t div_accepts = 0;
  uint64_t fma_div_simultaneous_cycles = 0;
  uint64_t remote_wait_source_credit_cycles = 0;
  uint64_t remote_wait_notification_fifo_cycles = 0;
  uint64_t remote_wait_inflight_response_cycles = 0;
  uint64_t chip_cycles = 0;
  uint64_t chip_active_fma_lanes = 0;
  uint64_t chip_busy_dividers = 0;
  uint64_t chip_any_compute_cycles = 0;
  uint16_t chip_peak_active_fma_lanes = 0;
  uint8_t chip_peak_busy_dividers = 0;
  std::array<uint16_t, kNumPe> previous_fma_issue_mask{};
  std::array<uint64_t, kNumPe> pe_fma_lane_issues{};
  std::array<uint64_t, kNumPe> pe_fma_active_lane_cycles{};
  std::array<uint64_t, kNumPe> pe_fma_any_active_cycles{};
  std::array<uint64_t, kNumPe> pe_div_busy_cycles{};
  std::array<uint64_t, kNumPe> pe_simultaneous_cycles{};
  std::array<uint64_t, kNumPe> remote_message_active_accepts{};
  std::array<uint64_t, kNumPe> remote_message_unmatched_accepts{};
  std::array<uint64_t, kNumPe> remote_message_budget_accepts{};
  std::array<uint64_t, kNumPe> remote_node128_active_accepts{};
  std::array<uint64_t, kNumPe> remote_node128_unmatched_accepts{};
  std::array<bool, kNumPe> ldlt_probe_valid{};
  std::array<std::array<std::array<double, 6>, 6>, kNumPe> ldlt_probe_a{};
  std::array<std::array<std::array<double, 7>, 6>, kNumPe> ldlt_probe_b{};
  std::array<uint32_t, kNumPe> ldlt_probe_op_id{};
  std::array<uint16_t, kNumPe> ldlt_probe_node{};
  std::array<uint8_t, kNumPe> ldlt_probe_direction{};
  std::array<uint8_t, kNumPe> ldlt_probe_op{};
  std::array<uint32_t, kNumPe> ldlt_probe_diag_lambda{};
  uint64_t ldlt_probe_count = 0;
  uint64_t ldlt_probe_singular = 0;
  uint64_t ldlt_probe_command_mismatches = 0;
  uint64_t ldlt_probe_elements = 0;
  std::array<uint64_t, 2> ldlt_probe_solves_by_class{};
  std::array<uint64_t, 2> ldlt_probe_elements_by_class{};
  std::array<double, 2> ldlt_loading_max_abs_by_class{};
  uint64_t belief_loading_probe_count = 0;
  uint64_t belief_loading_probe_singular = 0;
  double belief_loading_max_abs = 0.0;
  bool belief_debug_printed = false;
  uint32_t belief_debug_beats = 0;
  bool factor814_schur_input_printed = false;
  bool factor814_schur_output_printed = false;
  bool factor814_writeback_printed = false;
  std::array<uint8_t, kNumPe> previous_schur_state{};
  bool first_negative_schur_printed = false;
  uint64_t negative_schur_messages = 0;
  double most_negative_schur_diag = 0.0;
  uint64_t ldlt_rtl_over_1m = 0;
  uint64_t ldlt_rtl_over_10m = 0;
  uint64_t ldlt_rtl_over_100m = 0;
  uint64_t ldlt_rtl_over_1pct = 0;
  uint64_t ldlt_rtl_over_10pct = 0;
  uint64_t ldlt_loading_over_1pct = 0;
  uint64_t ldlt_loading_over_10pct = 0;
  double ldlt_rtl_max_abs = 0.0;
  double ldlt_rtl_max_rel = 0.0;
  double ldlt_loading_max_abs = 0.0;
  double ldlt_loading_max_rel = 0.0;
  uint32_t ldlt_worst_op_id = 0;
  uint16_t ldlt_worst_node = 0;
  uint8_t ldlt_worst_direction = 0;
  uint8_t ldlt_worst_op = 0;
  uint8_t ldlt_worst_dim = 0;
  uint8_t ldlt_worst_nrhs = 0;
  uint8_t ldlt_worst_row = 0;
  uint8_t ldlt_worst_rhs = 0;
  double ldlt_worst_rtl = 0.0;
  double ldlt_worst_reference = 0.0;
  std::array<std::array<double, 6>, 6> ldlt_worst_a{};
  std::array<std::array<double, 7>, 6> ldlt_worst_b{};
};

bool partial_pivot_solve(double a[6][6], double b[6][7], int dim, int nrhs,
                         double x[6][7]) {
  for (int col = 0; col < dim; ++col) {
    int pivot = col;
    for (int row = col + 1; row < dim; ++row) {
      if (std::fabs(a[row][col]) > std::fabs(a[pivot][col])) pivot = row;
    }
    if (!std::isfinite(a[pivot][col]) || std::fabs(a[pivot][col]) < 1e-12)
      return false;
    if (pivot != col) {
      for (int j = 0; j < dim; ++j) std::swap(a[pivot][j], a[col][j]);
      for (int rhs = 0; rhs < nrhs; ++rhs) std::swap(b[pivot][rhs], b[col][rhs]);
    }
    for (int row = col + 1; row < dim; ++row) {
      const double scale = a[row][col] / a[col][col];
      a[row][col] = 0.0;
      for (int j = col + 1; j < dim; ++j) a[row][j] -= scale * a[col][j];
      for (int rhs = 0; rhs < nrhs; ++rhs) b[row][rhs] -= scale * b[col][rhs];
    }
  }
  for (int rhs = 0; rhs < nrhs; ++rhs) {
    for (int row = dim - 1; row >= 0; --row) {
      double value = b[row][rhs];
      for (int col = row + 1; col < dim; ++col) value -= a[row][col] * x[col][rhs];
      x[row][rhs] = value / a[row][row];
    }
  }
  return true;
}

template <typename Wide>
uint32_t packed_field(const Wide& value, unsigned index, unsigned width) {
  const unsigned bit = index * width;
  const unsigned word = bit / 32;
  const unsigned shift = bit % 32;
  uint64_t bits = uint64_t(value[word]) >> shift;
  if (shift + width > 32) bits |= uint64_t(value[word + 1]) << (32 - shift);
  return uint32_t(bits & ((uint64_t{1} << width) - 1));
}

std::array<PeModel*, kNumPe> pe_models(Vba_mesh_4x4_region_top* dut) {
  return {{
      dut->__PVT__ba_mesh_4x4_region_top__DOT__g_pe_r__BRA__0__KET____DOT__g_pe_c__BRA__0__KET____DOT__pe,
      dut->__PVT__ba_mesh_4x4_region_top__DOT__g_pe_r__BRA__0__KET____DOT__g_pe_c__BRA__1__KET____DOT__pe,
      dut->__PVT__ba_mesh_4x4_region_top__DOT__g_pe_r__BRA__0__KET____DOT__g_pe_c__BRA__2__KET____DOT__pe,
      dut->__PVT__ba_mesh_4x4_region_top__DOT__g_pe_r__BRA__0__KET____DOT__g_pe_c__BRA__3__KET____DOT__pe,
      dut->__PVT__ba_mesh_4x4_region_top__DOT__g_pe_r__BRA__1__KET____DOT__g_pe_c__BRA__0__KET____DOT__pe,
      dut->__PVT__ba_mesh_4x4_region_top__DOT__g_pe_r__BRA__1__KET____DOT__g_pe_c__BRA__1__KET____DOT__pe,
      dut->__PVT__ba_mesh_4x4_region_top__DOT__g_pe_r__BRA__1__KET____DOT__g_pe_c__BRA__2__KET____DOT__pe,
      dut->__PVT__ba_mesh_4x4_region_top__DOT__g_pe_r__BRA__1__KET____DOT__g_pe_c__BRA__3__KET____DOT__pe,
      dut->__PVT__ba_mesh_4x4_region_top__DOT__g_pe_r__BRA__2__KET____DOT__g_pe_c__BRA__0__KET____DOT__pe,
      dut->__PVT__ba_mesh_4x4_region_top__DOT__g_pe_r__BRA__2__KET____DOT__g_pe_c__BRA__1__KET____DOT__pe,
      dut->__PVT__ba_mesh_4x4_region_top__DOT__g_pe_r__BRA__2__KET____DOT__g_pe_c__BRA__2__KET____DOT__pe,
      dut->__PVT__ba_mesh_4x4_region_top__DOT__g_pe_r__BRA__2__KET____DOT__g_pe_c__BRA__3__KET____DOT__pe,
      dut->__PVT__ba_mesh_4x4_region_top__DOT__g_pe_r__BRA__3__KET____DOT__g_pe_c__BRA__0__KET____DOT__pe,
      dut->__PVT__ba_mesh_4x4_region_top__DOT__g_pe_r__BRA__3__KET____DOT__g_pe_c__BRA__1__KET____DOT__pe,
      dut->__PVT__ba_mesh_4x4_region_top__DOT__g_pe_r__BRA__3__KET____DOT__g_pe_c__BRA__2__KET____DOT__pe,
      dut->__PVT__ba_mesh_4x4_region_top__DOT__g_pe_r__BRA__3__KET____DOT__g_pe_c__BRA__3__KET____DOT__pe,
  }};
}

void sample_perf(PerfStats& stats, Vba_mesh_4x4_region_top* dut,
                 const std::array<PeModel*, kNumPe>& pes) {
  unsigned chip_active_fma_lanes = 0;
  unsigned chip_busy_dividers = 0;
  for (int pe = 0; pe < kNumPe; ++pe) {
    const auto* model = pes[pe];
    const unsigned pull_state =
        model->__PVT__u_pull_server__DOT__state_r;
    const unsigned pull_req_occupancy =
        model->__PVT__u_noc_adapter__DOT__rx__DOT__req_count_r;
    if (pull_state < stats.pull_server_state[pe].size())
      ++stats.pull_server_state[pe][pull_state];
    stats.pull_req_fifo_occupancy_sum[pe] += pull_req_occupancy;
    stats.pull_req_fifo_full_cycles[pe] += pull_req_occupancy == 16;
    stats.pull_req_fifo_peak[pe] = std::max(
        stats.pull_req_fifo_peak[pe], uint8_t(pull_req_occupancy));
    const unsigned ba_state = model->__PVT__u_compute_subsystem__DOT__ba_state_r;
    const unsigned core_state =
        model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__state_r;
    const bool core_active = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__active_r;
    const auto& active_core_cmd =
        model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__cmd_r;
    const auto& debug_operand =
        model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__core_operand;
    if (pe == 11 && unsigned(active_core_cmd.__PVT__op) == 1u &&
        unsigned(active_core_cmd.__PVT__node_id) == 128u &&
        model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__core_operand_valid &&
        model->__PVT__u_compute_subsystem__DOT__wrapper_operand_ready &&
        stats.belief_debug_beats < 64) {
      std::printf("belief_beat index=%u kind=%u last=%u base=%u data=",
                  stats.belief_debug_beats, unsigned(debug_operand.__PVT__kind),
                  unsigned(debug_operand.__PVT__last),
                  unsigned(model->__PVT__u_compute_subsystem__DOT__u_op_asm__DOT__rse_desc_base_r));
      for (int word = 0; word < 16; ++word) {
        const uint32_t bits = debug_operand.__PVT__data[word];
        float value = 0.0f;
        std::memcpy(&value, &bits, sizeof(value));
        std::printf("%s%.9g", word == 0 ? "" : ",", double(value));
      }
      std::printf("\n");
      ++stats.belief_debug_beats;
    }
    const unsigned schur_state =
        model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_schur__DOT__state_r;
    const bool factor814 = pe == 11 && unsigned(active_core_cmd.__PVT__node_id) == 679u;
    auto debug_float = [](uint32_t bits) {
      float value = 0.0f;
      std::memcpy(&value, &bits, sizeof(value));
      return value;
    };
    if (schur_state == 4 && stats.previous_schur_state[pe] != 4) {
      const int dim = unsigned(active_core_cmd.__PVT__dim_i) == 2 ? 6
                    : unsigned(active_core_cmd.__PVT__dim_i) == 1 ? 3 : 1;
      const int diagonal_index[6] = {0, 6, 11, 15, 18, 20};
      bool negative = false;
      for (int row = 0; row < dim; ++row) {
        const int packed = dim == 3 ? (row == 0 ? 0 : row == 1 ? 3 : 5)
                                    : diagonal_index[row];
        const double diagonal = debug_float(
            model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_schur__DOT__msg_L[packed]);
        negative |= std::signbit(diagonal);
        stats.most_negative_schur_diag =
            std::min(stats.most_negative_schur_diag, diagonal);
      }
      stats.negative_schur_messages += negative;
      if (negative && !stats.first_negative_schur_printed) {
        std::printf("first_negative_schur pe=%d node=%u direction=%u dst=%u dim=%d "
                    "diag_lambda=%.9g eta=",
                    pe, unsigned(active_core_cmd.__PVT__node_id),
                    unsigned(active_core_cmd.__PVT__direction), unsigned(active_core_cmd.__PVT__dst_addr), dim,
                    double(debug_float(stats.ldlt_probe_diag_lambda[pe])));
        for (int i = 0; i < dim; ++i) {
          const uint32_t bits = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_schur__DOT__msg_eta[i];
          std::printf("%s%.9g", i == 0 ? "" : ",", double(debug_float(bits)));
        }
        std::printf(" lambda=");
        const int packed_count = dim * (dim + 1) / 2;
        for (int i = 0; i < packed_count; ++i) {
          const uint32_t bits = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_schur__DOT__msg_L[i];
          std::printf("%s%.9g", i == 0 ? "" : ",", double(debug_float(bits)));
        }
        std::printf(" factor_eta=");
        for (int i = 0; i < dim; ++i) {
          const uint32_t bits = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_schur__DOT__factor_eta[i];
          std::printf("%s%.9g", i == 0 ? "" : ",", double(debug_float(bits)));
        }
        std::printf(" factor_lambda=");
        for (int i = 0; i < packed_count; ++i) {
          const uint32_t bits = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_schur__DOT__factor_L[i];
          std::printf("%s%.9g", i == 0 ? "" : ",", double(debug_float(bits)));
        }
        std::printf(" Lio=");
        for (int row = 0; row < dim; ++row) {
          for (int col = 0; col < 6; ++col) {
            const uint32_t bits = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_schur__DOT__L_io[row][col];
            std::printf("%s%.9g", (row == 0 && col == 0) ? "" : ",",
                        double(debug_float(bits)));
          }
        }
        std::printf(" solveX=");
        for (int row = 0; row < 6; ++row) {
          for (int col = 0; col < dim + 1; ++col) {
            const uint32_t bits = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_schur__DOT__solve_X[row][col];
            std::printf("%s%.9g", (row == 0 && col == 0) ? "" : ",",
                        double(debug_float(bits)));
          }
        }
        std::printf(" cavityA=");
        for (int row = 0; row < 6; ++row) {
          for (int col = 0; col < 6; ++col)
            std::printf("%s%.9g", (row == 0 && col == 0) ? "" : ",",
                        stats.ldlt_probe_a[pe][row][col]);
        }
        std::printf(" cavityB=");
        for (int row = 0; row < 6; ++row) {
          for (int col = 0; col < dim + 1; ++col)
            std::printf("%s%.9g", (row == 0 && col == 0) ? "" : ",",
                        stats.ldlt_probe_b[pe][row][col]);
        }
        std::printf("\n");
        stats.first_negative_schur_printed = true;
      }
    }
    stats.previous_schur_state[pe] = uint8_t(schur_state);
    if (factor814 && schur_state == 1 && !stats.factor814_schur_input_printed) {
      std::printf("factor814_schur_input eta=");
      for (int i = 0; i < 3; ++i) {
        const uint32_t bits = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_schur__DOT__factor_eta[i];
        std::printf("%s%.9g", i == 0 ? "" : ",", double(debug_float(bits)));
      }
      std::printf(" lambda=");
      for (int i = 0; i < 6; ++i) {
        const uint32_t bits = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_schur__DOT__factor_L[i];
        std::printf("%s%.9g", i == 0 ? "" : ",", double(debug_float(bits)));
      }
      std::printf(" Lio=");
      for (int row = 0; row < 3; ++row) {
        for (int col = 0; col < 6; ++col) {
          const uint32_t bits = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_schur__DOT__L_io[row][col];
          std::printf("%s%.9g", (row == 0 && col == 0) ? "" : ",",
                      double(debug_float(bits)));
        }
      }
      std::printf(" solveX=");
      for (int row = 0; row < 6; ++row) {
        for (int col = 0; col < 4; ++col) {
          const uint32_t bits = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_schur__DOT__solve_X[row][col];
          std::printf("%s%.9g", (row == 0 && col == 0) ? "" : ",",
                      double(debug_float(bits)));
        }
      }
      std::printf(" old_eta=");
      for (int i = 0; i < 3; ++i) {
        const uint32_t bits = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_schur__DOT__old_msg_eta[i];
        std::printf("%s%.9g", i == 0 ? "" : ",", double(debug_float(bits)));
      }
      std::printf(" old_lambda=");
      for (int i = 0; i < 6; ++i) {
        const uint32_t bits = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_schur__DOT__old_msg_L[i];
        std::printf("%s%.9g", i == 0 ? "" : ",", double(debug_float(bits)));
      }
      std::printf("\n");
      stats.factor814_schur_input_printed = true;
    }
    if (factor814 && schur_state == 4 && !stats.factor814_schur_output_printed) {
      std::printf("factor814_schur_output eta=");
      for (int i = 0; i < 3; ++i) {
        const uint32_t bits = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_schur__DOT__msg_eta[i];
        std::printf("%s%.9g", i == 0 ? "" : ",", double(debug_float(bits)));
      }
      std::printf(" lambda=");
      for (int i = 0; i < 6; ++i) {
        const uint32_t bits = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_schur__DOT__msg_L[i];
        std::printf("%s%.9g", i == 0 ? "" : ",", double(debug_float(bits)));
      }
      std::printf("\n");
      stats.factor814_schur_output_printed = true;
    }
    if (factor814
        && model->__PVT__u_compute_subsystem__DOT__wrapper_wb_valid
        && !stats.factor814_writeback_printed) {
      std::printf("factor814_writeback addr=%u data=",
                  unsigned(model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_wbp__DOT__addr_r));
      for (int i = 0; i < 9; ++i) {
        const uint32_t bits = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_wbp__DOT__payload_r[i];
        std::printf("%s%.9g", i == 0 ? "" : ",", double(debug_float(bits)));
      }
      std::printf("\n");
      stats.factor814_writeback_printed = true;
    }
    if (model->__PVT__u_compute_subsystem__DOT__wrapper_wb_valid
        && unsigned(model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_wbp__DOT__addr_r) == 7435u
        && !factor814) {
      std::printf("factor814_overwriter op=%u node=%u factor=%u dst=%u data=",
                  unsigned(active_core_cmd.__PVT__op), unsigned(active_core_cmd.__PVT__node_id),
                  unsigned(active_core_cmd.__PVT__factor_id),
                  unsigned(active_core_cmd.__PVT__dst_addr));
      for (int i = 0; i < 9; ++i) {
        const uint32_t bits = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_wbp__DOT__payload_r[i];
        std::printf("%s%.9g", i == 0 ? "" : ",", double(debug_float(bits)));
      }
      std::printf("\n");
    }
    const unsigned ldlt_state =
        model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__gen_internal_ldlt__DOT__u_ldlt__DOT__state_r;
    if (ldlt_state == 3 &&
        (!stats.ldlt_probe_valid[pe] || unsigned(active_core_cmd.__PVT__op) == 1u)) {
      const auto& ldlt = *model;
      const auto& cmd = active_core_cmd;
      for (int row = 0; row < 6; ++row) {
        for (int col = 0; col < 6; ++col) {
          const uint32_t bits = ldlt.__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__gen_internal_ldlt__DOT__u_ldlt__DOT__A[row][col];
          float value;
          std::memcpy(&value, &bits, sizeof(value));
          stats.ldlt_probe_a[pe][row][col] = value;
        }
        for (int rhs = 0; rhs < 7; ++rhs) {
          const uint32_t bits = ldlt.__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__gen_internal_ldlt__DOT__u_ldlt__DOT__B[row][rhs];
          float value;
          std::memcpy(&value, &bits, sizeof(value));
          stats.ldlt_probe_b[pe][row][rhs] = value;
        }
      }
      stats.ldlt_probe_op_id[pe] = cmd.__PVT__op_id;
      stats.ldlt_probe_node[pe] = cmd.__PVT__node_id;
      stats.ldlt_probe_direction[pe] = cmd.__PVT__direction;
      stats.ldlt_probe_op[pe] = cmd.__PVT__op;
      stats.ldlt_probe_diag_lambda[pe] = cmd.__PVT__diag_lambda;
      stats.ldlt_probe_valid[pe] = true;
      if (unsigned(cmd.__PVT__op) == 1u) {
        const int dim = unsigned(cmd.__PVT__dim_i) == 2 ? 6 : unsigned(cmd.__PVT__dim_i) == 1 ? 3 : 1;
        double a_unreg[6][6]{}, a_reg[6][6]{};
        double b_unreg[6][7]{}, b_reg[6][7]{};
        double x_unreg[6][7]{}, x_reg[6][7]{};
        float diag_lambda = 0.0f;
        const uint32_t diag_lambda_bits = stats.ldlt_probe_diag_lambda[pe];
        std::memcpy(&diag_lambda, &diag_lambda_bits, sizeof(diag_lambda));
        for (int row = 0; row < dim; ++row) {
          for (int col = 0; col < dim; ++col) {
            a_unreg[row][col] = stats.ldlt_probe_a[pe][row][col];
            a_reg[row][col] = a_unreg[row][col] + (row == col ? diag_lambda : 0.0);
          }
          b_unreg[row][0] = stats.ldlt_probe_b[pe][row][0];
          b_reg[row][0] = b_unreg[row][0];
        }
        const bool unreg_ok = partial_pivot_solve(a_unreg, b_unreg, dim, 1, x_unreg);
        const bool reg_ok = partial_pivot_solve(a_reg, b_reg, dim, 1, x_reg);
        if (pe == 11 && unsigned(cmd.__PVT__node_id) == 128u && !stats.belief_debug_printed) {
          std::printf("belief_probe pe=%d node=%u dim=%d diag=%.9g eta=", pe,
                      unsigned(cmd.__PVT__node_id), dim, double(diag_lambda));
          for (int row = 0; row < dim; ++row)
            std::printf("%s%.9g", row == 0 ? "" : ",", stats.ldlt_probe_b[pe][row][0]);
          std::printf(" lambda=");
          for (int row = 0; row < dim; ++row) {
            for (int col = 0; col < dim; ++col)
              std::printf("%s%.9g", (row == 0 && col == 0) ? "" : ",",
                          stats.ldlt_probe_a[pe][row][col]);
          }
          if (reg_ok) {
            std::printf(" mu_loaded=");
            for (int row = 0; row < dim; ++row)
              std::printf("%s%.9g", row == 0 ? "" : ",", x_reg[row][0]);
          }
          std::printf("\n");
          stats.belief_debug_printed = true;
        }
        ++stats.belief_loading_probe_count;
        if (!unreg_ok || !reg_ok) {
          ++stats.belief_loading_probe_singular;
        } else {
          for (int row = 0; row < dim; ++row) {
            stats.belief_loading_max_abs = std::max(
                stats.belief_loading_max_abs, std::fabs(x_reg[row][0] - x_unreg[row][0]));
          }
        }
        stats.ldlt_probe_valid[pe] = false;
      }
    }
    const bool fetch_active = ((dut->tx_fetch_req_active_o >> pe) & 1u) ||
                              ((dut->tx_fetch_resp_active_o >> pe) & 1u);
    const bool scheduler_active = model->__PVT__u_control_subsystem__DOT__scheduler_has_any_pending ||
                                  model->__PVT__u_control_subsystem__DOT__context_any_valid;
    const bool remote_message_valid =
        model->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__remote_message_count_r != 0;
    const bool remote_message_ready = model->__PVT__fetch_remote_message_ready;
    if (remote_message_valid && remote_message_ready) {
      const unsigned remote_consumer = model->__PVT__fetch_remote_message_consumer_node_id;
      if (model->__PVT__u_control_subsystem__DOT__remote_stream_ctx_active)
        ++stats.remote_message_active_accepts[pe];
      else if (!model->__PVT__u_control_subsystem__DOT__remote_message_ctx_found)
        ++stats.remote_message_unmatched_accepts[pe];
      else if (model->__PVT__u_control_subsystem__DOT__remote_stream_ctx_owned)
        ++stats.remote_message_budget_accepts[pe];
      if (remote_consumer == 128) {
        if (model->__PVT__u_control_subsystem__DOT__remote_stream_ctx_active)
          ++stats.remote_node128_active_accepts[pe];
        else if (!model->__PVT__u_control_subsystem__DOT__remote_message_ctx_found)
          ++stats.remote_node128_unmatched_accepts[pe];
      }
    }
    const bool done = (dut->region_done_o >> pe) & 1u;
    const uint16_t fma_issue_mask = uint16_t(
        model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_shared_fp_fabric__DOT__selected_fma_valid);
    const uint16_t fma_ba_mask = uint16_t(
        model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_shared_fp_fabric__DOT__lane_uses_ba);
    const uint16_t fma_pipeline_mask = uint16_t(
        fma_issue_mask | stats.previous_fma_issue_mask[pe]);
    const unsigned fma_issues = __builtin_popcount(unsigned(fma_issue_mask));
    const unsigned fma_ba_issues = __builtin_popcount(unsigned(fma_issue_mask & fma_ba_mask));
    const unsigned fma_active_lanes = __builtin_popcount(unsigned(fma_pipeline_mask));
    const uint8_t aux_request_mask = uint8_t(
        model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__core_aux_fma_req_valid);
    const uint8_t aux_ready_mask = uint8_t(
        model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__core_aux_fma_req_ready);
    const unsigned converted_requests = __builtin_popcount(unsigned(aux_request_mask));
    const unsigned converted_blocked = __builtin_popcount(
        unsigned(aux_request_mask & uint8_t(~aux_ready_mask)));
    const unsigned div_cycle = unsigned(
        model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_shared_fp_fabric__DOT__u_div__DOT__divSqrtRecFN__DOT__divSqrtTwoBitPerIter__DOT__divSqrtRecFN_2bit__DOT__divSqrtRecFNToRaw__DOT__cycleNum);
    const bool div_busy = div_cycle != 0;
    const bool div_owner_ba = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_shared_fp_fabric__DOT__div_owner_ba_r;
    const bool div_accept = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_shared_fp_fabric__DOT__div_in_valid;

    stats.fma_lane_issues += fma_issues;
    stats.fma_ba_lane_issues += fma_ba_issues;
    stats.fma_core_lane_issues += fma_issues - fma_ba_issues;
    stats.converted_add_mul_requests += converted_requests;
    stats.converted_add_mul_blocked_lane_cycles += converted_blocked;
    stats.converted_add_mul_blocked_pe_cycles += converted_blocked != 0;
    stats.physical_fma_peak_issues = std::max(
        stats.physical_fma_peak_issues, uint8_t(fma_issues));
    stats.fma_active_lane_cycles += fma_active_lanes;
    stats.fma_active_stage_cycles += fma_issues
                                  + __builtin_popcount(unsigned(stats.previous_fma_issue_mask[pe]));
    stats.fma_any_active_cycles += fma_pipeline_mask != 0;
    ++stats.fma_issue_width[fma_issues];
    stats.div_busy_cycles += div_busy;
    stats.div_core_busy_cycles += div_busy && !div_owner_ba;
    stats.div_ba_busy_cycles += div_busy && div_owner_ba;
    stats.div_accepts += div_accept;
    stats.fma_div_simultaneous_cycles += (fma_pipeline_mask != 0) && div_busy;
    stats.pe_fma_lane_issues[pe] += fma_issues;
    stats.pe_fma_active_lane_cycles[pe] += fma_active_lanes;
    stats.pe_fma_any_active_cycles[pe] += fma_pipeline_mask != 0;
    stats.pe_div_busy_cycles[pe] += div_busy;
    stats.pe_simultaneous_cycles[pe] += (fma_pipeline_mask != 0) && div_busy;
    chip_active_fma_lanes += fma_active_lanes;
    chip_busy_dividers += div_busy;
    for (int lane = 0; lane < kPhysicalFmaLanes; ++lane) {
      if (((fma_issue_mask & fma_ba_mask) >> lane) & 1u) {
        const unsigned tag = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_shared_fp_fabric__DOT__selected_ba_tag[lane];
        ++stats.fma_ba_client_issues[(tag >> 4) & 0xfu];
      }
    }
    stats.previous_fma_issue_mask[pe] = fma_issue_mask;
    const bool variable_done =
        model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__done_hold_valid_r
        && model->__PVT__u_compute_subsystem__DOT__wrapper_done_ready
        && model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__done_op_r == 1;
    if (variable_done) {
      const bool failed =
          model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_fail_r;
      const bool stream_error =
          model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_stream_error_r;
      const bool degree_mismatch =
          model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_degree_mismatch_r;
      ++stats.variable_responses;
      stats.variable_failures += failed;
      stats.variable_stream_errors += stream_error;
      stats.variable_degree_mismatches += degree_mismatch;
      if ((failed || stream_error || degree_mismatch)
          && (stats.variable_failures + stats.variable_stream_errors
              + stats.variable_degree_mismatches == 1)) {
        std::printf("variable_failure pe=%d node=%u fail=%u stream_error=%u degree_mismatch=%u\n",
                    pe,
                    unsigned(model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__done_node_id_r),
                    unsigned(failed), unsigned(stream_error), unsigned(degree_mismatch));
      }
    }
    const bool bop_stream_error =
        model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__bop_stream_error;
    if (bop_stream_error && !stats.previous_bop_stream_error[pe]) {
      const auto& operand =
          model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__core_operand;
      const auto& command =
          model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__cmd_r;
      std::printf("bop_stream_error pe=%d node=%u expected_op_id=%u beat_op_id=%u beat_kind=%u "
                  "unpacker_state=%u previous_unpacker_state=%u core_state=%u prior_count=%u "
                  "msg_in_count=%u msg_out_count=%u wrapper_desc_idx=%u stream_desc_count=%u\n",
                  pe, unsigned(command.__PVT__node_id), unsigned(command.__PVT__op_id),
                  unsigned(operand.__PVT__op_id), unsigned(operand.__PVT__kind),
                  unsigned(model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_bop__DOT__state_r),
                  unsigned(stats.previous_bop_state[pe]),
                  unsigned(model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__state_r),
                  unsigned(model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_bop__DOT__prior_cnt_r),
                  unsigned(model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_bop__DOT__msg_in_cnt_r),
                  unsigned(model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_bop__DOT__msg_out_cnt_r),
                  unsigned(model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__desc_idx_r),
                  unsigned(model->__PVT__u_control_subsystem__DOT__stream_descriptor_count_r));
    }
    stats.previous_bop_stream_error[pe] = bop_stream_error;
    stats.previous_bop_state[pe] =
        model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_bop__DOT__state_r;
    ++stats.pe_slots;
    stats.fetch_req += (dut->tx_fetch_req_active_o >> pe) & 1u;
    stats.fetch_resp += (dut->tx_fetch_resp_active_o >> pe) & 1u;
    const unsigned scoreboard_occupancy =
        model->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__in_flight_count_r;
    if (scoreboard_occupancy < stats.scoreboard_occupancy.size())
      ++stats.scoreboard_occupancy[scoreboard_occupancy];
    if (scoreboard_occupancy > stats.max_scoreboard_occupancy)
      stats.max_scoreboard_occupancy = uint8_t(scoreboard_occupancy);
    const uint64_t inflight_valid =
        model->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__inflight_valid_r;
    unsigned same_source_max = 0;
    for (int txn = 0; txn < 64; ++txn) {
      if (((inflight_valid >> txn) & 1u) == 0) continue;
      const uint64_t desc = model->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__inflight_desc_r[txn];
      const unsigned source = unsigned((desc >> 7) & 0x7ffu);
      unsigned source_count = 0;
      for (int other = 0; other < 64; ++other) {
        if (((inflight_valid >> other) & 1u) == 0) continue;
        const uint64_t other_desc =
            model->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__inflight_desc_r[other];
        source_count += unsigned(((other_desc >> 7) & 0x7ffu) == source);
      }
      if (source_count > same_source_max) same_source_max = source_count;
    }
    stats.same_source_parallel += same_source_max > 1;
    if (same_source_max > stats.max_same_source_requests)
      stats.max_same_source_requests = uint8_t(same_source_max);
    if (stats.previous_ba_state[pe] == 0 && ba_state != 0) ++stats.ba_dispatches;
    if (ba_state < stats.ba_state.size()) ++stats.ba_state[ba_state];
    if (ba_state != 0 && core_state < stats.ba_core_state.size()) {
      ++stats.ba_core_state[core_state];
    }
    if (ba_state != 0 && stats.previous_core_state[pe] != 1 && core_state == 1) {
      ++stats.ba_core_responses;
      const bool core_failed =
          model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_fail_r;
      stats.ba_core_failures += core_failed;
      stats.ba_core_stream_errors +=
          model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_stream_error_r;
      if (stats.ldlt_probe_valid[pe]) {
        const auto& cmd =
            model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__cmd_r;
        const bool command_matches =
            stats.ldlt_probe_op_id[pe] == unsigned(cmd.__PVT__op_id);
        stats.ldlt_probe_command_mismatches += !command_matches;
        if (command_matches) {
        const bool belief_solve = stats.ldlt_probe_op[pe] == 1;
        const unsigned dim_code = belief_solve ? unsigned(cmd.__PVT__dim_i) : unsigned(cmd.__PVT__dim_o);
        const int dim = dim_code == 2 ? 6 : dim_code == 1 ? 3 : 1;
        const int nrhs = belief_solve ? 1
            : (unsigned(cmd.__PVT__dim_i) == 2 ? 6 : unsigned(cmd.__PVT__dim_i) == 1 ? 3 : 1) + 1;
        float diag_lambda = 0.0f;
        const uint32_t diag_lambda_bits = stats.ldlt_probe_diag_lambda[pe];
        std::memcpy(&diag_lambda, &diag_lambda_bits, sizeof(diag_lambda));
        double a_unreg[6][6]{};
        double a_reg[6][6]{};
        double b_unreg[6][7]{};
        double b_reg[6][7]{};
        double x_unreg[6][7]{};
        double x_reg[6][7]{};
        for (int row = 0; row < dim; ++row) {
          for (int col = 0; col < dim; ++col) {
            a_unreg[row][col] = stats.ldlt_probe_a[pe][row][col];
            a_reg[row][col] = a_unreg[row][col] + (row == col ? diag_lambda : 0.0);
          }
          for (int rhs = 0; rhs < nrhs; ++rhs) {
            b_unreg[row][rhs] = stats.ldlt_probe_b[pe][row][rhs];
            b_reg[row][rhs] = b_unreg[row][rhs];
          }
        }
        const bool unreg_ok = partial_pivot_solve(a_unreg, b_unreg, dim, nrhs, x_unreg);
        const bool reg_ok = partial_pivot_solve(a_reg, b_reg, dim, nrhs, x_reg);
        ++stats.ldlt_probe_count;
        const unsigned solve_class = belief_solve ? 1u : 0u;
        ++stats.ldlt_probe_solves_by_class[solve_class];
        if (!unreg_ok || !reg_ok) {
          ++stats.ldlt_probe_singular;
        } else {
          stats.ldlt_probe_elements += uint64_t(dim) * uint64_t(nrhs);
          stats.ldlt_probe_elements_by_class[solve_class] +=
              uint64_t(dim) * uint64_t(nrhs);
          const auto& solve_x =
              model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__ldlt_X_hold_r;
          for (int row = 0; row < dim; ++row) {
            for (int rhs = 0; rhs < nrhs; ++rhs) {
              const uint32_t bits = packed_field(solve_x, row * 7 + rhs, 32);
              float rtl_value;
              std::memcpy(&rtl_value, &bits, sizeof(rtl_value));
              const double rtl_abs = std::fabs(double(rtl_value) - x_reg[row][rhs]);
              const double rtl_rel = rtl_abs / std::max(1e-9, std::fabs(x_reg[row][rhs]));
              const double loading_abs = std::fabs(x_reg[row][rhs] - x_unreg[row][rhs]);
              const double loading_rel = loading_abs / std::max(1e-9, std::fabs(x_unreg[row][rhs]));
              if (rtl_abs > stats.ldlt_rtl_max_abs) {
                stats.ldlt_worst_op_id = stats.ldlt_probe_op_id[pe];
                stats.ldlt_worst_node = stats.ldlt_probe_node[pe];
                stats.ldlt_worst_direction = stats.ldlt_probe_direction[pe];
                stats.ldlt_worst_op = stats.ldlt_probe_op[pe];
                stats.ldlt_worst_dim = uint8_t(dim);
                stats.ldlt_worst_nrhs = uint8_t(nrhs);
                stats.ldlt_worst_row = uint8_t(row);
                stats.ldlt_worst_rhs = uint8_t(rhs);
                stats.ldlt_worst_rtl = rtl_value;
                stats.ldlt_worst_reference = x_reg[row][rhs];
                stats.ldlt_worst_a = stats.ldlt_probe_a[pe];
                stats.ldlt_worst_b = stats.ldlt_probe_b[pe];
              }
              stats.ldlt_rtl_max_abs = std::max(stats.ldlt_rtl_max_abs, rtl_abs);
              stats.ldlt_rtl_max_rel = std::max(stats.ldlt_rtl_max_rel, rtl_rel);
              stats.ldlt_loading_max_abs = std::max(stats.ldlt_loading_max_abs, loading_abs);
              stats.ldlt_loading_max_abs_by_class[solve_class] = std::max(
                  stats.ldlt_loading_max_abs_by_class[solve_class], loading_abs);
              stats.ldlt_loading_max_rel = std::max(stats.ldlt_loading_max_rel, loading_rel);
              stats.ldlt_rtl_over_1pct += rtl_rel > 0.01;
              stats.ldlt_rtl_over_10pct += rtl_rel > 0.10;
              stats.ldlt_loading_over_1pct += loading_rel > 0.01;
              stats.ldlt_loading_over_10pct += loading_rel > 0.10;
              stats.ldlt_rtl_over_1m += rtl_abs > 1e-3;
              stats.ldlt_rtl_over_10m += rtl_abs > 1e-2;
              stats.ldlt_rtl_over_100m += rtl_abs > 1e-1;
            }
          }
        }
        }
        stats.ldlt_probe_valid[pe] = false;
      }
      if (core_failed) {
        const auto& cmd = model->__PVT__u_compute_subsystem__DOT__ba_core_cmd_r;
        const auto& ldlt = *model;
        std::printf("ba_core_failure pe=%d op_id=%u op=%u dim_i=%u dim_o=%u direction=%u "
                    "regularize=%u diag_lambda=0x%08x pivot_eps=0x%08x "
                    "min_pivot=0x%08x nan_guard=%u\n",
                    pe, unsigned(cmd.__PVT__op_id), unsigned(cmd.__PVT__op), unsigned(cmd.__PVT__dim_i),
                    unsigned(cmd.__PVT__dim_o), unsigned(cmd.__PVT__direction), unsigned(cmd.__PVT__regularize_en),
                    unsigned(cmd.__PVT__diag_lambda), unsigned(cmd.__PVT__pivot_eps),
                    unsigned(model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_min_pivot_r),
                    unsigned(model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__rsp_nan_guard_r));
        for (int row = 0; row < 6; ++row) {
          std::printf("ba_core_failure_A row=%d", row);
          for (int col = 0; col < 6; ++col) {
            uint32_t bits = ldlt.__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__gen_internal_ldlt__DOT__u_ldlt__DOT__A[row][col];
            float value = 0.0f;
            std::memcpy(&value, &bits, sizeof(value));
            std::printf(" %.9g", double(value));
          }
          std::printf("\n");
        }
        std::printf("ba_core_failure_D");
        for (int pivot = 0; pivot < 6; ++pivot) {
          uint32_t bits = ldlt.__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__gen_internal_ldlt__DOT__u_ldlt__DOT__D[pivot];
          float value = 0.0f;
          std::memcpy(&value, &bits, sizeof(value));
          std::printf(" %.9g", double(value));
        }
        std::printf("\n");
        std::printf("ba_core_failure_state");
        for (int index = 0; index < 9; ++index) {
          uint32_t bits = index < 6
              ? model->__PVT__u_compute_subsystem__DOT__ba_other_state_r[27 + index]
              : model->__PVT__u_compute_subsystem__DOT__ba_target_state_r[9 + index - 6];
          float value = 0.0f;
          std::memcpy(&value, &bits, sizeof(value));
          std::printf(" %.9g", double(value));
        }
        std::printf("\nba_core_failure_linpoint");
        for (int index = 0; index < 9; ++index) {
          uint32_t bits = model->__PVT__u_compute_subsystem__DOT__ba_record_r[43 + index];
          float value = 0.0f;
          std::memcpy(&value, &bits, sizeof(value));
          std::printf(" %.9g", double(value));
        }
        std::printf("\n");
      }
    }

    if (ba_state == 1) {
      const bool read_issue = model->__PVT__comp_spm_rd0_valid;
      const bool read_response =
          model->__PVT__u_compute_subsystem__DOT__u_op_asm__DOT__u_rse__DOT__rsp_valid;
      const bool read_retry =
          model->__PVT__u_compute_subsystem__DOT__u_op_asm__DOT__u_rse__DOT__retry_request;
      const bool operand_emit = model->__PVT__u_compute_subsystem__DOT__u_op_asm__DOT__operand_valid_r;
      const bool read_active = model->__PVT__u_compute_subsystem__DOT__u_op_asm__DOT__u_rse__DOT__active_r;
      stats.ba_load_issue += read_issue;
      stats.ba_load_response += read_response;
      stats.ba_load_retry += read_retry;
      if (read_retry && !read_issue) ++stats.ba_load_reason[0];
      else if (read_issue) ++stats.ba_load_reason[1];
      else if (operand_emit) ++stats.ba_load_reason[2];
      else if (read_active) ++stats.ba_load_reason[3];
      else ++stats.ba_load_reason[4];
    }
    if (ba_state == 4 || ba_state == 5) {
      const unsigned linearization_state =
          model->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__state_r;
      if (linearization_state < stats.ba_linearization_state.size()) {
        ++stats.ba_linearization_state[linearization_state];
      }
      if (linearization_state == 7 || linearization_state == 8) {
        const unsigned huber_state = model->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__u_huber__DOT__state_r;
        if (huber_state < stats.ba_huber_state.size()) ++stats.ba_huber_state[huber_state];
        if (!core_active && huber_state < stats.ba_huber_exclusive_state.size())
          ++stats.ba_huber_exclusive_state[huber_state];
        const unsigned huber_req =
            model->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__hub_fma_req;
        const unsigned huber_ready =
            model->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__hub_fma_ready;
        const unsigned canonical_req =
            model->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__u_canonical__DOT__fma_req_valid;
        if ((huber_req & ~huber_ready) != 0) {
          ++stats.huber_lane_wait;
          if ((canonical_req & 0xfffu) != 0xfffu)
            ++stats.huber_repack_opportunity;
        }
      }
    }
    if (ba_state == 4 && stats.previous_ba_state[pe] != 4) {
      if (model->__PVT__u_compute_subsystem__DOT__ba_relinearize_r)
        ++stats.ba_fresh_linearizations;
      else
        ++stats.ba_cached_linearizations;
    }
    stats.previous_ba_state[pe] = uint8_t(ba_state);
    stats.previous_core_state[pe] = uint8_t(core_state);

    // These buckets are mutually exclusive.  Shared core execution has
    // priority, then BA preparation, then data movement/control occupancy.
    if (core_active) {
      ++stats.shared_core;
      ++stats.pe_shared_core[pe];
    }
    else if (ba_state != 0) {
      ++stats.ba_frontend;
      ++stats.pe_ba_frontend[pe];
    }
    else if (fetch_active) {
      ++stats.fetch;
      ++stats.pe_fetch[pe];
    }
    else if (scheduler_active) {
      ++stats.scheduler_wait;
      ++stats.pe_scheduler[pe];
      const auto& ctrl = *model;
      const uint8_t ctx_valid = ctrl.__PVT__u_control_subsystem__DOT__ctx_valid_r;
      const uint8_t ctx_meta_done = ctrl.__PVT__u_control_subsystem__DOT__ctx_meta_done_r;
      const uint8_t ctx_scan_done = ctrl.__PVT__u_control_subsystem__DOT__ctx_scan_done_r;
      const uint8_t ctx_in_compute = ctrl.__PVT__u_control_subsystem__DOT__ctx_in_compute_r;
      const uint8_t ctx_has_remote = ctrl.__PVT__u_control_subsystem__DOT__ctx_has_remote_r;
      const uint8_t ctx_stream = ctrl.__PVT__u_control_subsystem__DOT__ctx_stream_messages_r;
      const bool local_reader = ctrl.__PVT__u_control_subsystem__DOT__lr_state_r != 0;
      const bool metadata_scan = ctrl.__PVT__u_control_subsystem__DOT__scan_ctx_valid_r;
      const bool range_seed = ctrl.__PVT__u_control_subsystem__DOT__range_active_r;
      const bool cmd_backpressure = ctrl.__PVT__u_control_subsystem__DOT__cmd_valid_r;
      const bool node_queue = ctrl.__PVT__u_control_subsystem__DOT__scheduler_has_any_pending;
      bool remote_base_wait = false;
      bool remote_data_wait = false;
      bool local_base_wait = false;
      bool ready_queue = false;
      bool in_compute = false;
      bool metadata_queue = false;
      uint16_t remote_wait_sources = 0;

      for (int i = 0; i < kCtxDepth; ++i) {
        const uint8_t mask = uint8_t{1} << i;
        if ((ctx_valid & mask) == 0) continue;
        const bool meta_done = (ctx_meta_done & mask) != 0;
        const bool scan_done = (ctx_scan_done & mask) != 0;
        const bool computing = (ctx_in_compute & mask) != 0;
        const bool streaming = (ctx_stream & mask) != 0;
        const bool has_remote = (ctx_has_remote & mask) != 0;
        const uint32_t local_count = packed_field(
            ctrl.__PVT__u_control_subsystem__DOT__ctx_local_count_r, i, 11);
        const uint32_t local_base_count = packed_field(
            ctrl.__PVT__u_control_subsystem__DOT__ctx_local_base_count_r, i, 11);
        const uint32_t remote_count = packed_field(
            ctrl.__PVT__u_control_subsystem__DOT__ctx_remote_count_r, i, 11);
        const uint32_t remote_base_count = packed_field(
            ctrl.__PVT__u_control_subsystem__DOT__ctx_remote_base_count_r, i, 11);
        const uint32_t node = packed_field(
            ctrl.__PVT__u_control_subsystem__DOT__ctx_node_id_r, i, 11);
        const bool node_ready =
            (ctrl.__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__node_ready_r[node >> 5]
             >> (node & 31u)) & 1u;
        const bool local_done = local_base_count == local_count;
        const bool remote_bases_done = remote_base_count == remote_count;

        in_compute |= computing;
        metadata_queue |= !meta_done;
        local_base_wait |= meta_done && scan_done && !streaming && !local_done;
        remote_base_wait |= meta_done && scan_done && !streaming && local_done
                         && has_remote && !remote_bases_done;
        const bool context_remote_data_wait =
            meta_done && scan_done && !streaming && local_done
            && has_remote && remote_bases_done && !node_ready;
        remote_data_wait |= context_remote_data_wait;
        if (context_remote_data_wait) {
          const uint64_t inflight_valid =
              ctrl.__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__inflight_valid_r;
          const unsigned fifo_rd =
              ctrl.__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__fifo_rd_ptr_r;
          const unsigned fifo_count =
              ctrl.__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__fifo_count_r;
          bool source_credit_blocked = false;
          for (unsigned q = 0; q < fifo_count; ++q) {
            const uint64_t queued_desc =
                ctrl.__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__fetch_fifo[(fifo_rd + q) & 63u];
            const unsigned consumer = unsigned((queued_desc >> 19) & 0x7ffu);
            if (consumer != node) continue;
            const unsigned queued_txn = unsigned((queued_desc >> 1) & 0x3fu);
            const unsigned queued_source = unsigned((queued_desc >> 7) & 0x7ffu);
            bool staging_slot_busy = false;
            unsigned same_source_inflight = 0;
            for (unsigned txn = 0; txn < 64; ++txn) {
              if (((inflight_valid >> txn) & 1u) == 0) continue;
              const uint64_t inflight_desc =
                  ctrl.__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__inflight_desc_r[txn];
              staging_slot_busy |= unsigned((inflight_desc >> 1) & 0x3fu) == queued_txn;
              same_source_inflight += unsigned((inflight_desc >> 7) & 0x7ffu) == queued_source;
            }
            source_credit_blocked |= !staging_slot_busy && same_source_inflight >= 2;
          }
          const bool notification_fifo_blocked =
              ctrl.__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__complete_buf_valid_r
              && ctrl.__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__remote_message_count_r
                     >= kRemoteMessageFifoDepth
              && !ctrl.__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__remote_message_accept_w;
          stats.remote_wait_source_credit_cycles += source_credit_blocked;
          stats.remote_wait_notification_fifo_cycles += notification_fifo_blocked;
          stats.remote_wait_inflight_response_cycles +=
              !source_credit_blocked && !notification_fifo_blocked;
        }
        if (pe == 8 && context_remote_data_wait) {
          const auto mark_source = [&](uint64_t desc) {
            const unsigned consumer = unsigned((desc >> 19) & 0x7ffu);
            if (consumer != node) return;
            const unsigned source = unsigned((desc >> 7) & 0x7ffu);
            const unsigned source_x = (source >> 5) & 0x3fu;
            const unsigned source_y = source & 0x1fu;
            if (source_x < kMeshX && source_y < kMeshY)
              remote_wait_sources |= uint16_t{1} << (source_y * kMeshX + source_x);
          };
          const uint64_t inflight_valid =
              ctrl.__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__inflight_valid_r;
          for (int txn = 0; txn < 64; ++txn) {
            if ((inflight_valid >> txn) & 1u)
              mark_source(ctrl.__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__inflight_desc_r[txn]);
          }
          const unsigned fifo_rd =
              ctrl.__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__fifo_rd_ptr_r;
          const unsigned fifo_count =
              ctrl.__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__fifo_count_r;
          for (unsigned q = 0; q < fifo_count; ++q)
            mark_source(ctrl.__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__fetch_fifo[(fifo_rd + q) & 63u]);
        }
        ready_queue |= meta_done && !computing
                    && (streaming || (scan_done && local_done
                        && (!has_remote || (remote_bases_done && node_ready))));
      }

      const std::array<bool, kSchedulerReasonCount> reason{{
          local_reader, metadata_scan, range_seed, cmd_backpressure,
          remote_base_wait, remote_data_wait, local_base_wait, ready_queue,
          in_compute, metadata_queue, node_queue, true,
      }};
      for (size_t i = 0; i + 1 < reason.size(); ++i) {
        stats.scheduler_raw[i] += reason[i];
      }
      size_t selected_reason = kSchedUnclassified;
      for (size_t i = 0; i < reason.size(); ++i) {
        if (reason[i]) {
          ++stats.scheduler_reason[i];
          selected_reason = i;
          break;
        }
      }
      ++stats.pe_scheduler_reason[pe][selected_reason];
      if (pe == 8 && remote_data_wait) {
        if (remote_wait_sources == 0) ++stats.pe8_remote_wait_unattributed;
        for (int source = 0; source < kNumPe; ++source)
          stats.pe8_remote_wait_source[source] += (remote_wait_sources >> source) & 1u;
      }
      if (ctrl.__PVT__u_control_subsystem__DOT__u_phase_controller__DOT__phase_factor_r) {
        ++stats.scheduler_factor_phase;
        ++stats.scheduler_factor_reason[selected_reason];
      } else {
        ++stats.scheduler_variable_phase;
        ++stats.scheduler_variable_reason[selected_reason];
      }
    }
    else if (done) {
      ++stats.done_wait;
      ++stats.pe_done_wait[pe];
    }
    else {
      ++stats.other;
      ++stats.pe_other[pe];
    }
  }
  ++stats.chip_cycles;
  stats.chip_active_fma_lanes += chip_active_fma_lanes;
  stats.chip_busy_dividers += chip_busy_dividers;
  stats.chip_any_compute_cycles += (chip_active_fma_lanes != 0) || (chip_busy_dividers != 0);
  stats.chip_peak_active_fma_lanes = std::max(
      stats.chip_peak_active_fma_lanes, uint16_t(chip_active_fma_lanes));
  stats.chip_peak_busy_dividers = std::max(
      stats.chip_peak_busy_dividers, uint8_t(chip_busy_dividers));
}

void print_perf(const PerfStats& stats) {
  const double denom = stats.pe_slots == 0 ? 1.0 : double(stats.pe_slots);
  const auto pct = [denom](uint64_t count) { return 100.0 * double(count) / denom; };
  const uint64_t reuse_hits = stats.ba_state[12];
  const double reuse_hit_rate = stats.ba_dispatches == 0
                              ? 0.0 : 100.0 * double(reuse_hits) / double(stats.ba_dispatches);
  std::printf("perf pe_cycles=%llu shared_core=%.2f%% ba_frontend=%.2f%% "
              "fetch_only=%.2f%% scheduler_or_context=%.2f%% done_wait=%.2f%% other=%.2f%% "
              "fetch_req_occupancy=%.2f%% fetch_resp_occupancy=%.2f%%\n",
              static_cast<unsigned long long>(stats.pe_slots), pct(stats.shared_core),
              pct(stats.ba_frontend), pct(stats.fetch), pct(stats.scheduler_wait),
              pct(stats.done_wait), pct(stats.other), pct(stats.fetch_req), pct(stats.fetch_resp));
  const double active_pe_slots = stats.pe_slots == stats.done_wait
                               ? 1.0 : double(stats.pe_slots - stats.done_wait);
  const auto ratio = [](uint64_t value, double capacity) {
    return capacity == 0.0 ? 0.0 : 100.0 * double(value) / capacity;
  };
  std::printf("perf compute_resources fma_issue_slot_util=%.2f%% active_window=%.2f%% "
              "fma_lane_occupied=%.2f%% fma_stage_occupied=%.2f%% any_fma_active=%.2f%% "
              "divider_busy=%.2f%% active_window=%.2f%% fma_div_simultaneous=%.2f%% "
              "fma_issues=%llu div_accepts=%llu\n",
              ratio(stats.fma_lane_issues, denom * kPhysicalFmaLanes),
              ratio(stats.fma_lane_issues, active_pe_slots * kPhysicalFmaLanes),
              ratio(stats.fma_active_lane_cycles, denom * kPhysicalFmaLanes),
              ratio(stats.fma_active_stage_cycles,
                    denom * kPhysicalFmaLanes * kFmaPipelineStages),
              pct(stats.fma_any_active_cycles), pct(stats.div_busy_cycles),
              ratio(stats.div_busy_cycles, active_pe_slots),
              pct(stats.fma_div_simultaneous_cycles),
              static_cast<unsigned long long>(stats.fma_lane_issues),
              static_cast<unsigned long long>(stats.div_accepts));
  std::printf("perf fma_owners core=%llu(%.2f%%) ba=%llu(%.2f%%) "
              "ba_clients={jac=%llu huber=%llu residual=%llu canonical=%llu policy=%llu}\n",
              static_cast<unsigned long long>(stats.fma_core_lane_issues),
              ratio(stats.fma_core_lane_issues, double(stats.fma_lane_issues)),
              static_cast<unsigned long long>(stats.fma_ba_lane_issues),
              ratio(stats.fma_ba_lane_issues, double(stats.fma_lane_issues)),
              static_cast<unsigned long long>(stats.fma_ba_client_issues[1]),
              static_cast<unsigned long long>(stats.fma_ba_client_issues[2]),
              static_cast<unsigned long long>(stats.fma_ba_client_issues[3]),
              static_cast<unsigned long long>(stats.fma_ba_client_issues[4]),
              static_cast<unsigned long long>(stats.fma_ba_client_issues[5]));
  std::printf("perf shared_9_lane_fabric physical_fma=%llu converted_add_mul_requests=%llu "
              "converted_blocked_lanes=%llu converted_blocked_pe_cycles=%llu "
              "peak_physical_issues_per_pe=%u issue_util=%.2f%%\n",
              static_cast<unsigned long long>(stats.fma_lane_issues),
              static_cast<unsigned long long>(stats.converted_add_mul_requests),
              static_cast<unsigned long long>(stats.converted_add_mul_blocked_lane_cycles),
              static_cast<unsigned long long>(stats.converted_add_mul_blocked_pe_cycles),
              unsigned(stats.physical_fma_peak_issues),
              ratio(stats.fma_lane_issues, denom * kPhysicalFmaLanes));
  std::printf("perf divider_owners core_busy=%llu(%.2f%%) ba_busy=%llu(%.2f%%)\n",
              static_cast<unsigned long long>(stats.div_core_busy_cycles),
              ratio(stats.div_core_busy_cycles, double(stats.div_busy_cycles)),
              static_cast<unsigned long long>(stats.div_ba_busy_cycles),
              ratio(stats.div_ba_busy_cycles, double(stats.div_busy_cycles)));
  uint64_t issue_width_1_4 = 0, issue_width_5_8 = 0, issue_width_9 = 0;
  for (int width = 1; width <= 4; ++width) issue_width_1_4 += stats.fma_issue_width[width];
  for (int width = 5; width <= 8; ++width) issue_width_5_8 += stats.fma_issue_width[width];
  for (int width = 9; width <= kPhysicalFmaLanes; ++width) issue_width_9 += stats.fma_issue_width[width];
  std::printf("perf fma_issue_width zero=%.2f%% lanes1_4=%.2f%% lanes5_8=%.2f%% "
              "lanes9=%.2f%%\n", pct(stats.fma_issue_width[0]), pct(issue_width_1_4),
              pct(issue_width_5_8), pct(issue_width_9));
  const double chip_cycles = stats.chip_cycles == 0 ? 1.0 : double(stats.chip_cycles);
  std::printf("perf chip_compute avg_active_fma_lanes=%.2f/%d peak_active_fma_lanes=%u "
              "avg_busy_dividers=%.2f/16 peak_busy_dividers=%u any_compute=%.2f%%\n",
              double(stats.chip_active_fma_lanes) / chip_cycles, kNumPe * kPhysicalFmaLanes,
              unsigned(stats.chip_peak_active_fma_lanes),
              double(stats.chip_busy_dividers) / chip_cycles,
              unsigned(stats.chip_peak_busy_dividers),
              ratio(stats.chip_any_compute_cycles, chip_cycles));
  std::printf("perf ba_states load=%.2f%% policy=%.2f%% relinearize=%.2f%% cache_emit=%.2f%% "
              "neutral_drop=%.2f%% reuse_prep=%.2f%% dispatches=%llu reuse_hits=%llu "
              "reuse_hit_rate=%.2f%% core_phase=%.2f%%\n",
              pct(stats.ba_state[1]), pct(stats.ba_state[2] + stats.ba_state[3]),
              pct(stats.ba_state[4] + stats.ba_state[5]),
              pct(stats.ba_state[6] + stats.ba_state[7] + stats.ba_state[8]),
              pct(stats.ba_state[9] + stats.ba_state[10] + stats.ba_state[11]),
              pct(stats.ba_state[12]),
              static_cast<unsigned long long>(stats.ba_dispatches),
              static_cast<unsigned long long>(reuse_hits), reuse_hit_rate,
              pct(stats.ba_state[13] + stats.ba_state[14]));
  std::printf("perf ba_load retry_blocked=%.2f%% issue_exclusive=%.2f%% operand_emit=%.2f%% "
              "read_active_other=%.2f%% descriptor_control=%.2f%% "
              "issue_occupancy=%.2f%% response_occupancy=%.2f%% retry_occupancy=%.2f%%\n",
              pct(stats.ba_load_reason[0]), pct(stats.ba_load_reason[1]),
              pct(stats.ba_load_reason[2]), pct(stats.ba_load_reason[3]),
              pct(stats.ba_load_reason[4]), pct(stats.ba_load_issue),
              pct(stats.ba_load_response), pct(stats.ba_load_retry));
  std::printf("perf ba_linearization geometry=%.2f%% residual=%.2f%% huber=%.2f%% "
              "canonical=%.2f%% handshake=%.2f%% fresh=%llu cached=%llu\n",
              pct(stats.ba_linearization_state[1] + stats.ba_linearization_state[2]),
              pct(stats.ba_linearization_state[3] + stats.ba_linearization_state[4]
                  + stats.ba_linearization_state[5] + stats.ba_linearization_state[6]),
              pct(stats.ba_linearization_state[7] + stats.ba_linearization_state[8]),
              pct(stats.ba_linearization_state[9] + stats.ba_linearization_state[10]),
              pct(stats.ba_linearization_state[0] + stats.ba_linearization_state[11]),
              static_cast<unsigned long long>(stats.ba_fresh_linearizations),
              static_cast<unsigned long long>(stats.ba_cached_linearizations));
  uint64_t huber_initial_bound = 0;
  uint64_t huber_ratio_sqrt = 0;
  uint64_t huber_outlier_math = 0;
  uint64_t huber_exclusive = 0;
  for (int i = 1; i <= 3; ++i) huber_initial_bound += stats.ba_huber_state[i];
  for (int i = 4; i <= 7; ++i) huber_ratio_sqrt += stats.ba_huber_state[i];
  for (int i = 8; i <= 11; ++i) huber_outlier_math += stats.ba_huber_state[i];
  for (uint64_t cycles : stats.ba_huber_exclusive_state) huber_exclusive += cycles;
  std::printf("perf ba_huber idle_done=%.2f%% initial_bound=%.2f%% ratio_sqrt=%.2f%% "
              "outlier_math=%.2f%% exclusive=%.2f%% lane_wait=%.2f%% repack_opportunity=%.2f%%\n",
              pct(stats.ba_huber_state[0] + stats.ba_huber_state[12]),
              pct(huber_initial_bound), pct(huber_ratio_sqrt), pct(huber_outlier_math),
              pct(huber_exclusive),
              pct(stats.huber_lane_wait), pct(stats.huber_repack_opportunity));
  uint64_t scoreboard_occupancy_sum = 0;
  uint64_t scoreboard_parallel_cycles = 0;
  for (size_t occupancy = 0; occupancy < stats.scoreboard_occupancy.size(); ++occupancy) {
    scoreboard_occupancy_sum += occupancy * stats.scoreboard_occupancy[occupancy];
    if (occupancy >= 2) scoreboard_parallel_cycles += stats.scoreboard_occupancy[occupancy];
  }
  std::printf("perf scoreboard avg_occupancy=%.2f parallel_occupancy=%.2f%% "
              "same_source_parallel=%.2f%% peak_occupancy=%u peak_same_source=%u\n",
              double(scoreboard_occupancy_sum) / denom, pct(scoreboard_parallel_cycles),
              pct(stats.same_source_parallel), unsigned(stats.max_scoreboard_occupancy),
              unsigned(stats.max_same_source_requests));
  std::printf("perf remote_wait_causes source_credit=%.2f%% notification_fifo=%.2f%% "
              "inflight_response=%.2f%%\n",
              pct(stats.remote_wait_source_credit_cycles),
              pct(stats.remote_wait_notification_fifo_cycles),
              pct(stats.remote_wait_inflight_response_cycles));
  const auto& s = stats.scheduler_reason;
  std::printf("perf scheduler_exclusive local_reader=%.2f%% metadata_scan=%.2f%% range_seed=%.2f%% "
              "cmd_backpressure=%.2f%% remote_base_wait=%.2f%% remote_data_wait=%.2f%% "
              "local_base_wait=%.2f%% ready_queue=%.2f%% in_compute=%.2f%% "
              "metadata_queue=%.2f%% node_queue=%.2f%% unclassified=%.2f%%\n",
              pct(s[kSchedLocalReader]), pct(s[kSchedMetadataScan]), pct(s[kSchedRangeSeed]),
              pct(s[kSchedCmdBackpressure]), pct(s[kSchedRemoteBaseWait]),
              pct(s[kSchedRemoteDataWait]), pct(s[kSchedLocalBaseWait]),
              pct(s[kSchedReadyQueue]), pct(s[kSchedInCompute]),
              pct(s[kSchedMetadataQueue]), pct(s[kSchedNodeQueue]),
              pct(s[kSchedUnclassified]));
  const auto& r = stats.scheduler_raw;
  std::printf("perf scheduler_raw local_reader=%.2f%% metadata_scan=%.2f%% range_seed=%.2f%% "
              "cmd_backpressure=%.2f%% remote_base_wait=%.2f%% remote_data_wait=%.2f%% "
              "local_base_wait=%.2f%% ready_queue=%.2f%% in_compute=%.2f%% "
              "metadata_queue=%.2f%% node_queue=%.2f%% factor_phase=%.2f%% variable_phase=%.2f%%\n",
              pct(r[kSchedLocalReader]), pct(r[kSchedMetadataScan]), pct(r[kSchedRangeSeed]),
              pct(r[kSchedCmdBackpressure]), pct(r[kSchedRemoteBaseWait]),
              pct(r[kSchedRemoteDataWait]), pct(r[kSchedLocalBaseWait]),
              pct(r[kSchedReadyQueue]), pct(r[kSchedInCompute]),
              pct(r[kSchedMetadataQueue]), pct(r[kSchedNodeQueue]),
              pct(stats.scheduler_factor_phase), pct(stats.scheduler_variable_phase));
  const auto print_phase_scheduler = [&pct](const char* phase,
      const std::array<uint64_t, kSchedulerReasonCount>& phase_reason) {
    const uint64_t other_reason = phase_reason[kSchedLocalReader]
                                + phase_reason[kSchedRangeSeed]
                                + phase_reason[kSchedCmdBackpressure]
                                + phase_reason[kSchedLocalBaseWait]
                                + phase_reason[kSchedReadyQueue]
                                + phase_reason[kSchedInCompute]
                                + phase_reason[kSchedMetadataQueue]
                                + phase_reason[kSchedNodeQueue]
                                + phase_reason[kSchedUnclassified];
    std::printf("perf scheduler_%s metadata_scan=%.2f%% remote_base_wait=%.2f%% "
                "remote_data_wait=%.2f%% other=%.2f%%\n", phase,
                pct(phase_reason[kSchedMetadataScan]),
                pct(phase_reason[kSchedRemoteBaseWait]),
                pct(phase_reason[kSchedRemoteDataWait]), pct(other_reason));
  };
  print_phase_scheduler("factor", stats.scheduler_factor_reason);
  print_phase_scheduler("variable", stats.scheduler_variable_reason);
  const double responses = stats.ba_core_responses == 0
                         ? 1.0 : double(stats.ba_core_responses);
  std::printf("perf ba_core states static=%.2f%% cavity=%.2f%% rhs=%.2f%% solve=%.2f%% "
              "schur=%.2f%% damp=%.2f%% rsp=%.2f%% responses=%llu failures=%llu "
              "stream_errors=%llu avg_core_cycles_per_response=%.2f\n",
              pct(stats.ba_core_state[2]), pct(stats.ba_core_state[3]),
              pct(stats.ba_core_state[4]), pct(stats.ba_core_state[5]),
              pct(stats.ba_core_state[6]), pct(stats.ba_core_state[7]),
              pct(stats.ba_core_state[1]),
              static_cast<unsigned long long>(stats.ba_core_responses),
              static_cast<unsigned long long>(stats.ba_core_failures),
              static_cast<unsigned long long>(stats.ba_core_stream_errors),
              double(stats.ba_core_state[2] + stats.ba_core_state[3]
                   + stats.ba_core_state[4] + stats.ba_core_state[5]
                   + stats.ba_core_state[6] + stats.ba_core_state[7]
                   + stats.ba_core_state[1]) / responses);
  std::printf("perf variable_core responses=%llu failures=%llu stream_errors=%llu "
              "degree_mismatches=%llu\n",
              static_cast<unsigned long long>(stats.variable_responses),
              static_cast<unsigned long long>(stats.variable_failures),
              static_cast<unsigned long long>(stats.variable_stream_errors),
              static_cast<unsigned long long>(stats.variable_degree_mismatches));
  std::printf("perf schur_numeric negative_messages=%llu most_negative_diag=%.9g\n",
              static_cast<unsigned long long>(stats.negative_schur_messages),
              stats.most_negative_schur_diag);
  const double ldlt_elements = stats.ldlt_probe_elements == 0
                             ? 1.0 : double(stats.ldlt_probe_elements);
  std::printf("perf ldlt_numeric solves=%llu singular=%llu command_mismatches=%llu elements=%llu "
              "rtl_vs_pivoted_loaded={max_abs=%.9g max_rel=%.9g over_1pct=%.2f%% "
              "over_10pct=%.2f%% abs_over_1m=%llu abs_over_10m=%llu abs_over_100m=%llu} "
              "loading_vs_unloaded={max_abs=%.9g max_rel=%.9g "
              "over_1pct=%.2f%% over_10pct=%.2f%%}\n",
              static_cast<unsigned long long>(stats.ldlt_probe_count),
              static_cast<unsigned long long>(stats.ldlt_probe_singular),
              static_cast<unsigned long long>(stats.ldlt_probe_command_mismatches),
              static_cast<unsigned long long>(stats.ldlt_probe_elements),
              stats.ldlt_rtl_max_abs, stats.ldlt_rtl_max_rel,
              ratio(stats.ldlt_rtl_over_1pct, ldlt_elements),
              ratio(stats.ldlt_rtl_over_10pct, ldlt_elements),
              static_cast<unsigned long long>(stats.ldlt_rtl_over_1m),
              static_cast<unsigned long long>(stats.ldlt_rtl_over_10m),
              static_cast<unsigned long long>(stats.ldlt_rtl_over_100m),
              stats.ldlt_loading_max_abs, stats.ldlt_loading_max_rel,
              ratio(stats.ldlt_loading_over_1pct, ldlt_elements),
              ratio(stats.ldlt_loading_over_10pct, ldlt_elements));
  std::printf("perf ldlt_worst op_id=%u node=%u direction=%u dim=%u nrhs=%u row=%u rhs=%u "
              "op=%u rtl=%.9g reference=%.9g\n",
              stats.ldlt_worst_op_id, unsigned(stats.ldlt_worst_node),
              unsigned(stats.ldlt_worst_direction), unsigned(stats.ldlt_worst_dim),
              unsigned(stats.ldlt_worst_nrhs), unsigned(stats.ldlt_worst_row),
              unsigned(stats.ldlt_worst_rhs), unsigned(stats.ldlt_worst_op),
              stats.ldlt_worst_rtl,
              stats.ldlt_worst_reference);
  std::printf("perf ldlt_classes factor={solves=%llu elements=%llu loading_max_abs=%.9g} "
              "belief={solves=%llu elements=%llu loading_max_abs=%.9g}\n",
              static_cast<unsigned long long>(stats.ldlt_probe_solves_by_class[0]),
              static_cast<unsigned long long>(stats.ldlt_probe_elements_by_class[0]),
              stats.ldlt_loading_max_abs_by_class[0],
              static_cast<unsigned long long>(stats.ldlt_probe_solves_by_class[1]),
              static_cast<unsigned long long>(stats.ldlt_probe_elements_by_class[1]),
              stats.ldlt_loading_max_abs_by_class[1]);
  std::printf("perf belief_loading solves=%llu singular=%llu max_abs_mu_delta=%.9g\n",
              static_cast<unsigned long long>(stats.belief_loading_probe_count),
              static_cast<unsigned long long>(stats.belief_loading_probe_singular),
              stats.belief_loading_max_abs);
  for (int row = 0; row < stats.ldlt_worst_dim; ++row) {
    std::printf("perf ldlt_worst_A row=%d", row);
    for (int col = 0; col < stats.ldlt_worst_dim; ++col)
      std::printf(" %.9g", stats.ldlt_worst_a[row][col]);
    std::printf("\nperf ldlt_worst_B row=%d", row);
    for (int rhs = 0; rhs < stats.ldlt_worst_nrhs; ++rhs)
      std::printf(" %.9g", stats.ldlt_worst_b[row][rhs]);
    std::printf("\n");
  }
  for (int pe = 0; pe < kNumPe; ++pe) {
    const uint64_t total = stats.pe_shared_core[pe] + stats.pe_ba_frontend[pe]
                         + stats.pe_fetch[pe] + stats.pe_scheduler[pe]
                         + stats.pe_done_wait[pe] + stats.pe_other[pe];
    const uint64_t finish = total - stats.pe_done_wait[pe];
    std::printf("perf pe=%d finish_cycle=%llu core=%llu frontend=%llu fetch=%llu "
                "scheduler=%llu done_wait=%llu other=%llu\n",
                pe, static_cast<unsigned long long>(finish),
                static_cast<unsigned long long>(stats.pe_shared_core[pe]),
                static_cast<unsigned long long>(stats.pe_ba_frontend[pe]),
                static_cast<unsigned long long>(stats.pe_fetch[pe]),
                static_cast<unsigned long long>(stats.pe_scheduler[pe]),
                static_cast<unsigned long long>(stats.pe_done_wait[pe]),
                static_cast<unsigned long long>(stats.pe_other[pe]));
    const double pe_cycles = stats.chip_cycles == 0 ? 1.0 : double(stats.chip_cycles);
    std::printf("perf resource_pe=%d fma_issue_slot_util=%.2f%% fma_lane_occupied=%.2f%% "
                "any_fma_active=%.2f%% divider_busy=%.2f%% simultaneous=%.2f%%\n", pe,
                ratio(stats.pe_fma_lane_issues[pe], pe_cycles * kPhysicalFmaLanes),
                ratio(stats.pe_fma_active_lane_cycles[pe], pe_cycles * kPhysicalFmaLanes),
                ratio(stats.pe_fma_any_active_cycles[pe], pe_cycles),
                ratio(stats.pe_div_busy_cycles[pe], pe_cycles),
                ratio(stats.pe_simultaneous_cycles[pe], pe_cycles));
    const auto& ps = stats.pe_scheduler_reason[pe];
    std::printf("perf scheduler_pe=%d metadata=%.2f%% remote_base=%.2f%% "
                "remote_data=%.2f%% other=%.2f%%\n", pe,
                ratio(ps[kSchedMetadataScan], pe_cycles),
                ratio(ps[kSchedRemoteBaseWait], pe_cycles),
                ratio(ps[kSchedRemoteDataWait], pe_cycles),
                ratio(stats.pe_scheduler[pe] - ps[kSchedMetadataScan]
                    - ps[kSchedRemoteBaseWait] - ps[kSchedRemoteDataWait], pe_cycles));
    const auto& pull = stats.pull_server_state[pe];
    std::printf("perf pull_server_pe=%d idle=%.2f%% lookup=%.2f%% lookup_wait=%.2f%% "
                "req_data=%.2f%% wait_data=%.2f%% send_data=%.2f%% send_done=%.2f%% "
                "req_fifo_avg=%.2f peak=%u full=%.2f%%\n", pe,
                ratio(pull[0], pe_cycles), ratio(pull[1], pe_cycles),
                ratio(pull[2], pe_cycles), ratio(pull[3], pe_cycles),
                ratio(pull[4], pe_cycles), ratio(pull[5], pe_cycles),
                ratio(pull[6], pe_cycles),
                double(stats.pull_req_fifo_occupancy_sum[pe]) / pe_cycles,
                unsigned(stats.pull_req_fifo_peak[pe]),
                ratio(stats.pull_req_fifo_full_cycles[pe], pe_cycles));
  }
  std::printf("perf pe8_remote_wait_sources");
  for (int source = 0; source < kNumPe; ++source)
    std::printf(" pe%d=%llu", source,
                static_cast<unsigned long long>(stats.pe8_remote_wait_source[source]));
  std::printf(" unattributed=%llu\n",
              static_cast<unsigned long long>(stats.pe8_remote_wait_unattributed));
}

void print_pe_control_debug(Vba_mesh_4x4_region_top* dut, int pe_id) {
  const auto* pe = pe_models(dut)[pe_id];
  const uint32_t ctx0_node = pe->__PVT__u_control_subsystem__DOT__ctx_node_id_r[0] & 0x7ffu;
  const uint32_t ctx0_remote_count = pe->__PVT__u_control_subsystem__DOT__ctx_remote_count_r[0] & 0x7ffu;
  const uint32_t ctx0_remote_base_count = pe->__PVT__u_control_subsystem__DOT__ctx_remote_base_count_r[0] & 0x7ffu;
  const uint32_t ctx0_local_count = pe->__PVT__u_control_subsystem__DOT__ctx_local_count_r[0] & 0x7ffu;
  const uint32_t ctx0_local_base_count = pe->__PVT__u_control_subsystem__DOT__ctx_local_base_count_r[0] & 0x7ffu;
  const bool ctx0_node_ready = (pe->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__node_ready_r[ctx0_node >> 5]
                                >> (ctx0_node & 31u)) & 1u;
  std::printf("pe%d_control phase_factor=%u phase_no_schedulable=%u pending=%u context=%u "
              "var_wb_seen=%u var_valid=%u var_scan_idx=%u var_scan_count=%u "
              "ba_state=%u core_active=%u ctx_valid=0x%02x ctx_factor=0x%02x "
              "ctx_meta=0x%02x ctx_scanned=0x%02x ctx_in_compute=0x%02x "
              "ctx_remote=0x%02x ctx_stream=0x%02x\n",
              pe_id,
              unsigned(pe->__PVT__u_control_subsystem__DOT__u_phase_controller__DOT__phase_factor_r),
              unsigned(pe->__PVT__u_control_subsystem__DOT__phase_no_schedulable),
              unsigned(pe->__PVT__u_control_subsystem__DOT__scheduler_has_any_pending),
              unsigned(pe->__PVT__u_control_subsystem__DOT__context_any_valid),
              unsigned(pe->__PVT__u_control_subsystem__DOT__region_var_wb_seen_r),
              unsigned(pe->__PVT__u_control_subsystem__DOT__u_node_scheduler__DOT__var_valid_count_r),
              unsigned(pe->__PVT__u_control_subsystem__DOT__u_node_scheduler__DOT__var_scan_idx_r),
              unsigned(pe->__PVT__u_control_subsystem__DOT__u_node_scheduler__DOT__var_scan_count_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__ba_state_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__active_r),
              unsigned(pe->__PVT__u_control_subsystem__DOT__ctx_valid_r),
              unsigned(pe->__PVT__u_control_subsystem__DOT__ctx_is_factor_r),
              unsigned(pe->__PVT__u_control_subsystem__DOT__ctx_meta_done_r),
              unsigned(pe->__PVT__u_control_subsystem__DOT__ctx_scan_done_r),
              unsigned(pe->__PVT__u_control_subsystem__DOT__ctx_in_compute_r),
              unsigned(pe->__PVT__u_control_subsystem__DOT__ctx_has_remote_r),
              unsigned(pe->__PVT__u_control_subsystem__DOT__ctx_stream_messages_r));
  std::printf("pe%d_ctx0 node=%u remote_count=%u remote_base_count=%u local_count=%u local_base_count=%u "
              "node_ready=%u cmd_pick=%u cmd_valid=%u lr_state=%u scoreboard_ctx_valid=0x%02x "
              "adj_done=0x%02x pending=0x%014llx fifo=%u inflight=%u\n",
              pe_id, ctx0_node, ctx0_remote_count, ctx0_remote_base_count, ctx0_local_count, ctx0_local_base_count,
              unsigned(ctx0_node_ready), unsigned(pe->__PVT__u_control_subsystem__DOT__cmd_pick_found),
              unsigned(pe->__PVT__u_control_subsystem__DOT__cmd_valid_r),
              unsigned(pe->__PVT__u_control_subsystem__DOT__lr_state_r),
              unsigned(pe->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__ctx_valid_r),
              unsigned(pe->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__ctx_adj_done_r),
              static_cast<unsigned long long>(pe->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__ctx_pending_r),
              unsigned(pe->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__fifo_count_r),
              unsigned(pe->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__in_flight_count_r));
  std::printf("pe%d_write done_q={count=%u committed=%u head=%u tail=%u} "
              "wse={active=%u words_done=%u beats_done=%u pending=%u base=0x%04x words=%u/%u "
              "agu_active=%u agu_count=%u} wb_adapter={state=%u words=%u}\n",
              pe_id,
              unsigned(pe->__PVT__u_compute_subsystem__DOT__done_q_count_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__done_q_committed_count_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__done_q_head_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__done_q_tail_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_wse__DOT__active_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_wse__DOT__all_words_received_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_wse__DOT__all_beats_written_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_wse__DOT__write_pending_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_wse__DOT__desc_base_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_wse__DOT__word_cnt_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_wse__DOT__desc_count_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_wse__DOT__u_agu__DOT__active_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_wse__DOT__u_agu__DOT__cnt_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_wb_adapter__DOT__state_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_wb_adapter__DOT__word_cnt_r));
  std::printf("pe%d_ba_linearize front=%u jac=%u jac_pending=0x%03x jac_rsp_count=%u "
              "huber=%u hub_pending=0x%x hub_rsp_count=%u canonical=%u can_g_pending=0x%03x "
              "can_g_rsp_count=%u shared_fma_owner={s0=0x%03x s1=0x%03x} "
              "shared_div={valid=%u owner_ba=%u cycle=%u}\n",
              pe_id,
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__state_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__u_jacobian__DOT__state_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__u_jacobian__DOT__issue_pending_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__u_jacobian__DOT__response_count_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__u_huber__DOT__state_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__u_huber__DOT__issue_pending_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__u_huber__DOT__response_count_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__u_canonical__DOT__state_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__u_canonical__DOT__g_issue_pending_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__u_canonical__DOT__g_response_count_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_shared_fp_fabric__DOT__owner_ba_0_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_shared_fp_fabric__DOT__owner_ba_1_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_shared_fp_fabric__DOT__div_in_valid),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_shared_fp_fabric__DOT__div_owner_ba_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_shared_fp_fabric__DOT__u_div__DOT__divSqrtRecFN__DOT__divSqrtTwoBitPerIter__DOT__divSqrtRecFN_2bit__DOT__divSqrtRecFNToRaw__DOT__cycleNum));
  std::printf("pe%d_ba_derivative state=%u pending=0x%03x rsp_count=%u matrix=%u point=%u "
              "early_invz={issued=%u done=%u} lin_div_req=%u\n",
              pe_id,
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__u_jacobian__DOT__u_rotation_derivative__DOT__state_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__u_jacobian__DOT__u_rotation_derivative__DOT__issue_pending_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__u_jacobian__DOT__u_rotation_derivative__DOT__response_count_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__u_jacobian__DOT__u_rotation_derivative__DOT__matrix_available_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__u_jacobian__DOT__u_rotation_derivative__DOT__point_computed_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__u_jacobian__DOT__early_invz_issued_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__u_ba_linearization__DOT__u_jacobian__DOT__early_invz_done_r),
              unsigned(pe->__PVT__u_compute_subsystem__DOT__ba_lin_div_req));
  std::printf("pe%d_context_nodes=", pe_id);
  for (int ctx = 0; ctx < 8; ++ctx) {
    std::printf("%s%u", ctx == 0 ? "" : ",",
                unsigned(pe->__PVT__u_control_subsystem__DOT__ctx_node_id_r[ctx] & 0x7ffu));
  }
  std::printf("\n");
}

int extract_scope_index(const std::string& scope, const char* label) {
  const size_t label_pos = scope.find(label);
  if (label_pos == std::string::npos) return 0;
  size_t open = scope.find('[', label_pos);
  if (open != std::string::npos) {
    const size_t close = scope.find(']', open);
    if (close != std::string::npos) return std::stoi(scope.substr(open + 1, close - open - 1));
  }
  open = scope.find("__BRA__", label_pos);
  if (open != std::string::npos) {
    const size_t close = scope.find("__KET__", open);
    if (close != std::string::npos) return std::stoi(scope.substr(open + 7, close - open - 7));
  }
  return 0;
}

bool resolve_spm_scope(int& pe, int& bank) {
  svScope scope = svGetScope();
  const char* scope_name = scope == nullptr ? nullptr : svGetNameFromScope(scope);
  if (scope_name == nullptr) return false;
  const std::string name(scope_name);
  const int row = extract_scope_index(name, "g_pe_r");
  const int col = extract_scope_index(name, "g_pe_c");
  pe = row * kMeshX + col;
  bank = extract_scope_index(name, "banks");
  return pe >= 0 && pe < kNumPe && bank >= 0 && bank < kNumBanks;
}

}  // namespace

extern "C" int pmem_read(int raddr) {
  int pe = 0;
  int bank = 0;
  if (!resolve_spm_scope(pe, bank) || raddr < 0 || raddr >= int(kBankWords)) return 0;
  return int(g_spm[pe][bank][uint32_t(raddr)]);
}

extern "C" void pmem_write(int waddr, int wdata, char byte_num) {
  int pe = 0;
  int bank = 0;
  if (!resolve_spm_scope(pe, bank) || waddr < 0 || waddr >= int(kBankWords)) return;
  if (pe == 1 && bank == 7 && waddr == 1) {
    std::printf("debug spm_write pe=1 word=15 cycle=%llu data=0x%08x byte=%u\n",
                static_cast<unsigned long long>(g_time >> 1), uint32_t(wdata),
                unsigned(uint8_t(byte_num)));
  }
  if (pe == 11 && bank == 5 && waddr == 929) {
    std::printf("factor814_spm_write cycle=%llu data=0x%08x byte=%u\n",
                static_cast<unsigned long long>(g_time >> 1), uint32_t(wdata),
                unsigned(uint8_t(byte_num)));
  }
  const uint32_t shift = uint32_t(uint8_t(byte_num)) * 8u;
  const uint32_t mask = 0xffu << shift;
  uint32_t& word = g_spm[pe][bank][uint32_t(waddr)];
  word = (word & ~mask) | (uint32_t(wdata) & mask);
}

namespace {

struct NodeLists {
  struct ResidentVariable {
    uint32_t local_node_id;
    uint32_t state_base;
    uint32_t global_id;
    uint32_t state_words;
  };

  struct DirectedFactor {
    uint32_t local_node_id;
    uint32_t state_base;
    uint32_t physical_state_base;
    uint32_t physical_factor_id;
    uint8_t direction;
  };

  std::vector<uint32_t> variables;
  std::vector<uint32_t> factors;
  std::vector<ResidentVariable> resident_variables;
  std::vector<DirectedFactor> directed_factors;
};

struct DmaRange {
  uint32_t spm_word_addr = 0;
  uint32_t word_count = 0;
  std::string type;
};

using DmaRanges = std::array<std::vector<DmaRange>, kNumPe>;

struct PersistentState {
  std::map<uint32_t, std::vector<uint32_t>> variables;
  std::map<uint32_t, std::vector<uint32_t>> factors;
};

struct StateLocation {
  uint32_t dram_addr = 0;
  int pe = 0;
  uint32_t spm_addr = 0;
};

struct StateLocations {
  std::map<uint32_t, StateLocation> variables;
  std::map<uint32_t, StateLocation> factors;
};

struct BaObservation {
  uint32_t camera_id;
  uint32_t landmark_id;
  double u;
  double v;
};

struct BaDataset {
  uint32_t num_cameras = 0;
  std::array<double, 4> intrinsics{};
  std::vector<BaObservation> observations;
};

uint32_t spm_read_word(int pe, uint32_t addr) {
  const uint32_t bank = (addr >> 1) & 0x7u;
  const uint32_t row_word = (addr >> 4) * 2u + (addr & 1u);
  return g_spm[pe][bank][row_word];
}

void spm_write_word(int pe, uint32_t addr, uint32_t value) {
  const uint32_t bank = (addr >> 1) & 0x7u;
  const uint32_t row_word = (addr >> 4) * 2u + (addr & 1u);
  g_spm[pe][bank][row_word] = value;
}

float u2f(uint32_t value) {
  float result = 0.0f;
  std::memcpy(&result, &value, sizeof(result));
  return result;
}

bool load_ba_dataset(const std::string& path, BaDataset& dataset) {
  std::ifstream input(path);
  if (!input) {
    std::printf("FAIL: cannot open BA dataset %s\n", path.c_str());
    return false;
  }
  std::vector<double> values;
  std::string line;
  while (std::getline(input, line)) {
    const size_t comment = line.find('#');
    if (comment != std::string::npos) line.resize(comment);
    std::istringstream stream(line);
    double value = 0.0;
    while (stream >> value) values.push_back(value);
  }
  if (values.size() < 7) return false;
  size_t cursor = 0;
  const uint32_t cameras = uint32_t(values[cursor++]);
  const uint32_t landmarks = uint32_t(values[cursor++]);
  const uint32_t observations = uint32_t(values[cursor++]);
  const bool supported_shape =
      (cameras == 20u && landmarks == 1216u && observations == 3917u) ||
      (cameras == 10u && landmarks == 640u && observations == 1801u);
  if (!supported_shape ||
      values.size() < cursor + 4u + 4u * observations) {
    std::printf("FAIL: BA dataset shape mismatch cameras=%u landmarks=%u observations=%u\n",
                cameras, landmarks, observations);
    return false;
  }
  dataset.num_cameras = cameras;
  g_num_cameras = cameras;
  for (double& intrinsic : dataset.intrinsics) intrinsic = values[cursor++];
  dataset.observations.clear();
  dataset.observations.reserve(observations);
  for (uint32_t i = 0; i < observations; ++i) {
    const uint32_t camera = uint32_t(values[cursor++]);
    const uint32_t landmark = uint32_t(values[cursor++]);
    const double u = values[cursor++];
    const double v = values[cursor++];
    if (camera >= cameras || landmark >= landmarks) return false;
    dataset.observations.push_back({camera, cameras + landmark, u, v});
  }
  return true;
}

double ba_are(const PersistentState& state, const BaDataset& dataset) {
  double error_sum = 0.0;
  size_t observation_index = 0;
  for (const auto& observation : dataset.observations) {
    const auto camera = state.variables.find(observation.camera_id);
    const auto landmark = state.variables.find(observation.landmark_id);
    if (camera == state.variables.end() || landmark == state.variables.end() ||
        camera->second.size() != kCameraStateWords ||
        landmark->second.size() != kLandmarkStateWords) {
      std::printf("ARE invalid record observation=%zu camera=%u landmark=%u "
                  "camera_words=%zu landmark_words=%zu\n",
                  observation_index, observation.camera_id, observation.landmark_id,
                  camera == state.variables.end() ? 0u : camera->second.size(),
                  landmark == state.variables.end() ? 0u : landmark->second.size());
      return std::numeric_limits<double>::infinity();
    }
    double t[3], w[3], point[3];
    for (int i = 0; i < 3; ++i) {
      t[i] = u2f(camera->second[54 + i]);
      w[i] = u2f(camera->second[57 + i]);
      point[i] = u2f(landmark->second[18 + i]);
    }
    const double theta_sq = w[0] * w[0] + w[1] * w[1] + w[2] * w[2];
    double rotated[3] = {point[0], point[1], point[2]};
    if (theta_sq >= 1.0e-16) {
      const double theta = std::sqrt(theta_sq);
      const double a = std::sin(theta) / theta;
      const double b = (1.0 - std::cos(theta)) / theta_sq;
      const double cross[3] = {
          w[1] * point[2] - w[2] * point[1],
          w[2] * point[0] - w[0] * point[2],
          w[0] * point[1] - w[1] * point[0],
      };
      const double double_cross[3] = {
          w[1] * cross[2] - w[2] * cross[1],
          w[2] * cross[0] - w[0] * cross[2],
          w[0] * cross[1] - w[1] * cross[0],
      };
      for (int i = 0; i < 3; ++i) rotated[i] += a * cross[i] + b * double_cross[i];
    }
    const double x = rotated[0] + t[0];
    const double y = rotated[1] + t[1];
    const double z = rotated[2] + t[2];
    if (!std::isfinite(z) || z == 0.0) {
      std::printf("ARE invalid geometry observation=%zu camera=%u landmark=%u "
                  "t={%.9g,%.9g,%.9g} w={%.9g,%.9g,%.9g} "
                  "point={%.9g,%.9g,%.9g} z=%.9g "
                  "bits={%08x,%08x,%08x,%08x,%08x,%08x;%08x,%08x,%08x}\n",
                  observation_index, observation.camera_id, observation.landmark_id,
                  t[0], t[1], t[2], w[0], w[1], w[2],
                  point[0], point[1], point[2], z,
                  camera->second[54], camera->second[55], camera->second[56],
                  camera->second[57], camera->second[58], camera->second[59],
                  landmark->second[18], landmark->second[19], landmark->second[20]);
      return std::numeric_limits<double>::infinity();
    }
    const double pred_u = dataset.intrinsics[0] * x / z + dataset.intrinsics[2];
    const double pred_v = dataset.intrinsics[1] * y / z + dataset.intrinsics[3];
    const double error = std::hypot(observation.u - pred_u, observation.v - pred_v);
    if (!std::isfinite(error) || !std::isfinite(error_sum + error)) {
      std::printf("ARE non-finite error observation=%zu camera=%u landmark=%u "
                  "prediction={%.9g,%.9g} measured={%.9g,%.9g} z=%.9g\n",
                  observation_index, observation.camera_id, observation.landmark_id,
                  pred_u, pred_v, observation.u, observation.v, z);
      return std::numeric_limits<double>::infinity();
    }
    error_sum += error;
    ++observation_index;
  }
  return error_sum / double(dataset.observations.size());
}

unsigned popcount16(uint16_t value) {
  unsigned count = 0;
  while (value != 0u) {
    count += value & 1u;
    value >>= 1;
  }
  return count;
}

struct DmaAxiSnapshot {
  std::array<bool, kNumDmaTile> ar_fire{};
  std::array<bool, kNumDmaTile> r_fire{};
  std::array<bool, kNumDmaTile> aw_fire{};
  std::array<bool, kNumDmaTile> w_fire{};
  std::array<bool, kNumDmaTile> b_fire{};
  std::array<uint32_t, kNumDmaTile> araddr{};
  std::array<uint32_t, kNumDmaTile> awaddr{};
  std::array<uint8_t, kNumDmaTile> arlen{};
  std::array<uint8_t, kNumDmaTile> awlen{};
  std::array<uint64_t, kNumDmaTile> wdata{};
  std::array<uint8_t, kNumDmaTile> wstrb{};
  std::array<bool, kNumDmaTile> arvalid{};
  std::array<bool, kNumDmaTile> awvalid{};
  std::array<bool, kNumDmaTile> wvalid{};
  std::array<bool, kNumDmaTile> wlast{};
  std::array<bool, kNumDmaTile> bready{};
};

void drive_dma_axi(Vba_mesh_4x4_region_top* dut) {
  for (int tile = 0; tile < kNumDmaTile; ++tile) {
    const auto& ramulator = g_dma_ramulator[tile];
    dut->dma_axi_arready_i[tile] = ramulator ? ramulator->ar_ready() : 0;
    dut->dma_axi_rdata_i[tile] = ramulator ? ramulator->r_data() : 0;
    dut->dma_axi_rvalid_i[tile] = ramulator ? ramulator->r_valid() : 0;
    dut->dma_axi_rlast_i[tile] = ramulator ? ramulator->r_last() : 0;
    dut->dma_axi_awready_i[tile] = ramulator ? ramulator->aw_ready() : 0;
    dut->dma_axi_wready_i[tile] = ramulator ? ramulator->w_ready() : 0;
    dut->dma_axi_bvalid_i[tile] = ramulator ? ramulator->b_valid() : 0;
  }
}

DmaAxiSnapshot sample_dma_axi(Vba_mesh_4x4_region_top* dut) {
  DmaAxiSnapshot snapshot;
  for (int tile = 0; tile < kNumDmaTile; ++tile) {
    snapshot.arvalid[tile] = dut->dma_axi_arvalid_o[tile];
    snapshot.awvalid[tile] = dut->dma_axi_awvalid_o[tile];
    snapshot.wvalid[tile] = dut->dma_axi_wvalid_o[tile];
    snapshot.wlast[tile] = dut->dma_axi_wlast_o[tile];
    snapshot.bready[tile] = dut->dma_axi_bready_o[tile];
    snapshot.ar_fire[tile] = snapshot.arvalid[tile] && dut->dma_axi_arready_i[tile];
    snapshot.r_fire[tile] = dut->dma_axi_rvalid_i[tile] && dut->dma_axi_rready_o[tile];
    snapshot.aw_fire[tile] = snapshot.awvalid[tile] && dut->dma_axi_awready_i[tile];
    snapshot.w_fire[tile] = snapshot.wvalid[tile] && dut->dma_axi_wready_i[tile];
    snapshot.b_fire[tile] = dut->dma_axi_bvalid_i[tile] && snapshot.bready[tile];
    snapshot.araddr[tile] = dut->dma_axi_araddr_o[tile];
    snapshot.arlen[tile] = dut->dma_axi_arlen_o[tile];
    snapshot.awaddr[tile] = dut->dma_axi_awaddr_o[tile];
    snapshot.awlen[tile] = dut->dma_axi_awlen_o[tile];
    snapshot.wdata[tile] = dut->dma_axi_wdata_o[tile];
    snapshot.wstrb[tile] = dut->dma_axi_wstrb_o[tile];
  }
  return snapshot;
}

void update_dma_axi(const DmaAxiSnapshot& snapshot) {
  for (int tile = 0; tile < kNumDmaTile; ++tile) {
    auto& ramulator = g_dma_ramulator[tile];
    if (!ramulator) continue;
    ramulator->observe_ar_valid(snapshot.arvalid[tile]);
    ramulator->observe_aw_valid(snapshot.awvalid[tile]);
    ramulator->observe_w_valid(snapshot.wvalid[tile]);
    ramulator->observe_b_ready(snapshot.bready[tile]);
    if (snapshot.r_fire[tile]) ramulator->accept_r();
    if (snapshot.ar_fire[tile]) {
      ramulator->accept_ar(snapshot.araddr[tile], snapshot.arlen[tile]);
    }
    if (snapshot.b_fire[tile]) ramulator->accept_b();
    if (snapshot.aw_fire[tile]) {
      ramulator->accept_aw(snapshot.awaddr[tile], snapshot.awlen[tile]);
    }
    if (snapshot.w_fire[tile]) {
      ramulator->accept_w(snapshot.wdata[tile], snapshot.wstrb[tile],
                          snapshot.wlast[tile]);
    }
    ramulator->tick();
  }
}

void tick(Vba_mesh_4x4_region_top* dut) {
  dut->clk = 0;
  drive_dma_axi(dut);
  dut->eval();
  const DmaAxiSnapshot dma_snapshot = sample_dma_axi(dut);
  ++g_time;
  dut->clk = 1;
  dut->eval();
  update_dma_axi(dma_snapshot);
  ++g_time;
}

void clear_inputs(Vba_mesh_4x4_region_top* dut) {
  dut->bitmap_wr_valid_i = 0;
  dut->bitmap_target_pe_i = 0;
  dut->bitmap_is_factor_i = 0;
  dut->bitmap_next_i = 0;
  dut->bitmap_chunk_idx_i = 0;
  dut->bitmap_data_i = 0;
  dut->bitmap_mask_i = 0;
  dut->region_start_i = 0;
  dut->region_clear_i = 0;
  dut->region_k_local_i = 1;
  dut->transition_enable_i = 0;
  dut->transition_clear_i = 0;
  dut->transition_start_i = 0;
  dut->transition_cfg_valid_i = 0;
  dut->transition_cfg_tile_i = 0;
  dut->transition_cfg_is_store_i = 0;
  dut->transition_cfg_trigger_i = 0;
  dut->transition_cfg_trigger_pe_i = 0;
  dut->transition_cfg_trigger_node_i = 0;
  dut->transition_cfg_trigger_is_factor_i = 0;
  dut->transition_cfg_second_node_valid_i = 0;
  dut->transition_cfg_second_trigger_pe_i = 0;
  dut->transition_cfg_second_trigger_node_i = 0;
  dut->transition_cfg_second_trigger_is_factor_i = 0;
  dut->transition_cfg_wait_store_tag_i = 0;
  dut->transition_cfg_dma_pe_i = 0;
  dut->transition_cfg_dram_addr_i = 0;
  dut->transition_cfg_spm_addr_i = 0;
  dut->transition_cfg_length_words_i = 0;
  dut->transition_cfg_dma_tag_i = 0;
  for (int tile = 0; tile < kNumDmaTile; ++tile) {
    dut->dma_desc_valid_i[tile] = 0;
    dut->dma_desc_direction_i[tile] = 0;
    dut->dma_desc_pe_id_i[tile] = 0;
    dut->dma_desc_dram_addr_i[tile] = 0;
    dut->dma_desc_spm_addr_i[tile] = 0;
    dut->dma_desc_length_words_i[tile] = 0;
    dut->dma_desc_tag_i[tile] = 0;
    dut->dma_axi_arready_i[tile] = 0;
    dut->dma_axi_rdata_i[tile] = 0;
    dut->dma_axi_rvalid_i[tile] = 0;
    dut->dma_axi_rlast_i[tile] = 0;
    dut->dma_axi_awready_i[tile] = 0;
    dut->dma_axi_wready_i[tile] = 0;
    dut->dma_axi_bvalid_i[tile] = 0;
  }
}

bool load_image(int pe, const std::string& image_path) {
  std::ifstream input(image_path, std::ios::binary);
  if (!input) {
    std::printf("FAIL: cannot open BA image %s\n", image_path.c_str());
    return false;
  }
  std::vector<uint32_t> words(kSpmWords, 0);
  input.read(reinterpret_cast<char*>(words.data()), std::streamsize(words.size() * sizeof(uint32_t)));
  if (input.gcount() != std::streamsize(words.size() * sizeof(uint32_t))) {
    std::printf("FAIL: image %s has unexpected size\n", image_path.c_str());
    return false;
  }
  for (uint32_t addr = 0; addr < kSpmWords; ++addr) spm_write_word(pe, addr, words[addr]);
  return true;
}

bool read_image_words(const std::string& image_path, std::vector<uint32_t>& words) {
  std::ifstream input(image_path, std::ios::binary);
  if (!input) {
    std::printf("FAIL: cannot open BA image %s\n", image_path.c_str());
    return false;
  }
  words.assign(kSpmWords, 0u);
  input.read(reinterpret_cast<char*>(words.data()),
             std::streamsize(words.size() * sizeof(uint32_t)));
  if (input.gcount() != std::streamsize(words.size() * sizeof(uint32_t))) {
    std::printf("FAIL: image %s has unexpected size\n", image_path.c_str());
    return false;
  }
  return true;
}

uint32_t region_dram_addr(int region, int pe, uint32_t spm_addr) {
  return uint32_t(region) * kDramImageBytes
       + uint32_t(pe) * kSpmWords * sizeof(uint32_t)
       + spm_addr * sizeof(uint32_t);
}

void dram_write_word(uint32_t byte_addr, uint32_t value) {
  const size_t index = byte_addr >> 3;
  const unsigned shift = (byte_addr & 4u) != 0u ? 32u : 0u;
  const uint64_t mask = uint64_t{0xffffffffu} << shift;
  g_dma_dram[index] = (g_dma_dram[index] & ~mask) | (uint64_t(value) << shift);
}

bool load_region_node_schedule(const std::string& image_dir, int region,
                               std::array<NodeLists, kNumPe>& nodes) {
  char filename[64];
  std::snprintf(filename, sizeof(filename), "region_%02d_nodes.tsv", region);
  std::ifstream input(image_dir + "/" + filename);
  if (!input) {
    std::printf("FAIL: cannot open BA node schedule %s\n", filename);
    return false;
  }
  for (auto& pe_nodes : nodes) pe_nodes = {};
  std::string line;
  while (std::getline(input, line)) {
    if (line.empty()) continue;
    std::istringstream entry(line);
    int pe = 0;
    char kind = '\0';
    uint32_t node_id = 0;
    uint32_t state_base = 0;
    if (!(entry >> pe >> kind >> node_id >> state_base)) {
      std::printf("FAIL: malformed BA node schedule %s\n", filename);
      return false;
    }
    if (pe < 0 || pe >= kNumPe || state_base >= kSpmWords) {
      std::printf("FAIL: invalid BA node schedule entry pe=%d kind=%c node=%u base=0x%04x\n",
                  pe, kind, node_id, state_base);
      return false;
    }
    NodeLists& pe_nodes = nodes[pe];
    if ((kind == 'V' || kind == 'H') &&
        node_id >= kVarNodeBase && node_id < kFacNodeBase) {
      const bool duplicate = std::any_of(
          pe_nodes.resident_variables.begin(), pe_nodes.resident_variables.end(),
          [state_base](const NodeLists::ResidentVariable& variable) {
            return variable.state_base == state_base;
          });
      if (duplicate) {
        std::printf("FAIL: duplicate variable node in BA schedule pe=%d node=%u\n", pe, node_id);
        return false;
      }
      if (kind == 'V') pe_nodes.variables.push_back(node_id);
      uint32_t global_id = 0;
      if (!(entry >> global_id)) {
        std::printf("FAIL: variable entry lacks global ID pe=%d node=%u\n", pe, node_id);
        return false;
      }
      pe_nodes.resident_variables.push_back(
          {node_id, state_base, global_id,
           global_id < g_num_cameras ? kCameraStateWords : kLandmarkStateWords});
    } else if (kind == 'F' && node_id >= kFacNodeBase) {
      if (std::find(pe_nodes.factors.begin(), pe_nodes.factors.end(), node_id) != pe_nodes.factors.end()) {
        std::printf("FAIL: duplicate factor node in BA schedule pe=%d node=%u\n", pe, node_id);
        return false;
      }
      pe_nodes.factors.push_back(node_id);
      uint32_t physical_state_base = 0;
      uint32_t physical_factor_id = 0;
      unsigned direction = 0;
      if (!(entry >> physical_state_base >> direction >> physical_factor_id) ||
          physical_state_base + kFactorStateWords > kSpmWords || direction > 1u ||
          state_base != physical_state_base + (direction == 0u ? 0u : 27u)) {
        std::printf("FAIL: invalid BA directed factor metadata pe=%d node=%u state=0x%04x\n",
                    pe, node_id, state_base);
        return false;
      }
      pe_nodes.directed_factors.push_back(
          {node_id, state_base, physical_state_base, physical_factor_id, uint8_t(direction)});
    } else {
      std::printf("FAIL: invalid BA node kind/range pe=%d kind=%c node=%u\n", pe, kind, node_id);
      return false;
    }
  }
  if (!input.eof()) {
    std::printf("FAIL: malformed BA node schedule %s\n", filename);
    return false;
  }
  return true;
}

bool load_region_dma_sections(const std::string& image_dir, int region,
                              DmaRanges& ranges) {
  char filename[64];
  std::snprintf(filename, sizeof(filename), "region_%02d_sections.tsv", region);
  std::ifstream input(image_dir + "/" + filename);
  if (!input) {
    std::printf("FAIL: cannot open BA DMA section schedule %s\n", filename);
    return false;
  }
  for (auto& pe_ranges : ranges) pe_ranges.clear();
  std::string line;
  while (std::getline(input, line)) {
    if (line.empty()) continue;
    std::istringstream entry(line);
    int pe = 0;
    DmaRange range;
    if (!(entry >> pe >> range.spm_word_addr >> range.word_count >> range.type) ||
        pe < 0 || pe >= kNumPe || range.word_count == 0 ||
        (range.spm_word_addr & 1u) != 0u || (range.word_count & 1u) != 0u ||
        range.spm_word_addr + range.word_count > kSpmWords) {
      std::printf("FAIL: malformed or unaligned BA DMA section: %s\n", line.c_str());
      return false;
    }
    ranges[pe].push_back(range);
  }
  for (int pe = 0; pe < kNumPe; ++pe) {
    if (ranges[pe].empty()) {
      std::printf("FAIL: BA DMA section schedule has no ranges for pe=%d\n", pe);
      return false;
    }
  }
  return input.eof();
}

void restore_persistent_state(const std::array<NodeLists, kNumPe>& nodes,
                              const PersistentState& state) {
  for (int pe = 0; pe < kNumPe; ++pe) {
    for (const auto& variable : nodes[pe].resident_variables) {
      const auto found = state.variables.find(variable.global_id);
      if (found == state.variables.end()) continue;
      for (uint32_t word = 0; word < variable.state_words; ++word) {
        spm_write_word(pe, variable.state_base + word, found->second[word]);
      }
    }
    std::map<uint32_t, uint32_t> physical_bases;
    for (const auto& factor : nodes[pe].directed_factors) {
      physical_bases.emplace(factor.physical_factor_id, factor.physical_state_base);
    }
    for (const auto& [factor_id, base] : physical_bases) {
      const auto found = state.factors.find(factor_id);
      if (found == state.factors.end()) continue;
      for (uint32_t word = 0; word < kFactorStateWords; ++word) {
        spm_write_word(pe, base + word, found->second[word]);
      }
    }
  }
}

void capture_persistent_state(const std::array<NodeLists, kNumPe>& nodes,
                              PersistentState& state) {
  for (int pe = 0; pe < kNumPe; ++pe) {
    for (const auto& variable : nodes[pe].resident_variables) {
      // Only the core copy executes the variable solve. Halo copies are input
      // replicas and may still contain an older state, so they must never
      // overwrite the authoritative result during a Region commit.
      if (std::find(nodes[pe].variables.begin(), nodes[pe].variables.end(),
                    variable.local_node_id) == nodes[pe].variables.end()) {
        continue;
      }
      auto& words = state.variables[variable.global_id];
      words.resize(variable.state_words);
      for (uint32_t word = 0; word < variable.state_words; ++word) {
        words[word] = spm_read_word(pe, variable.state_base + word);
      }
    }
    std::map<uint32_t, uint32_t> physical_bases;
    for (const auto& factor : nodes[pe].directed_factors) {
      physical_bases.emplace(factor.physical_factor_id, factor.physical_state_base);
    }
    for (const auto& [factor_id, base] : physical_bases) {
      auto& words = state.factors[factor_id];
      words.resize(kFactorStateWords);
      for (uint32_t word = 0; word < kFactorStateWords; ++word) {
        words[word] = spm_read_word(pe, base + word);
      }
    }
  }
}

void print_variable_delta(const std::array<NodeLists, kNumPe>& nodes,
                          const PersistentState& before,
                          const PersistentState& after, int region) {
  std::array<uint64_t, 2> negative_message_diagonals{};
  std::array<uint64_t, 2> nonfinite_message_diagonals{};
  std::array<double, 2> minimum_message_diagonal{
      std::numeric_limits<double>::infinity(),
      std::numeric_limits<double>::infinity()};
  for (const auto& [factor_id, words] : after.factors) {
    (void)factor_id;
    if (words.size() != kFactorStateWords) continue;
    constexpr unsigned camera_diag[] = {0, 6, 11, 15, 18, 20};
    constexpr unsigned landmark_diag[] = {0, 3, 5};
    for (unsigned packed : camera_diag) {
      const double value = double(u2f(words[6 + packed]));
      if (!std::isfinite(value)) ++nonfinite_message_diagonals[0];
      else {
        if (value < 0.0) ++negative_message_diagonals[0];
        minimum_message_diagonal[0] = std::min(minimum_message_diagonal[0], value);
      }
    }
    for (unsigned packed : landmark_diag) {
      const double value = double(u2f(words[27 + 3 + packed]));
      if (!std::isfinite(value)) ++nonfinite_message_diagonals[1];
      else {
        if (value < 0.0) ++negative_message_diagonals[1];
        minimum_message_diagonal[1] = std::min(minimum_message_diagonal[1], value);
      }
    }
  }
  std::printf("region=%d committed_factor_diagonals "
              "camera={negative=%llu nonfinite=%llu min=%.9g} "
              "landmark={negative=%llu nonfinite=%llu min=%.9g}\n",
              region,
              static_cast<unsigned long long>(negative_message_diagonals[0]),
              static_cast<unsigned long long>(nonfinite_message_diagonals[0]),
              minimum_message_diagonal[0],
              static_cast<unsigned long long>(negative_message_diagonals[1]),
              static_cast<unsigned long long>(nonfinite_message_diagonals[1]),
              minimum_message_diagonal[1]);
  std::array<double, 2> sum_sq{};
  std::array<double, 2> max_norm{};
  std::array<uint32_t, 2> max_id{};
  std::array<uint64_t, 2> count{};
  for (int pe = 0; pe < kNumPe; ++pe) {
    for (const auto& variable : nodes[pe].resident_variables) {
      if (std::find(nodes[pe].variables.begin(), nodes[pe].variables.end(),
                    variable.local_node_id) == nodes[pe].variables.end()) continue;
      const auto old_it = before.variables.find(variable.global_id);
      const auto new_it = after.variables.find(variable.global_id);
      if (old_it == before.variables.end() || new_it == after.variables.end()) continue;
      const unsigned cls = variable.global_id < g_num_cameras ? 0u : 1u;
      const unsigned mean_base = cls == 0 ? 54u : 18u;
      const unsigned dim = cls == 0 ? 6u : 3u;
      double norm_sq = 0.0;
      for (unsigned i = 0; i < dim; ++i) {
        const double delta = double(u2f(new_it->second[mean_base + i]))
                           - double(u2f(old_it->second[mean_base + i]));
        norm_sq += delta * delta;
      }
      const double norm = std::sqrt(norm_sq);
      sum_sq[cls] += norm_sq;
      ++count[cls];
      if (norm > max_norm[cls]) {
        max_norm[cls] = norm;
        max_id[cls] = variable.global_id;
      }
    }
  }
  std::printf("region=%d variable_delta camera={count=%llu rms=%.9g max=%.9g id=%u} "
              "landmark={count=%llu rms=%.9g max=%.9g id=%u}\n",
              region, static_cast<unsigned long long>(count[0]),
              count[0] == 0 ? 0.0 : std::sqrt(sum_sq[0] / double(count[0])),
              max_norm[0], max_id[0], static_cast<unsigned long long>(count[1]),
              count[1] == 0 ? 0.0 : std::sqrt(sum_sq[1] / double(count[1])),
              max_norm[1], max_id[1]);
  for (unsigned cls = 0; cls < 2; ++cls) {
    const auto old_it = before.variables.find(max_id[cls]);
    const auto new_it = after.variables.find(max_id[cls]);
    if (old_it == before.variables.end() || new_it == after.variables.end()) continue;
    const unsigned mean_base = cls == 0 ? 54u : 18u;
    const unsigned dim = cls == 0 ? 6u : 3u;
    std::printf("region=%d variable_delta_worst class=%s id=%u before=", region,
                cls == 0 ? "camera" : "landmark", max_id[cls]);
    for (unsigned i = 0; i < dim; ++i)
      std::printf("%s%.9g", i == 0 ? "" : ",", double(u2f(old_it->second[mean_base + i])));
    std::printf(" after=");
    for (unsigned i = 0; i < dim; ++i)
      std::printf("%s%.9g", i == 0 ? "" : ",", double(u2f(new_it->second[mean_base + i])));
    const unsigned belief_base = cls == 0 ? 27u : 9u;
    const unsigned lambda_base = belief_base + dim;
    double residual_max = 0.0;
    double residual_scale = 0.0;
    double diagonal_min = std::numeric_limits<double>::infinity();
    double diagonal_max = 0.0;
    for (unsigned row = 0; row < dim; ++row) {
      double lhs = 0.0;
      double row_scale = 0.0;
      for (unsigned col = 0; col < dim; ++col) {
        const unsigned lo = std::min(row, col);
        const unsigned hi = std::max(row, col);
        const unsigned packed = lo * dim - lo * (lo - 1) / 2 + (hi - lo);
        const double lambda = double(u2f(new_it->second[lambda_base + packed]));
        const double mean = double(u2f(new_it->second[mean_base + col]));
        lhs += lambda * mean;
        row_scale += std::fabs(lambda * mean);
        if (row == col) {
          diagonal_min = std::min(diagonal_min, lambda);
          diagonal_max = std::max(diagonal_max, lambda);
        }
      }
      const double eta = double(u2f(new_it->second[belief_base + row]));
      residual_max = std::max(residual_max, std::fabs(lhs - eta));
      residual_scale = std::max(residual_scale, row_scale + std::fabs(eta));
    }
    std::printf(" solve={residual_max=%.9g relative=%.9g diag_min=%.9g diag_max=%.9g}\n",
                residual_max,
                residual_max / std::max(residual_scale, 1.0e-30),
                diagonal_min, diagonal_max);
  }
}

void reset_relinearization_counters(PersistentState& state) {
  for (auto& [factor_id, words] : state.factors) {
    (void)factor_id;
    if (words.size() == kFactorStateWords) words[41] = 1u;
  }
}

void synchronize_relinearization_reset(
    const StateLocations& locations,
    const std::array<NodeLists, kNumPe>& current_nodes) {
  for (const auto& [factor_id, location] : locations.factors) {
    (void)factor_id;
    dram_write_word(location.dram_addr + 41u * sizeof(uint32_t), 1u);
  }
  for (int pe = 0; pe < kNumPe; ++pe) {
    std::set<uint32_t> bases;
    for (const auto& factor : current_nodes[pe].directed_factors) {
      bases.insert(factor.physical_state_base);
    }
    for (uint32_t base : bases) spm_write_word(pe, base + 41u, 1u);
  }
}

bool load_region_images(const std::string& image_dir, int region, std::array<NodeLists, kNumPe>& nodes) {
  for (int pe = 0; pe < kNumPe; ++pe) {
    char filename[64];
    std::snprintf(filename, sizeof(filename), "region_%02d_pe_%02d.bin", region, pe);
    if (!load_image(pe, image_dir + "/" + filename)) return false;
  }
  return load_region_node_schedule(image_dir, region, nodes);
}

bool stage_region_images_in_dram(const std::string& image_dir,
                                 StateLocations& locations) {
  g_dma_dram.assign(kDramTotalBytes >> 3, 0);
  locations = {};
  for (int region = 0; region < int(kRegionCount); ++region) {
    std::array<NodeLists, kNumPe> nodes;
    if (!load_region_node_schedule(image_dir, region, nodes)) return false;
    for (int pe = 0; pe < kNumPe; ++pe) {
      char filename[64];
      std::snprintf(filename, sizeof(filename), "region_%02d_pe_%02d.bin", region, pe);
      std::vector<uint32_t> words;
      if (!read_image_words(image_dir + "/" + filename, words)) return false;
      for (uint32_t word = 0; word < kSpmWords; ++word) {
        dram_write_word(region_dram_addr(region, pe, word), words[word]);
      }
      for (const auto& variable : nodes[pe].resident_variables) {
        locations.variables.emplace(
            variable.global_id,
            StateLocation{region_dram_addr(region, pe, variable.state_base),
                          pe, variable.state_base});
      }
      for (const auto& factor : nodes[pe].directed_factors) {
        locations.factors.emplace(
            factor.physical_factor_id,
            StateLocation{region_dram_addr(region, pe, factor.physical_state_base),
                          pe, factor.physical_state_base});
      }
    }
  }
  return true;
}

void clear_spm_images() {
  for (auto& pe_banks : g_spm) {
    for (auto& bank : pe_banks) std::fill(bank.begin(), bank.end(), 0u);
  }
}

struct DmaTask {
  int pe = 0;
  int local_pe = 0;
  DmaRange range;
  uint8_t tag = 0;
};

int dma_tile_for_global_pe(int pe) {
  const int y = pe / kMeshX;
  const int x = pe & (kMeshX - 1);
  return (y >> 1) * 2 + (x >> 1);
}

int dma_local_pe_for_global_pe(int pe) {
  const int y = pe / kMeshX;
  const int x = pe & (kMeshX - 1);
  return ((y & 1) << 1) | (x & 1);
}

bool run_dma_ranges(Vba_mesh_4x4_region_top* dut, int region,
                    const DmaRanges& ranges, bool store,
                    uint32_t dram_base_bytes, const char* label,
                    uint64_t& elapsed_cycles) {
  std::array<std::vector<DmaTask>, kNumDmaTile> tasks;
  uint64_t total_words = 0;
  size_t total_tasks = 0;
  for (int pe = 0; pe < kNumPe; ++pe) {
    const int tile = dma_tile_for_global_pe(pe);
    for (const DmaRange& range : ranges[pe]) {
      if (range.word_count == 0 || (range.spm_word_addr & 1u) != 0u ||
          (range.word_count & 1u) != 0u ||
          range.spm_word_addr + range.word_count > kSpmWords) {
        std::printf("FAIL: invalid DMA range region=%d pe=%d addr=%u words=%u type=%s\n",
                    region, pe, range.spm_word_addr, range.word_count,
                    range.type.c_str());
        return false;
      }
      DmaTask task;
      task.pe = pe;
      task.local_pe = dma_local_pe_for_global_pe(pe);
      task.range = range;
      task.tag = uint8_t(tasks[tile].size());
      tasks[tile].push_back(task);
      total_words += range.word_count;
      ++total_tasks;
    }
  }

  std::array<size_t, kNumDmaTile> next{};
  std::array<bool, kNumDmaTile> active{};
  size_t completed = 0;
  const uint64_t start_cycle = g_time >> 1;
  constexpr int kDmaTimeoutCycles = 10000000;
  for (int cycle = 0; cycle < kDmaTimeoutCycles; ++cycle) {
    for (int tile = 0; tile < kNumDmaTile; ++tile) {
      dut->dma_desc_valid_i[tile] = 0;
      if (active[tile] || next[tile] >= tasks[tile].size()) continue;
      const DmaTask& task = tasks[tile][next[tile]];
      dut->dma_desc_valid_i[tile] = 1;
      dut->dma_desc_direction_i[tile] = store;
      dut->dma_desc_pe_id_i[tile] = task.local_pe;
      dut->dma_desc_dram_addr_i[tile] =
          dram_base_bytes + uint32_t(task.pe) * kSpmWords * sizeof(uint32_t) +
          task.range.spm_word_addr * sizeof(uint32_t);
      dut->dma_desc_spm_addr_i[tile] = task.range.spm_word_addr;
      dut->dma_desc_length_words_i[tile] = task.range.word_count;
      dut->dma_desc_tag_i[tile] = task.tag;
    }

    dut->clk = 0;
    drive_dma_axi(dut);
    dut->eval();
    std::array<bool, kNumDmaTile> desc_fire{};
    for (int tile = 0; tile < kNumDmaTile; ++tile) {
      desc_fire[tile] = dut->dma_desc_valid_i[tile] && dut->dma_desc_ready_o[tile];
    }
    tick(dut);

    for (int tile = 0; tile < kNumDmaTile; ++tile) {
      if (desc_fire[tile]) {
        active[tile] = true;
        ++next[tile];
      }
      if (dut->dma_error_o[tile] ||
          (g_dma_ramulator[tile] && g_dma_ramulator[tile]->protocol_error())) {
        std::printf("FAIL: DMA protocol error region=%d tile=%d phase=%s\n",
                    region, tile, label);
        return false;
      }
      if (dut->dma_done_valid_o[tile]) {
        if (!active[tile]) {
          std::printf("FAIL: unexpected DMA completion region=%d tile=%d phase=%s\n",
                      region, tile, label);
          return false;
        }
        const DmaTask& task = tasks[tile][next[tile] - 1];
        if (dut->dma_done_pe_id_o[tile] != unsigned(task.local_pe) ||
            dut->dma_done_tag_o[tile] != task.tag) {
          std::printf("FAIL: DMA completion mismatch region=%d tile=%d phase=%s "
                      "pe=%u/%d tag=%u/%u\n",
                      region, tile, label, unsigned(dut->dma_done_pe_id_o[tile]),
                      task.local_pe, unsigned(dut->dma_done_tag_o[tile]),
                      unsigned(task.tag));
          return false;
        }
        active[tile] = false;
        ++completed;
      }
    }

    bool ramulator_idle = true;
    for (const auto& ramulator : g_dma_ramulator) {
      ramulator_idle = ramulator_idle && ramulator && ramulator->idle();
    }
    if (completed == total_tasks && ramulator_idle) {
      elapsed_cycles = (g_time >> 1) - start_cycle;
      for (int tile = 0; tile < kNumDmaTile; ++tile) dut->dma_desc_valid_i[tile] = 0;
      std::printf("region=%d DMA Ramulator %s cycles=%llu words=%llu descriptors=%zu\n",
                  region, label, static_cast<unsigned long long>(elapsed_cycles),
                  static_cast<unsigned long long>(total_words), total_tasks);
      return true;
    }
  }
  std::printf("FAIL: DMA timeout region=%d phase=%s completed=%zu/%zu\n",
              region, label, completed, total_tasks);
  return false;
}

bool push_transition_desc(Vba_mesh_4x4_region_top* dut, int tile, bool store,
                          uint8_t trigger, int trigger_pe, uint32_t trigger_node,
                          bool trigger_factor, bool second_valid,
                          int second_pe, uint32_t second_node, bool second_factor,
                          uint8_t wait_tag, int dma_pe, uint32_t dram_addr,
                          uint32_t spm_addr, uint32_t words, uint8_t tag) {
  dut->transition_cfg_tile_i = tile;
  dut->transition_cfg_is_store_i = store;
  dut->transition_cfg_trigger_i = trigger;
  dut->transition_cfg_trigger_pe_i = trigger_pe;
  dut->transition_cfg_trigger_node_i = trigger_node;
  dut->transition_cfg_trigger_is_factor_i = trigger_factor;
  dut->transition_cfg_second_node_valid_i = second_valid;
  dut->transition_cfg_second_trigger_pe_i = second_pe;
  dut->transition_cfg_second_trigger_node_i = second_node;
  dut->transition_cfg_second_trigger_is_factor_i = second_factor;
  dut->transition_cfg_wait_store_tag_i = wait_tag;
  dut->transition_cfg_dma_pe_i = dma_pe;
  dut->transition_cfg_dram_addr_i = dram_addr;
  dut->transition_cfg_spm_addr_i = spm_addr;
  dut->transition_cfg_length_words_i = words;
  dut->transition_cfg_dma_tag_i = tag;
  dut->transition_cfg_valid_i = 1;
  int timeout = 4000;
  while (!dut->transition_cfg_ready_o && --timeout > 0) tick(dut);
  if (!dut->transition_cfg_ready_o) {
    std::printf("FAIL: transition descriptor ready timeout tile=%d tag=%u\n",
                tile, unsigned(tag));
    dut->transition_cfg_valid_i = 0;
    return false;
  }
  tick(dut);
  dut->transition_cfg_valid_i = 0;
  return true;
}

bool overlaps_current_range(const DmaRanges& current_ranges, int pe,
                            uint32_t base, uint32_t words) {
  const uint32_t end = base + words;
  for (const DmaRange& range : current_ranges[pe]) {
    const uint32_t range_end = range.spm_word_addr + range.word_count;
    if (base < range_end && range.spm_word_addr < end) return true;
  }
  return false;
}

struct TransitionLoad {
  uint32_t dram_addr = 0;
  uint32_t spm_addr = 0;
  uint32_t words = 0;
  uint8_t trigger = 3;
};

void coalesce_transition_loads(std::vector<TransitionLoad>& loads) {
  std::sort(loads.begin(), loads.end(), [](const TransitionLoad& lhs,
                                           const TransitionLoad& rhs) {
    if (lhs.trigger != rhs.trigger) return lhs.trigger < rhs.trigger;
    return lhs.spm_addr < rhs.spm_addr;
  });
  std::vector<TransitionLoad> merged;
  for (const TransitionLoad& load : loads) {
    if (!merged.empty() && merged.back().trigger == load.trigger &&
        merged.back().dram_addr + merged.back().words * sizeof(uint32_t) ==
            load.dram_addr &&
        merged.back().spm_addr + merged.back().words == load.spm_addr &&
        merged.back().words + load.words <= 65535u) {
      merged.back().words += load.words;
    } else {
      merged.push_back(load);
    }
  }
  loads = std::move(merged);
}

bool program_region_transition(
    Vba_mesh_4x4_region_top* dut, int current_region, int next_region,
    const std::array<NodeLists, kNumPe>& current_nodes,
    const std::array<NodeLists, kNumPe>& next_nodes,
    const DmaRanges& current_ranges, const DmaRanges& next_ranges,
    const StateLocations& locations, StateLocations& planned_locations) {
  dut->transition_enable_i = 1;
  dut->transition_clear_i = 0xf;
  tick(dut);
  dut->transition_clear_i = 0;
  tick(dut);

  std::array<unsigned, kNumDmaTile> descriptor_count{};
  std::set<uint32_t> updated_variables;
  planned_locations = locations;
  for (int pe = 0; pe < kNumPe; ++pe) {
    const int tile = dma_tile_for_global_pe(pe);
    const int local_pe = dma_local_pe_for_global_pe(pe);
    for (uint32_t local_node : current_nodes[pe].variables) {
      const auto found = std::find_if(
          current_nodes[pe].resident_variables.begin(), current_nodes[pe].resident_variables.end(),
          [local_node](const NodeLists::ResidentVariable& variable) {
            return variable.local_node_id == local_node;
          });
      if (found == current_nodes[pe].resident_variables.end()) return false;
      const uint8_t tag = uint8_t(descriptor_count[tile]++);
      const uint32_t dram = region_dram_addr(current_region, pe, found->state_base);
      if (!push_transition_desc(dut, tile, true, 1, local_pe, local_node, false,
                                false, 0, 0, false, 0, local_pe, dram,
                                found->state_base, found->state_words, tag)) return false;
      planned_locations.variables[found->global_id] = {dram, pe, found->state_base};
      updated_variables.insert(found->global_id);
    }

    for (const DmaRange& range : current_ranges[pe]) {
      if (range.type != "factor_state") continue;
      const uint8_t tag = uint8_t(descriptor_count[tile]++);
      const uint32_t dram = region_dram_addr(current_region, pe, range.spm_word_addr);
      const uint32_t expected_factor_commits =
          uint32_t(current_nodes[pe].directed_factors.size()) * 2u;
      if (!push_transition_desc(dut, tile, true, 2, local_pe,
                                expected_factor_commits, false,
                                false, 0, 0, false, 0, local_pe, dram,
                                range.spm_word_addr, range.word_count, tag)) return false;
    }
    for (const auto& factor : current_nodes[pe].directed_factors) {
      planned_locations.factors[factor.physical_factor_id] = {
          region_dram_addr(current_region, pe, factor.physical_state_base),
          pe, factor.physical_state_base};
    }
  }

  for (int pe = 0; pe < kNumPe; ++pe) {
    const int tile = dma_tile_for_global_pe(pe);
    const int local_pe = dma_local_pe_for_global_pe(pe);
    std::vector<TransitionLoad> dynamic_loads;

    for (const DmaRange& range : next_ranges[pe]) {
      if (range.type == "camera_state" || range.type == "landmark_state" ||
          range.type == "factor_state") continue;
      const bool immediate = !overlaps_current_range(
          current_ranges, pe, range.spm_word_addr, range.word_count);
      const uint8_t tag = uint8_t(descriptor_count[tile]++);
      if (!push_transition_desc(
              dut, tile, false, immediate ? 0 : 3, 0, 0, false,
              false, 0, 0, false, 0, local_pe,
              region_dram_addr(next_region, pe, range.spm_word_addr),
              range.spm_word_addr, range.word_count, tag)) return false;
    }

    for (const auto& variable : next_nodes[pe].resident_variables) {
      const auto source = planned_locations.variables.find(variable.global_id);
      if (source == planned_locations.variables.end()) {
        std::printf("FAIL: no persistent variable source id=%u\n", variable.global_id);
        return false;
      }
      const bool already_resident = std::any_of(
          current_nodes[pe].resident_variables.begin(),
          current_nodes[pe].resident_variables.end(),
          [&variable](const NodeLists::ResidentVariable& current) {
            return current.global_id == variable.global_id &&
                   current.state_base == variable.state_base;
          });
      if (already_resident) continue;
      const bool immediate = updated_variables.count(variable.global_id) == 0 &&
          !overlaps_current_range(current_ranges, pe, variable.state_base,
                                  variable.state_words);
      dynamic_loads.push_back({source->second.dram_addr, variable.state_base,
                               variable.state_words,
                               uint8_t(immediate ? 0 : 3)});
    }

    std::map<uint32_t, uint32_t> next_factor_bases;
    for (const auto& factor : next_nodes[pe].directed_factors) {
      next_factor_bases.emplace(factor.physical_factor_id, factor.physical_state_base);
    }
    for (const auto& [factor_id, target_base] : next_factor_bases) {
      const auto source = planned_locations.factors.find(factor_id);
      if (source == planned_locations.factors.end()) {
        std::printf("FAIL: no persistent factor source id=%u\n", factor_id);
        return false;
      }
      const bool already_resident = std::any_of(
          current_nodes[pe].directed_factors.begin(),
          current_nodes[pe].directed_factors.end(),
          [factor_id, target_base](const NodeLists::DirectedFactor& current) {
            return current.physical_factor_id == factor_id &&
                   current.physical_state_base == target_base;
          });
      if (already_resident) continue;
      dynamic_loads.push_back({source->second.dram_addr, target_base,
                               kFactorStateWords, 3});
    }

    coalesce_transition_loads(dynamic_loads);
    for (const TransitionLoad& load : dynamic_loads) {
      const uint8_t tag = uint8_t(descriptor_count[tile]++);
      if (!push_transition_desc(
              dut, tile, false, load.trigger, 0, 0, false,
              false, 0, 0, false, 0, local_pe, load.dram_addr,
              load.spm_addr, load.words, tag)) return false;
    }
  }

  for (int tile = 0; tile < kNumDmaTile; ++tile) {
    if (descriptor_count[tile] > 512u) {
      std::printf("FAIL: transition descriptor overflow tile=%d count=%u\n",
                  tile, descriptor_count[tile]);
      return false;
    }
    std::printf("transition tile=%d descriptors=%u\n", tile,
                descriptor_count[tile]);
  }
  dut->transition_start_i = 0xf;
  tick(dut);
  dut->transition_start_i = 0;
  return true;
}

DmaRanges build_result_ranges(const std::array<NodeLists, kNumPe>& nodes) {
  DmaRanges ranges;
  for (int pe = 0; pe < kNumPe; ++pe) {
    for (const auto& variable : nodes[pe].resident_variables) {
      if (std::find(nodes[pe].variables.begin(), nodes[pe].variables.end(),
                    variable.local_node_id) != nodes[pe].variables.end()) {
        ranges[pe].push_back({variable.state_base, variable.state_words,
                              "variable_state"});
      }
    }
    std::map<uint32_t, uint32_t> physical_bases;
    for (const auto& factor : nodes[pe].directed_factors) {
      physical_bases.emplace(factor.physical_factor_id,
                             factor.physical_state_base);
    }
    for (const auto& [factor_id, base] : physical_bases) {
      (void)factor_id;
      ranges[pe].push_back({base, kFactorStateWords, "factor_state"});
    }
    std::sort(ranges[pe].begin(), ranges[pe].end(),
              [](const DmaRange& lhs, const DmaRange& rhs) {
                return lhs.spm_word_addr < rhs.spm_word_addr;
              });
    std::vector<DmaRange> merged;
    for (const DmaRange& range : ranges[pe]) {
      if (!merged.empty() &&
          range.spm_word_addr <= merged.back().spm_word_addr + merged.back().word_count) {
        const uint32_t end = std::max(
            merged.back().spm_word_addr + merged.back().word_count,
            range.spm_word_addr + range.word_count);
        merged.back().word_count = end - merged.back().spm_word_addr;
        merged.back().type = "mutable_state";
      } else {
        merged.push_back(range);
      }
    }
    ranges[pe] = std::move(merged);
  }
  return ranges;
}

uint32_t dram_read_word(uint32_t byte_addr) {
  const size_t index = byte_addr >> 3;
  if (index >= g_dma_dram.size()) return 0;
  const unsigned shift = (byte_addr & 4u) != 0u ? 32u : 0u;
  return uint32_t(g_dma_dram[index] >> shift);
}

bool verify_transition_stores(
    int region, const std::array<NodeLists, kNumPe>& nodes,
    const PersistentState& expected) {
  for (int pe = 0; pe < kNumPe; ++pe) {
    for (uint32_t local_node : nodes[pe].variables) {
      const auto variable = std::find_if(
          nodes[pe].resident_variables.begin(), nodes[pe].resident_variables.end(),
          [local_node](const NodeLists::ResidentVariable& item) {
            return item.local_node_id == local_node;
          });
      const auto words = variable == nodes[pe].resident_variables.end()
                       ? expected.variables.end()
                       : expected.variables.find(variable->global_id);
      if (variable == nodes[pe].resident_variables.end() ||
          words == expected.variables.end()) return false;
      bool record_match = true;
      for (uint32_t word = 0; word < variable->state_words; ++word) {
        const uint32_t actual = dram_read_word(
            region_dram_addr(region, pe, variable->state_base + word));
        if (actual != words->second[word]) {
          std::printf("FAIL: variable store mismatch region=%d pe=%d id=%u word=%u "
                      "expected=0x%08x actual=0x%08x\n",
                      region, pe, variable->global_id, word,
                      words->second[word], actual);
          record_match = false;
        }
      }
      if (!record_match) return false;
    }
    std::map<uint32_t, uint32_t> factor_bases;
    for (const auto& factor : nodes[pe].directed_factors) {
      factor_bases.emplace(factor.physical_factor_id, factor.physical_state_base);
    }
    for (const auto& [factor_id, base] : factor_bases) {
      const auto words = expected.factors.find(factor_id);
      if (words == expected.factors.end()) return false;
      for (uint32_t word = 0; word < kFactorStateWords; ++word) {
        const uint32_t actual = dram_read_word(
            region_dram_addr(region, pe, base + word));
        if (actual != words->second[word]) {
          std::printf("FAIL: factor store mismatch region=%d pe=%d id=%u word=%u\n",
                      region, pe, factor_id, word);
          return false;
        }
      }
    }
  }
  return true;
}

void reset_with_images(Vba_mesh_4x4_region_top* dut, const std::string& image_dir,
                       int region, std::array<NodeLists, kNumPe>& nodes) {
  DmaRanges load_ranges;
  clear_inputs(dut);
  dut->rst_n = 0;
  for (int i = 0; i < 4; ++i) tick(dut);
  for (auto& pe_banks : g_spm) {
    for (auto& bank : pe_banks) std::fill(bank.begin(), bank.end(), 0u);
  }
  if (use_dma_ramulator()) {
    if (!load_region_node_schedule(image_dir, region, nodes)) std::exit(2);
  } else if (!load_region_images(image_dir, region, nodes)) {
    std::exit(2);
  }
  if (use_dma_ramulator()) {
    if (!load_region_dma_sections(image_dir, region, load_ranges)) std::exit(2);
    clear_spm_images();
  }
  for (int i = 0; i < 2; ++i) tick(dut);
  dut->rst_n = 1;
  for (int i = 0; i < 5; ++i) tick(dut);
  if (use_dma_ramulator()) {
    if (!run_dma_ranges(dut, region, load_ranges, false,
                        uint32_t(region) * kDramImageBytes, "section_load",
                        g_last_dma_load_cycles)) {
      std::exit(2);
    }
    // DMA bank traffic advances memory-arbiter state. Reset transient control
    // state after preload while the DPI-backed SPM contents remain resident.
    dut->rst_n = 0;
    for (int i = 0; i < 4; ++i) tick(dut);
    dut->rst_n = 1;
    for (int i = 0; i < 5; ++i) tick(dut);
  }
}

void reset_control_preserve_spm(Vba_mesh_4x4_region_top* dut) {
  clear_inputs(dut);
  dut->rst_n = 0;
  for (int i = 0; i < 4; ++i) tick(dut);
  dut->rst_n = 1;
  for (int i = 0; i < 5; ++i) tick(dut);
}

bool write_bitmap_chunk(Vba_mesh_4x4_region_top* dut, int pe, bool is_factor,
                        uint8_t chunk_idx, uint64_t data, uint64_t mask) {
  dut->bitmap_target_pe_i = uint8_t(pe);
  dut->bitmap_is_factor_i = is_factor;
  dut->bitmap_next_i = 0;
  dut->bitmap_chunk_idx_i = chunk_idx;
  dut->bitmap_data_i = data;
  dut->bitmap_mask_i = mask;
  dut->bitmap_wr_valid_i = 1;
  int timeout = 2000;
  while (!dut->bitmap_wr_ready_o && --timeout > 0) tick(dut);
  if (!dut->bitmap_wr_ready_o) {
    std::printf("FAIL: bitmap ready timeout pe=%d type=%s chunk=%u\n", pe,
                is_factor ? "factor" : "variable", unsigned(chunk_idx));
    dut->bitmap_wr_valid_i = 0;
    return false;
  }
  tick(dut);
  dut->bitmap_wr_valid_i = 0;
  timeout = 2000;
  while (!dut->bitmap_wr_ready_o && --timeout > 0) tick(dut);
  if (!dut->bitmap_wr_ready_o) {
    std::printf("FAIL: bitmap seed drain timeout pe=%d type=%s chunk=%u\n", pe,
                is_factor ? "factor" : "variable", unsigned(chunk_idx));
    return false;
  }
  return true;
}

bool seed_nodes(Vba_mesh_4x4_region_top* dut, int pe, bool is_factor,
                const std::vector<uint32_t>& node_ids) {
  std::map<uint8_t, std::pair<uint64_t, uint64_t>> chunks;
  const uint32_t base = is_factor ? kFacNodeBase : kVarNodeBase;
  for (uint32_t node_id : node_ids) {
    const uint32_t local_idx = node_id - base;
    const uint8_t chunk = uint8_t(local_idx >> 6);
    const uint8_t bit = uint8_t(local_idx & 63u);
    chunks[chunk].first |= uint64_t(1) << bit;
    chunks[chunk].second |= uint64_t(1) << bit;
  }
  for (const auto& [chunk, bits] : chunks) {
    if (!write_bitmap_chunk(dut, pe, is_factor, chunk, bits.first, bits.second)) return false;
  }
  return true;
}

bool program_region(Vba_mesh_4x4_region_top* dut, const std::array<NodeLists, kNumPe>& nodes) {
  dut->region_clear_i = 0xffffu;
  tick(dut);
  dut->region_clear_i = 0;
  tick(dut);
  for (int pe = 0; pe < kNumPe; ++pe) {
    if (!seed_nodes(dut, pe, true, nodes[pe].factors)) return false;
    if (!seed_nodes(dut, pe, false, nodes[pe].variables)) return false;
  }
  return true;
}

bool check_factor_records(int region, const std::array<NodeLists, kNumPe>& nodes,
                          unsigned& completed_messages) {
  completed_messages = 0;
  for (int pe = 0; pe < kNumPe; ++pe) {
    for (const auto& factor : nodes[pe].directed_factors) {
      const uint32_t message_words = factor.direction == 0u ? 27u : 9u;
      bool message_nonzero = false;
      for (uint32_t word = 0; word < message_words; ++word) {
        const uint32_t bits = spm_read_word(pe, factor.state_base + word);
        const float value = u2f(bits);
        if (!std::isfinite(value)) {
          std::printf("FAIL: region=%d pe=%d factor_base=0x%04x dir=%u non-finite message word=%u\n",
                      region, pe, factor.physical_state_base,
                      unsigned(factor.direction), word);
          return false;
        }
        message_nonzero |= (bits & 0x7fffffffu) != 0u;
      }
      if (message_nonzero) ++completed_messages;
      // Invalid BA geometry deliberately publishes a neutral zero message and
      // leaves cache-valid clear so a later execution retries projection.
      // A nonzero message, however, must always originate from a cached
      // linearization record.
      if (message_nonzero && spm_read_word(pe, factor.physical_state_base + 42u) == 0u) {
        std::printf("FAIL: region=%d pe=%d factor_base=0x%04x has nonzero message without cache\n",
                    region, pe, factor.physical_state_base);
        return false;
      }
    }
  }
  return true;
}

unsigned count_completed_messages(const std::array<NodeLists, kNumPe>& nodes) {
  unsigned completed_messages = 0;
  for (int pe = 0; pe < kNumPe; ++pe) {
    for (const auto& factor : nodes[pe].directed_factors) {
      const uint32_t message_words = factor.direction == 0u ? 27u : 9u;
      bool message_nonzero = false;
      for (uint32_t word = 0; word < message_words; ++word) {
        message_nonzero |= (spm_read_word(pe, factor.state_base + word) & 0x7fffffffu) != 0u;
      }
      completed_messages += message_nonzero;
    }
  }
  return completed_messages;
}

unsigned count_expected_messages(const std::array<NodeLists, kNumPe>& nodes) {
  unsigned expected_messages = 0;
  for (const auto& pe_nodes : nodes) {
    expected_messages += unsigned(pe_nodes.directed_factors.size());
  }
  return expected_messages;
}

void print_completed_messages_by_pe(const std::array<NodeLists, kNumPe>& nodes) {
  std::printf("completed_messages_by_pe=");
  for (int pe = 0; pe < kNumPe; ++pe) {
    unsigned completed = 0;
    for (const auto& factor : nodes[pe].directed_factors) {
      const uint32_t message_words = factor.direction == 0u ? 27u : 9u;
      bool message_nonzero = false;
      for (uint32_t word = 0; word < message_words; ++word) {
        message_nonzero |= (spm_read_word(pe, factor.state_base + word) & 0x7fffffffu) != 0u;
      }
      completed += message_nonzero;
    }
    std::printf("%s%u", pe == 0 ? "" : ",", completed);
  }
  std::printf("\n");
}

void print_stalled_tx_debug(const Vba_mesh_4x4_region_top* dut) {
  std::printf("stalled_tx pe0={v=%u credit=%u dst=(%u,%u) addr=0x%04x} "
              "pe11={v=%u credit=%u dst=(%u,%u) addr=0x%04x}\n",
              unsigned(dut->debug_pe0_tx_valid_o), unsigned(dut->debug_pe0_tx_credit_o),
              unsigned(dut->debug_pe0_tx_dst_x_o), unsigned(dut->debug_pe0_tx_dst_y_o),
              unsigned(dut->debug_pe0_tx_addr_o),
              unsigned(dut->debug_pe11_tx_valid_o), unsigned(dut->debug_pe11_tx_credit_o),
              unsigned(dut->debug_pe11_tx_dst_x_o), unsigned(dut->debug_pe11_tx_dst_y_o),
              unsigned(dut->debug_pe11_tx_addr_o));
  std::printf("router_fwd={valid=0x%016llx credit=0x%016llx} "
              "router_rev={valid=0x%016llx credit=0x%016llx}\n",
              static_cast<unsigned long long>(dut->debug_router_fwd_valid_o),
              static_cast<unsigned long long>(dut->debug_router_fwd_credit_o),
              static_cast<unsigned long long>(dut->debug_router_rev_valid_o),
              static_cast<unsigned long long>(dut->debug_router_rev_credit_o));
}

bool run_region(Vba_mesh_4x4_region_top* dut, int region,
                const std::array<NodeLists, kNumPe>& nodes,
                uint64_t& elapsed_cycles, PersistentState& completed_state) {
  if (!program_region(dut, nodes)) return false;
  dut->region_k_local_i = 1;
  dut->region_start_i = 0xffffu;
  tick(dut);
  dut->region_start_i = 0;

  const int max_cycles = []() {
    const char* value = std::getenv("NOCBP_BA_MESH_TIMEOUT_CYCLES");
    return value == nullptr ? 500000 : std::max(1, std::atoi(value));
  }();
  uint64_t fetch_req_cycles = 0;
  uint64_t fetch_resp_cycles = 0;
  PerfStats perf;
  const auto pes = pe_models(dut);
  uint16_t factor_phase_seen = 0;
  uint16_t variable_phase_seen = 0;
  std::array<uint64_t, kNumPe> factor_exit_cycle{};
  std::array<uint64_t, kNumPe> variable_exit_cycle{};
  uint64_t mixed_phase_cycles = 0;
  std::map<std::pair<int, uint32_t>, unsigned> completion_counts;
  const unsigned expected_messages = count_expected_messages(nodes);
  unsigned last_progress_messages = 0;
  int stagnant_checkpoints = 0;
  bool compute_complete_seen = false;
  uint64_t compute_complete_cycle = 0;
  for (int cycle = 0; cycle < max_cycles; ++cycle) {
    tick(dut);
    fetch_req_cycles += popcount16(uint16_t(dut->tx_fetch_req_active_o));
    fetch_resp_cycles += popcount16(uint16_t(dut->tx_fetch_resp_active_o));
    sample_perf(perf, dut, pes);
    if (region == 1) {
      constexpr std::array<unsigned, kNumPe> watched_node = {
          0, 0, 0, 0, 0, 694, 0, 0, 573, 0, 694, 0, 0, 0, 575, 0};
      for (int pe = 0; pe < kNumPe; ++pe) {
        if (watched_node[pe] == 0) continue;
        const auto* model = pes[pe];
        const unsigned control_node =
            model->__PVT__u_control_subsystem__DOT__cmd_node_id_r;
        const unsigned wrapper_node =
            model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__done_node_id_r
            & 0x7ffu;
        const unsigned reset_node = model->__PVT__comp_done_node_id;
        const bool command = model->__PVT__u_control_subsystem__DOT__cmd_fire_w
                          && control_node == watched_node[pe];
        const bool push = model->__PVT__u_compute_subsystem__DOT__done_q_push_w
                       && wrapper_node == watched_node[pe];
        const bool reset = model->__PVT__comp_done_valid
                        && reset_node == watched_node[pe];
        if (command || push || reset) {
          std::printf("completion_trace region_cycle=%d pe=%d target=%u event={cmd=%u push=%u "
                      "reset=%u} ids={control=%u wrapper=%u reset=%u} q={count=%u "
                      "committed=%u head=%u tail=%u}\n",
                      cycle + 1, pe, watched_node[pe], unsigned(command),
                      unsigned(push), unsigned(reset), control_node, wrapper_node,
                      reset_node,
                      unsigned(model->__PVT__u_compute_subsystem__DOT__done_q_count_r),
                      unsigned(model->__PVT__u_compute_subsystem__DOT__done_q_committed_count_r),
                      unsigned(model->__PVT__u_compute_subsystem__DOT__done_q_head_r),
                      unsigned(model->__PVT__u_compute_subsystem__DOT__done_q_tail_r));
        }
      }
    }
    constexpr std::array<unsigned, kNumPe> drop_watch_node = {
        0, 0, 0, 0, 629, 0, 0, 0, 0, 0, 641, 0, 618, 0, 0, 0};
    for (int pe = 0; pe < kNumPe; ++pe) {
      const unsigned target = drop_watch_node[pe];
      if (target == 0) continue;
      const auto* model = pes[pe];
      const auto& compute = model->__PVT__u_compute_subsystem__DOT__ba_cmd_r;
      const unsigned ba_node = unsigned(compute.__PVT__node_id) & 0x7ffu;
      const unsigned control_node =
          model->__PVT__u_control_subsystem__DOT__cmd_node_id_r & 0x7ffu;
      const unsigned core_node = unsigned(
          model->__PVT__u_compute_subsystem__DOT__ba_core_cmd_r.__PVT__node_id) & 0x7ffu;
      const unsigned wrapper_node =
          model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__done_node_id_r
          & 0x7ffu;
      const unsigned queue_nodes =
          model->__PVT__u_compute_subsystem__DOT__done_q_node_id_r;
      const unsigned queue_node0 = queue_nodes & 0x7ffu;
      const unsigned queue_node1 = (queue_nodes >> 11) & 0x7ffu;
      const bool desc_fire = model->__PVT__u_compute_subsystem__DOT__wse_desc_valid
                          && model->__PVT__u_compute_subsystem__DOT__wse_desc_ready;
      const bool wse_done = model->__PVT__u_compute_subsystem__DOT__wse_done_valid;
      const bool queue_push = model->__PVT__u_compute_subsystem__DOT__done_q_push_w;
      const bool queue_commit = model->__PVT__u_compute_subsystem__DOT__done_q_commit_w;
      const bool external_done = model->__PVT__comp_done_valid;
      const bool control_fire = model->__PVT__u_control_subsystem__DOT__cmd_fire_w
                             && control_node == target;
      const bool ba_accept = model->__PVT__u_compute_subsystem__DOT__ba_cmd_accept
                          && control_node == target;
      const bool bank_load = model->__PVT__u_compute_subsystem__DOT__ba_core_bank_load
                          && ba_node == target;
      const bool wrapper_fire = model->__PVT__u_compute_subsystem__DOT__wrapper_cmd_valid
                             && model->__PVT__u_compute_subsystem__DOT__wrapper_cmd_ready
                             && core_node == target;
      const bool wb_fire = model->__PVT__u_compute_subsystem__DOT__wrapper_wb_valid
                        && model->__PVT__u_compute_subsystem__DOT__wrapper_wb_ready
                        && wrapper_node == target;
      const bool target_owned = ba_node == target || wrapper_node == target
                             || queue_node0 == target || queue_node1 == target;
      if (control_fire || ba_accept || bank_load || wrapper_fire || wb_fire
          || (target_owned && (desc_fire || wse_done || queue_push || queue_commit
                               || external_done))) {
        std::printf("drop_trace region=%d cycle=%d pe=%d target=%u "
                    "nodes={control=%u ba=%u core=%u wrapper=%u} "
                    "states={ba=%u core=%u prefetched=%u} "
                    "events={control=%u accept=%u bank=%u wrapper=%u wb=%u desc=%u "
                    "wse_done=%u owner=%u drop_push=%u q_push=%u q_commit=%u external=%u} "
                    "q={count=%u committed=%u "
                    "head=%u tail=%u nodes=%u,%u}\n",
                    region, cycle + 1, pe, target,
                    control_node, ba_node, core_node, wrapper_node,
                    unsigned(model->__PVT__u_compute_subsystem__DOT__ba_state_r),
                    unsigned(model->__PVT__u_compute_subsystem__DOT__ba_core_state_r),
                    unsigned(model->__PVT__u_compute_subsystem__DOT__ba_core_prefetched_r),
                    unsigned(control_fire), unsigned(ba_accept), unsigned(bank_load),
                    unsigned(wrapper_fire), unsigned(wb_fire), unsigned(desc_fire),
                    unsigned(wse_done),
                    unsigned(model->__PVT__u_compute_subsystem__DOT__wse_completion_write_r),
                    unsigned(model->__PVT__u_compute_subsystem__DOT__ba_drop_done_push_w),
                    unsigned(queue_push), unsigned(queue_commit), unsigned(external_done),
                    unsigned(model->__PVT__u_compute_subsystem__DOT__done_q_count_r),
                    unsigned(model->__PVT__u_compute_subsystem__DOT__done_q_committed_count_r),
                    unsigned(model->__PVT__u_compute_subsystem__DOT__done_q_head_r),
                    unsigned(model->__PVT__u_compute_subsystem__DOT__done_q_tail_r),
                    queue_node0, queue_node1);
      }
    }
    for (int pe = 0; pe < kNumPe; ++pe) {
      const uint32_t retired =
          pes[pe]->__PVT__u_completed_node_walker__DOT__active_r;
      const bool retired_is_factor = ((retired >> 8) & 1u) != 0u;
      if (pes[pe]->__PVT__u_completed_node_walker__DOT__drain_done_r &&
          !retired_is_factor) {
        const uint32_t retired_node = (retired >> 9) & 0x7ffu;
        ++completion_counts[{pe, retired_node}];
      }
    }
    factor_phase_seen |= uint16_t(dut->region_factor_done_o);
    variable_phase_seen |= uint16_t(dut->region_variable_done_o);
    uint16_t factor_phase_mask = 0;
    for (int pe = 0; pe < kNumPe; ++pe) {
      const bool factor_phase =
          pes[pe]->__PVT__u_control_subsystem__DOT__u_phase_controller__DOT__phase_factor_r;
      factor_phase_mask |= uint16_t(factor_phase) << pe;
      if (factor_exit_cycle[pe] == 0 && ((dut->region_factor_done_o >> pe) & 1u))
        factor_exit_cycle[pe] = uint64_t(cycle) + 1u;
      if (variable_exit_cycle[pe] == 0 && ((dut->region_variable_done_o >> pe) & 1u))
        variable_exit_cycle[pe] = uint64_t(cycle) + 1u;
    }
    if (factor_phase_mask != 0u && factor_phase_mask != 0xffffu)
      ++mixed_phase_cycles;
    if ((cycle + 1) % 10000 == 0) {
      const unsigned completed_messages = count_completed_messages(nodes);
      std::printf("region=%d progress cycles=%d active=0x%04x completed_messages=%u "
                  "fetch_req_mask=0x%04x fetch_resp_mask=0x%04x "
                  "remote_req=%llu remote_resp=%llu\n",
                  region, cycle + 1, unsigned(dut->region_active_o), completed_messages,
                  unsigned(dut->tx_fetch_req_active_o),
                  unsigned(dut->tx_fetch_resp_active_o),
                  static_cast<unsigned long long>(fetch_req_cycles),
                  static_cast<unsigned long long>(fetch_resp_cycles));
      std::fflush(stdout);
      if (cycle + 1 == 150000) {
        for (int pe = 0; pe < kNumPe; ++pe) {
          const auto* model = pes[pe];
          const unsigned cmd_ctx = model->__PVT__u_control_subsystem__DOT__cmd_ctx_idx_r;
          const unsigned ctx_local_count = packed_field(
              model->__PVT__u_control_subsystem__DOT__ctx_local_count_r, cmd_ctx, 11);
          const unsigned ctx_remote_count = packed_field(
              model->__PVT__u_control_subsystem__DOT__ctx_remote_count_r, cmd_ctx, 11);
          const auto fetch_inflight =
              model->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__inflight_valid_r;
          const auto fetch_ctx_valid =
              model->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__ctx_valid_r;
          const auto response_txn_valid =
              model->__PVT__u_fetch_subsystem__DOT__u_response_collector__DOT__txn_valid_r;
          const auto response_done_pending =
              model->__PVT__u_fetch_subsystem__DOT__u_response_collector__DOT__done_pending_r;
          const auto& core_cmd =
              model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__cmd_r;
          std::printf("stream_stall pe=%d ctrl={cmd_valid=%u node=%u degree=%u active=%u "
                      "descriptors=%u pending=%u remote_accept={active=%llu unmatched=%llu budget=%llu "
                      "node128_active=%llu node128_unmatched=%llu} ctx={idx=%u valid=%u "
                      "scan_done=%u local=%u remote=%u lr_state=%u lr_ctx=%u}} "
                      "core={state=%u node=%u degree=%u "
                      "bop_state=%u msg_in=%u msg_out=%u}\n",
                      pe,
                      unsigned(model->__PVT__u_control_subsystem__DOT__cmd_valid_r),
                      unsigned(model->__PVT__u_control_subsystem__DOT__cmd_node_id_r),
                      unsigned(model->__PVT__u_control_subsystem__DOT__cmd_adj_count_r),
                      unsigned(model->__PVT__u_control_subsystem__DOT__stream_cmd_active_r),
                      unsigned(model->__PVT__u_control_subsystem__DOT__stream_descriptor_count_r),
                      unsigned(model->__PVT__u_control_subsystem__DOT__stream_msg_valid_r),
                      static_cast<unsigned long long>(perf.remote_message_active_accepts[pe]),
                      static_cast<unsigned long long>(perf.remote_message_unmatched_accepts[pe]),
                      static_cast<unsigned long long>(perf.remote_message_budget_accepts[pe]),
                      static_cast<unsigned long long>(perf.remote_node128_active_accepts[pe]),
                      static_cast<unsigned long long>(perf.remote_node128_unmatched_accepts[pe]),
                      cmd_ctx,
                      unsigned((model->__PVT__u_control_subsystem__DOT__ctx_valid_r >> cmd_ctx) & 1u),
                      unsigned((model->__PVT__u_control_subsystem__DOT__ctx_scan_done_r >> cmd_ctx) & 1u),
                      ctx_local_count, ctx_remote_count,
                      unsigned(model->__PVT__u_control_subsystem__DOT__lr_state_r),
                      unsigned(model->__PVT__u_control_subsystem__DOT__lr_ctx_idx_r),
                      unsigned(model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__state_r),
                      unsigned(core_cmd.__PVT__node_id), unsigned(core_cmd.__PVT__degree),
                      unsigned(model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_bop__DOT__state_r),
                      unsigned(model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_bop__DOT__msg_in_cnt_r),
                      unsigned(model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__u_bop__DOT__msg_out_cnt_r));
          std::printf("  fetch={fifo=%u inflight_count=%u inflight_bits=%u pending=%u "
                      "reserve=%u reserved=%u complete_buf=%u remote_msg=%u next_txn=%u "
                      "ctx_valid=0x%02x ctx_done=0x%02x ctx_pending=[",
                      unsigned(model->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__fifo_count_r),
                      unsigned(model->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__in_flight_count_r),
                      unsigned(__builtin_popcountll(fetch_inflight)),
                      unsigned(model->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__fetch_pending_r),
                      unsigned(model->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__fetch_reserve_valid_r),
                      unsigned(model->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__fetch_reserved_r),
                      unsigned(model->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__complete_buf_valid_r),
                      unsigned(model->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__remote_message_count_r != 0),
                      unsigned(model->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__next_txn_id_r),
                      unsigned(fetch_ctx_valid),
                      unsigned(model->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__ctx_adj_done_r));
          for (int i = 0; i < 8; ++i) {
            std::printf("%s%u", i == 0 ? "" : ",",
                        unsigned((model->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__ctx_pending_r
                                  >> (i * 7)) & 0x7fu));
          }
          std::printf("]} response={txn_valid=%u done_pending=%u beat_fifo=%u pull_state=%u}\n",
                      unsigned(__builtin_popcountll(response_txn_valid)),
                      unsigned(__builtin_popcountll(response_done_pending)),
                      unsigned(model->__PVT__u_fetch_subsystem__DOT__u_response_collector__DOT__beat_fifo_count_r),
                      unsigned(model->__PVT__u_fetch_subsystem__DOT__u_pull_client__DOT__state_r));
          std::printf("  control_ctx masks={valid=0x%02x meta=0x%02x scan=0x%02x "
                      "compute=0x%02x remote=0x%02x stream=0x%02x} slots=",
                      unsigned(model->__PVT__u_control_subsystem__DOT__ctx_valid_r),
                      unsigned(model->__PVT__u_control_subsystem__DOT__ctx_meta_done_r),
                      unsigned(model->__PVT__u_control_subsystem__DOT__ctx_scan_done_r),
                      unsigned(model->__PVT__u_control_subsystem__DOT__ctx_in_compute_r),
                      unsigned(model->__PVT__u_control_subsystem__DOT__ctx_has_remote_r),
                      unsigned(model->__PVT__u_control_subsystem__DOT__ctx_stream_messages_r));
          for (int i = 0; i < kCtxDepth; ++i) {
            if (((model->__PVT__u_control_subsystem__DOT__ctx_valid_r >> i) & 1u) == 0u)
              continue;
            const unsigned node = packed_field(
                model->__PVT__u_control_subsystem__DOT__ctx_node_id_r, i, 11);
            const unsigned adjacent = packed_field(
                model->__PVT__u_control_subsystem__DOT__ctx_adj_count_r, i, 11);
            const unsigned local = packed_field(
                model->__PVT__u_control_subsystem__DOT__ctx_local_count_r, i, 11);
            const unsigned local_base = packed_field(
                model->__PVT__u_control_subsystem__DOT__ctx_local_base_count_r, i, 11);
            const unsigned remote = packed_field(
                model->__PVT__u_control_subsystem__DOT__ctx_remote_count_r, i, 11);
            const unsigned remote_base = packed_field(
                model->__PVT__u_control_subsystem__DOT__ctx_remote_base_count_r, i, 11);
            const bool node_ready =
                (model->__PVT__u_fetch_subsystem__DOT__u_scoreboard__DOT__node_ready_r[node >> 5]
                 >> (node & 31u)) & 1u;
            const auto completion_it = completion_counts.find({pe, node});
            const unsigned completions = completion_it == completion_counts.end()
                                             ? 0u
                                             : completion_it->second;
            std::printf("%s%d:n%u/a%u/l%u:%u/r%u:%u/nr%u/c%u",
                        i == 0 ? "" : ",", i, node, adjacent, local_base, local,
                        remote_base, remote, unsigned(node_ready), completions);
          }
          std::printf("\n");
          const unsigned done_nodes =
              model->__PVT__u_compute_subsystem__DOT__done_q_node_id_r;
          std::printf("  completion compute={ba=%u core=%u q_count=%u committed=%u "
                      "head=%u tail=%u nodes=%u,%u wb=%u wse={active=%u done=%u "
                      "desc=%u wb_state=%u}} walker={state=%u count=%u head=%u tail=%u}\n",
                      unsigned(model->__PVT__u_compute_subsystem__DOT__ba_state_r),
                      unsigned(model->__PVT__u_compute_subsystem__DOT__ba_core_state_r),
                      unsigned(model->__PVT__u_compute_subsystem__DOT__done_q_count_r),
                      unsigned(model->__PVT__u_compute_subsystem__DOT__done_q_committed_count_r),
                      unsigned(model->__PVT__u_compute_subsystem__DOT__done_q_head_r),
                      unsigned(model->__PVT__u_compute_subsystem__DOT__done_q_tail_r),
                      done_nodes & 0x7ffu, (done_nodes >> 11) & 0x7ffu,
                      unsigned(model->__PVT__u_compute_subsystem__DOT__wrapper_wb_valid),
                      unsigned(model->__PVT__u_compute_subsystem__DOT__u_wse__DOT__active_r),
                      unsigned(model->__PVT__u_compute_subsystem__DOT__wse_done_valid),
                      unsigned(model->__PVT__u_compute_subsystem__DOT__wse_desc_valid),
                      unsigned(model->__PVT__u_compute_subsystem__DOT__u_wb_adapter__DOT__state_r),
                      unsigned(model->__PVT__u_completed_node_walker__DOT__state_r),
                      unsigned(model->__PVT__u_completed_node_walker__DOT__count_r),
                      unsigned(model->__PVT__u_completed_node_walker__DOT__head_r),
                      unsigned(model->__PVT__u_completed_node_walker__DOT__tail_r));
        }
      }
      stagnant_checkpoints = completed_messages == last_progress_messages
                           ? stagnant_checkpoints + 1 : 0;
      last_progress_messages = completed_messages;
      // The directed-factor message count stops changing once the factor
      // phase is complete; variable-phase work must not be mistaken for a
      // NoC deadlock merely because it does not write factor records.
      // Robust BA writeback may deliberately publish a neutral all-zero
      // message. Nonzero payload is therefore useful progress telemetry, not
      // a completion proof; the hardware factor-phase indication is decisive.
      if (cycle >= 30000 && factor_phase_seen == 0u && completed_messages < expected_messages
          && stagnant_checkpoints >= 2) {
        std::printf("FAIL: region=%d stalled for 20000 cycles\n", region);
        print_completed_messages_by_pe(nodes);
        print_stalled_tx_debug(dut);
        return false;
      }
    }
    if (!compute_complete_seen && dut->region_done_o == 0xffffu
        && dut->region_quiescent_o == 0xffffu) {
      unsigned completed_messages = 0;
      if (!check_factor_records(region, nodes, completed_messages)) return false;
      if (perf.ba_core_responses == 0 || perf.ba_core_failures != 0
          || perf.ba_core_stream_errors != 0 || perf.variable_responses == 0
          || perf.variable_failures != 0 || perf.variable_stream_errors != 0
          || perf.variable_degree_mismatches != 0) {
        std::printf("FAIL: region=%d invalid compute completion BA={responses=%llu failures=%llu "
                    "stream_errors=%llu} variable={responses=%llu failures=%llu "
                    "stream_errors=%llu degree_mismatches=%llu}\n",
                    region,
                    static_cast<unsigned long long>(perf.ba_core_responses),
                    static_cast<unsigned long long>(perf.ba_core_failures),
                    static_cast<unsigned long long>(perf.ba_core_stream_errors),
                    static_cast<unsigned long long>(perf.variable_responses),
                    static_cast<unsigned long long>(perf.variable_failures),
                    static_cast<unsigned long long>(perf.variable_stream_errors),
                    static_cast<unsigned long long>(perf.variable_degree_mismatches));
        print_perf(perf);
        return false;
      }
      if (factor_phase_seen != 0xffffu || variable_phase_seen != 0xffffu) {
        std::printf("FAIL: region=%d missing phase completion factor=0x%04x variable=0x%04x\n", region,
                    unsigned(factor_phase_seen), unsigned(variable_phase_seen));
        return false;
      }
      const auto print_phase_cycles = [](const char* label,
                                         const std::array<uint64_t, kNumPe>& cycles) {
        std::printf("region phase_timing %s=[", label);
        for (int pe = 0; pe < kNumPe; ++pe)
          std::printf("%s%llu", pe == 0 ? "" : ",",
                      static_cast<unsigned long long>(cycles[pe]));
        std::printf("]\n");
      };
      print_phase_cycles("factor_exit", factor_exit_cycle);
      print_phase_cycles("variable_exit", variable_exit_cycle);
      std::printf("region phase_timing mixed_phase_cycles=%llu\n",
                  static_cast<unsigned long long>(mixed_phase_cycles));
      if (fetch_req_cycles == 0 || fetch_resp_cycles == 0) {
        std::printf("FAIL: region=%d missing physical remote fetch activity req=%llu resp=%llu\n", region,
                    static_cast<unsigned long long>(fetch_req_cycles),
                    static_cast<unsigned long long>(fetch_resp_cycles));
        return false;
      }
      capture_persistent_state(nodes, completed_state);
      unsigned repeated_variables = 0;
      unsigned maximum_completions = 0;
      for (const auto& [key, count] : completion_counts) {
        (void)key;
        repeated_variables += count > 1u;
        maximum_completions = std::max(maximum_completions, count);
      }
      std::printf("region=%d variable_completion_repeats=%u max_completions=%u\n",
                  region, repeated_variables, maximum_completions);
      compute_complete_seen = true;
      compute_complete_cycle = uint64_t(cycle) + 1u;
    }
    if (compute_complete_seen && dut->transition_busy_o == 0u) {
      if (dut->transition_error_o != 0u) {
        std::printf("FAIL: region=%d transition error=0x%x\n", region,
                    unsigned(dut->transition_error_o));
        return false;
      }
      bool counts_match = true;
      const uint64_t configured = dut->transition_configured_count_o;
      const uint64_t completed = dut->transition_completed_count_o;
      for (int tile = 0; tile < kNumDmaTile; ++tile) {
        counts_match &= ((configured >> (tile * 16)) & 0xffffu)
                     == ((completed >> (tile * 16)) & 0xffffu);
      }
      if (!counts_match) continue;
      const uint64_t total_cycle = uint64_t(cycle) + 1u;
      std::printf("region=%d PASS compute_cycles=%llu transition_tail=%llu total_cycles=%llu "
                  "remote_req=%llu remote_resp=%llu\n",
                  region, static_cast<unsigned long long>(compute_complete_cycle),
                  static_cast<unsigned long long>(total_cycle - compute_complete_cycle),
                  static_cast<unsigned long long>(total_cycle),
                  static_cast<unsigned long long>(fetch_req_cycles),
                  static_cast<unsigned long long>(fetch_resp_cycles));
      elapsed_cycles = total_cycle;
      print_perf(perf);
      return true;
    }
  }
  const unsigned completed_messages = count_completed_messages(nodes);
  std::printf("FAIL: region=%d timeout cycles=%d done=0x%04x quiescent=0x%04x active=0x%04x "
              "factor_phase_seen=0x%04x variable_phase_seen=0x%04x completed_messages=%u remote_req=%llu remote_resp=%llu\n",
              region, max_cycles, unsigned(dut->region_done_o), unsigned(dut->region_quiescent_o),
              unsigned(dut->region_active_o), unsigned(factor_phase_seen), unsigned(variable_phase_seen), completed_messages,
              static_cast<unsigned long long>(fetch_req_cycles),
              static_cast<unsigned long long>(fetch_resp_cycles));
  print_completed_messages_by_pe(nodes);
  print_stalled_tx_debug(dut);
  for (int pe = 0; pe < kNumPe; ++pe) {
    if (((dut->region_quiescent_o >> pe) & 1u) == 0) {
      print_pe_control_debug(dut, pe);
    }
  }
  print_perf(perf);
  return false;
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  const char* initial_slice = std::getenv("NOCBP_BA_INITIAL_SLICE_ONLY");
  const char* target_dwells_env = std::getenv("NOCBP_BA_TARGET_DWELLS");
  const char* target_run_env = std::getenv("NOCBP_BA_TARGET_RUN");
  const bool initial_slice_only = initial_slice != nullptr && std::strcmp(initial_slice, "1") == 0;
  const bool target_run = target_run_env != nullptr && std::strcmp(target_run_env, "1") == 0;
  const bool persistent_run = target_run ||
      (target_dwells_env != nullptr && std::atoi(target_dwells_env) > 0);
  if (!initial_slice_only && !persistent_run) {
    std::printf("ba_mesh_4x4_region: REFUSED: select NOCBP_BA_INITIAL_SLICE_ONLY=1 or "
                "NOCBP_BA_TARGET_DWELLS=<positive count> or NOCBP_BA_TARGET_RUN=1; "
                "performance is invalid without persistent cross-Region state\n");
    return 2;
  }
  for (auto& pe_banks : g_spm) {
    for (auto& bank : pe_banks) bank.assign(kBankWords, 0u);
  }

  const char* image_dir = std::getenv("NOCBP_BA_IMAGE_DIR");
  if (image_dir == nullptr || image_dir[0] == '\0') {
    std::printf("ba_mesh_4x4_region: SKIP (NOCBP_BA_IMAGE_DIR unset)\n");
    return 0;
  }
  if (use_dma_ramulator()) {
    const char* config = std::getenv("NOCBP_RAMULATOR_CONFIG");
    if (config == nullptr || config[0] == '\0') {
      config = "../basejump_stl/imports/ramulator/configs/DDR4-config.cfg";
    }
    const int cpu_ticks = positive_env_or("NOCBP_RAMULATOR_CPU_TICKS", 1);
    const int dram_ticks = positive_env_or("NOCBP_RAMULATOR_DRAM_TICKS", 1);
    for (auto& ramulator : g_dma_ramulator) {
      ramulator = std::make_unique<RamulatorAxiReadBfm>(
          config, &g_dma_dram, cpu_ticks, dram_ticks);
    }
    std::printf("BA DMA Ramulator enabled config=%s CPU:DRAM ticks=%d:%d controllers=%d\n",
                config, cpu_ticks, dram_ticks, kNumDmaTile);
  }
  StateLocations state_locations;
  if (use_dma_ramulator() && !stage_region_images_in_dram(image_dir, state_locations)) {
    return 2;
  }
  BaDataset dataset;
  if (target_run) {
    const char* dataset_path = std::getenv("NOCBP_BA_DATASET");
    if (dataset_path == nullptr || dataset_path[0] == '\0' ||
        !load_ba_dataset(dataset_path, dataset)) {
      std::printf("FAIL: NOCBP_BA_TARGET_RUN requires a valid NOCBP_BA_DATASET\n");
      return 2;
    }
  }
  int region_first = 0;
  const int active_region_count = std::max(
      1, std::min(int(kRegionCount),
                  positive_env_or("NOCBP_BA_REGION_COUNT", int(kRegionCount))));
  int region_count = target_run
                                ? ((target_dwells_env != nullptr &&
                                    std::atoi(target_dwells_env) > 0)
                                   ? std::atoi(target_dwells_env)
                                   : std::numeric_limits<int>::max())
                                : persistent_run
                                ? std::max(1, std::atoi(target_dwells_env)) : 3;
  if (!persistent_run) {
    if (const char* value = std::getenv("NOCBP_BA_REGION_FIRST")) {
      region_first = std::max(0, std::min(active_region_count - 1, std::atoi(value)));
    }
    region_count = active_region_count - region_first;
    if (const char* value = std::getenv("NOCBP_BA_REGION_COUNT")) {
      region_count = std::max(
          1, std::min(active_region_count - region_first, std::atoi(value)));
    }
  }

  auto* dut = new Vba_mesh_4x4_region_top;
  bool passed = true;
  bool converged = false;
  PersistentState persistent_state;
  if (target_run) {
    // ARE is defined over the full graph. Seed variables that have not yet
    // appeared in the Region sequence with their image initial state.
    for (int region = 0; region < active_region_count; ++region) {
      std::array<NodeLists, kNumPe> initial_nodes;
      if (!load_region_images(image_dir, region, initial_nodes)) {
        std::printf("FAIL: cannot seed target ARE state from region=%d images\n", region);
        delete dut;
        return 2;
      }
      capture_persistent_state(initial_nodes, persistent_state);
    }
    std::printf("target initial ARE=%.9f\n", ba_are(persistent_state, dataset));
  }
  StateLocations planned_locations;
  for (int dwell = 0; dwell < region_count; ++dwell) {
    if (target_run && (g_time / 2) >= kTargetMaxCycles) {
      std::printf("FAIL: target max_cycles=%llu reached without ARE convergence\n",
                  static_cast<unsigned long long>(kTargetMaxCycles));
      passed = false;
      break;
    }
    const int region = persistent_run ? dwell % active_region_count
                                      : region_first + dwell;
    const int epoch = persistent_run ? dwell : 0;
    const bool reset_relinearization = persistent_run && (epoch == 3 || epoch == 8);
    if (reset_relinearization) {
      reset_relinearization_counters(persistent_state);
    }
    g_last_dma_load_cycles = 0;
    g_last_dma_store_cycles = 0;
    std::array<NodeLists, kNumPe> nodes;
    if (!use_dma_ramulator() || dwell == 0) {
      reset_with_images(dut, image_dir, region, nodes);
      if (!use_dma_ramulator() && persistent_run && dwell > 0) {
        restore_persistent_state(nodes, persistent_state);
      }
    } else {
      reset_control_preserve_spm(dut);
      if (!load_region_node_schedule(image_dir, region, nodes)) {
        passed = false;
        break;
      }
    }
    if (reset_relinearization && use_dma_ramulator()) {
      synchronize_relinearization_reset(state_locations, nodes);
    }
    unsigned factor_count = 0;
    unsigned variable_count = 0;
    for (const auto& pe_nodes : nodes) {
      factor_count += unsigned(pe_nodes.factors.size());
      variable_count += unsigned(pe_nodes.variables.size());
    }
    if (factor_count == 0 || variable_count == 0) {
      std::printf("FAIL: region=%d has no schedulable BA nodes factor=%u variable=%u\n",
                  region, factor_count, variable_count);
      passed = false;
      break;
    }
    std::printf("epoch=%d region=%d preload factor_nodes=%u variable_nodes=%u persistent=%u\n",
                epoch, region, factor_count, variable_count, unsigned(persistent_run));
    uint64_t region_cycles = 0;
    if (use_dma_ramulator()) {
      const int next_region = (region + 1) % active_region_count;
      std::array<NodeLists, kNumPe> next_nodes;
      DmaRanges current_ranges;
      DmaRanges next_ranges;
      if (!load_region_node_schedule(image_dir, next_region, next_nodes) ||
          !load_region_dma_sections(image_dir, region, current_ranges) ||
          !load_region_dma_sections(image_dir, next_region, next_ranges) ||
          !program_region_transition(dut, region, next_region, nodes, next_nodes,
                                     current_ranges, next_ranges, state_locations,
                                     planned_locations)) {
        passed = false;
        break;
      }
    }
    PersistentState starting_state;
    capture_persistent_state(nodes, starting_state);
    PersistentState completed_state = persistent_state;
    if (!run_region(dut, region, nodes, region_cycles, completed_state)) {
      passed = false;
      break;
    }
    if (use_dma_ramulator()) {
      if (!verify_transition_stores(region, nodes, completed_state)) {
        passed = false;
        break;
      }
      state_locations = planned_locations;
      std::printf("region=%d RTL automatic store and next-Region preload check PASS\n", region);
      const uint64_t timed_total = g_last_dma_load_cycles + region_cycles;
      std::printf("region=%d DRAM-timed breakdown preload=%llu compute_plus_overlapped_store=%llu "
                  "total=%llu\n",
                  region,
                  static_cast<unsigned long long>(g_last_dma_load_cycles),
                  static_cast<unsigned long long>(region_cycles),
                  static_cast<unsigned long long>(timed_total));
    }
    if (persistent_run) {
      print_variable_delta(nodes, starting_state, completed_state, region);
      persistent_state = std::move(completed_state);
      if (target_run) {
        const double are = ba_are(persistent_state, dataset);
        std::printf("target step=%d region=%d cycles=%llu ARE=%.9f\n",
                    dwell, region, static_cast<unsigned long long>(g_time / 2), are);
        if (region == active_region_count - 1) {
          std::printf("target sweep=%d cycles=%llu ARE=%.9f threshold=%.9f\n",
                      dwell / active_region_count,
                      static_cast<unsigned long long>(g_time / 2), are, kTargetAre);
          if (std::isfinite(are) && are <= kTargetAre) {
            converged = true;
            break;
          }
        }
      }
    }
  }
  if (target_run && !converged) passed = false;
  dut->final();
  delete dut;
  if (passed) {
    std::printf("ba_mesh_4x4_region: PASS first_region=%d dwells=%s persistent=%u converged=%u\n",
                region_first, target_run ? "until-ARE" : std::to_string(region_count).c_str(),
                unsigned(persistent_run), unsigned(converged));
  }
  return passed ? 0 : 1;
}
