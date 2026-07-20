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
constexpr uint32_t kNumCameras = 20;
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
  std::array<uint64_t, 15> ba_state{};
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
};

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
  for (int pe = 0; pe < kNumPe; ++pe) {
    const auto* model = pes[pe];
    const unsigned ba_state = model->__PVT__u_compute_subsystem__DOT__ba_state_r;
    const unsigned core_state =
        model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__u_core__DOT__state_r;
    const bool core_active = model->__PVT__u_compute_subsystem__DOT__u_compute_unit_wrapper__DOT__active_r;
    const bool fetch_active = ((dut->tx_fetch_req_active_o >> pe) & 1u) ||
                              ((dut->tx_fetch_resp_active_o >> pe) & 1u);
    const bool scheduler_active = model->__PVT__u_control_subsystem__DOT__scheduler_has_any_pending ||
                                  model->__PVT__u_control_subsystem__DOT__context_any_valid;
    const bool done = (dut->region_done_o >> pe) & 1u;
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
      if (core_failed) {
        const auto& cmd = model->__PVT__u_compute_subsystem__DOT__ba_core_cmd_r;
        const auto& ldlt = *model;
        std::printf("ba_core_failure pe=%d op_id=%u op=%u dim_i=%u dim_o=%u direction=%u "
                    "regularize=%u diag_lambda=0x%08x pivot_eps=0x%08x "
                    "min_pivot=0x%08x nan_guard=%u\n",
                    pe, unsigned(cmd.op_id), unsigned(cmd.op), unsigned(cmd.dim_i),
                    unsigned(cmd.dim_o), unsigned(cmd.direction), unsigned(cmd.regularize_en),
                    unsigned(cmd.diag_lambda), unsigned(cmd.pivot_eps),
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
        remote_data_wait |= meta_done && scan_done && !streaming && local_done
                         && has_remote && remote_bases_done && !node_ready;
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
  }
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
  if (cameras != kNumCameras || landmarks != 1216u || observations != 3917u ||
      values.size() < cursor + 4u + 4u * observations) {
    std::printf("FAIL: BA dataset shape mismatch cameras=%u landmarks=%u observations=%u\n",
                cameras, landmarks, observations);
    return false;
  }
  for (double& intrinsic : dataset.intrinsics) intrinsic = values[cursor++];
  dataset.observations.clear();
  dataset.observations.reserve(observations);
  for (uint32_t i = 0; i < observations; ++i) {
    const uint32_t camera = uint32_t(values[cursor++]);
    const uint32_t landmark = uint32_t(values[cursor++]);
    const double u = values[cursor++];
    const double v = values[cursor++];
    if (camera >= cameras || landmark >= landmarks) return false;
    dataset.observations.push_back({camera, kNumCameras + landmark, u, v});
  }
  return true;
}

double ba_are(const PersistentState& state, const BaDataset& dataset) {
  double error_sum = 0.0;
  for (const auto& observation : dataset.observations) {
    const auto camera = state.variables.find(observation.camera_id);
    const auto landmark = state.variables.find(observation.landmark_id);
    if (camera == state.variables.end() || landmark == state.variables.end() ||
        camera->second.size() != kCameraStateWords ||
        landmark->second.size() != kLandmarkStateWords) {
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
    if (!std::isfinite(z) || z == 0.0) return std::numeric_limits<double>::infinity();
    const double pred_u = dataset.intrinsics[0] * x / z + dataset.intrinsics[2];
    const double pred_v = dataset.intrinsics[1] * y / z + dataset.intrinsics[3];
    error_sum += std::hypot(observation.u - pred_u, observation.v - pred_v);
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
           global_id < kNumCameras ? kCameraStateWords : kLandmarkStateWords});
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
      if (!push_transition_desc(dut, tile, true, 3, 0, 0, false,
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
          || perf.ba_core_stream_errors != 0) {
        std::printf("FAIL: region=%d invalid BA core completion responses=%llu failures=%llu stream_errors=%llu\n",
                    region,
                    static_cast<unsigned long long>(perf.ba_core_responses),
                    static_cast<unsigned long long>(perf.ba_core_failures),
                    static_cast<unsigned long long>(perf.ba_core_stream_errors));
        print_perf(perf);
        return false;
      }
      if (factor_phase_seen != 0xffffu || variable_phase_seen != 0xffffu) {
        std::printf("FAIL: region=%d missing phase completion factor=0x%04x variable=0x%04x\n", region,
                    unsigned(factor_phase_seen), unsigned(variable_phase_seen));
        return false;
      }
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
  int region_count = target_run ? std::numeric_limits<int>::max()
                                : persistent_run
                                ? std::max(1, std::atoi(target_dwells_env)) : 3;
  if (!persistent_run) {
    if (const char* value = std::getenv("NOCBP_BA_REGION_FIRST")) {
      region_first = std::max(0, std::min(2, std::atoi(value)));
    }
    region_count = 3 - region_first;
    if (const char* value = std::getenv("NOCBP_BA_REGION_COUNT")) {
      region_count = std::max(1, std::min(3 - region_first, std::atoi(value)));
    }
  }

  auto* dut = new Vba_mesh_4x4_region_top;
  bool passed = true;
  bool converged = false;
  PersistentState persistent_state;
  StateLocations planned_locations;
  for (int dwell = 0; dwell < region_count; ++dwell) {
    if (target_run && (g_time / 2) >= kTargetMaxCycles) {
      std::printf("FAIL: target max_cycles=%llu reached without ARE convergence\n",
                  static_cast<unsigned long long>(kTargetMaxCycles));
      passed = false;
      break;
    }
    const int region = persistent_run ? dwell % 3 : region_first + dwell;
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
      const int next_region = (region + 1) % int(kRegionCount);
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
      persistent_state = std::move(completed_state);
      if (target_run && region == 2) {
        const double are = ba_are(persistent_state, dataset);
        std::printf("target sweep=%d cycles=%llu ARE=%.9f threshold=%.9f\n",
                    dwell / 3, static_cast<unsigned long long>(g_time / 2), are, kTargetAre);
        if (std::isfinite(are) && are <= kTargetAre) {
          converged = true;
          break;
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
