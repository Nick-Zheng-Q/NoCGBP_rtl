#ifndef NOCBP_VERILATOR_TESTS_COMMON_GBP_SYSTEM_DEBUG_HPP_
#define NOCBP_VERILATOR_TESTS_COMMON_GBP_SYSTEM_DEBUG_HPP_

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

namespace gbp_system_debug {

static constexpr int kMaxPEs = 4;

enum EventKind : int {
  CMD_ACCEPT = 0,
  COMPUTE_DONE,
  SPM_BYTE_WRITE,
  NOC_TX_FIRE,
  NOC_TX_STALL,
  NOC_RX,
  ERROR_EVENT,
  EVENT_KIND_COUNT
};

static inline const char* event_name(EventKind kind) {
  switch (kind) {
    case CMD_ACCEPT:    return "CMD_ACCEPT";
    case COMPUTE_DONE:  return "COMPUTE_DONE";
    case SPM_BYTE_WRITE:return "SPM_BYTE_WRITE";
    case NOC_TX_FIRE:   return "NOC_TX_FIRE";
    case NOC_TX_STALL:  return "NOC_TX_STALL";
    case NOC_RX:        return "NOC_RX";
    case ERROR_EVENT:   return "ERROR";
    default:            return "UNKNOWN";
  }
}

static inline bool env_flag(const char* name) {
  const char* val = std::getenv(name);
  return val != nullptr && val[0] != '\0' && val[0] != '0';
}

static inline uint32_t hash32(uint32_t x) {
  x ^= x >> 16;
  x *= 0x7feb352du;
  x ^= x >> 15;
  x *= 0x846ca68bu;
  x ^= x >> 16;
  return x;
}

class EventTrace {
 public:
  EventTrace() { reset(); }

  void reset() {
    enabled_ = false;
    trace_spm_ = false;
    out_ = stdout;
    owns_file_ = false;
    cycle_ = 0;
    errors_ = 0;
    counters_.fill(0);
    outstanding_cmd_.fill(0);
    accepted_cmd_.fill(0);
    completed_cmd_.fill(0);
  }

  void init_from_env() {
    enabled_ = env_flag("NOCBP_EVENT_TRACE");
    trace_spm_ = env_flag("NOCBP_EVENT_TRACE_SPM");
    const char* file = std::getenv("NOCBP_EVENT_TRACE_FILE");
    if (enabled_ && file != nullptr && file[0] != '\0') {
      FILE* f = std::fopen(file, "w");
      if (f != nullptr) {
        out_ = f;
        owns_file_ = true;
      } else {
        std::fprintf(stderr, "WARN: could not open NOCBP_EVENT_TRACE_FILE=%s; using stdout\n", file);
      }
    }
    if (enabled_) {
      std::fprintf(out_, "cycle,pe,event,node_id,is_factor,addr,data_hash,detail\n");
      std::fflush(out_);
    }
  }

  void close() {
    if (owns_file_ && out_ != nullptr) {
      std::fclose(out_);
    }
    out_ = stdout;
    owns_file_ = false;
  }

  void set_cycle(uint64_t cycle) { cycle_ = cycle; }
  uint64_t cycle() const { return cycle_; }
  bool enabled() const { return enabled_; }
  bool trace_spm() const { return enabled_ && trace_spm_; }

  void log(EventKind kind, int pe, uint32_t node_id = 0, bool is_factor = false,
           uint32_t addr = 0, uint32_t data_hash = 0, const char* detail = "") {
    if (kind >= 0 && kind < EVENT_KIND_COUNT) counters_[kind]++;
    if (kind == ERROR_EVENT) errors_++;
    if (!enabled_) return;
    std::fprintf(out_, "%llu,%d,%s,0x%03x,%u,0x%05x,0x%08x,%s\n",
                 static_cast<unsigned long long>(cycle_), pe, event_name(kind),
                 node_id & 0x3ffu, is_factor ? 1u : 0u, addr, data_hash, detail);
  }

  void record_cmd_accept(int pe, uint32_t node_id, bool is_factor) {
    if (pe >= 0 && pe < kMaxPEs) {
      outstanding_cmd_[pe]++;
      accepted_cmd_[pe]++;
    }
    log(CMD_ACCEPT, pe, node_id, is_factor);
  }

  void expect_compute_done(int pe) {
    if (pe >= 0 && pe < kMaxPEs) {
      outstanding_cmd_[pe]++;
    }
  }

  void record_done(int pe) {
    if (pe >= 0 && pe < kMaxPEs) {
      completed_cmd_[pe]++;
      if (outstanding_cmd_[pe] != 0) {
        outstanding_cmd_[pe]--;
      }
    }
    log(COMPUTE_DONE, pe);
  }

  void record_spm_byte_write(int pe, int bank, int waddr, uint32_t wdata, unsigned byte_num) {
    if (!trace_spm()) return;
    uint32_t addr = ((static_cast<uint32_t>(waddr) & 0x3fffu) << 4)
                  | ((static_cast<uint32_t>(bank) & 0x7u) << 1)
                  | (static_cast<uint32_t>(waddr) & 0x1u);
    uint32_t h = hash32(wdata ^ (static_cast<uint32_t>(byte_num) << 24));
    char detail[64];
    std::snprintf(detail, sizeof(detail), "bank=%d byte=%u", bank, byte_num);
    log(SPM_BYTE_WRITE, pe, 0, false, addr, h, detail);
  }

  bool expect_all_commands_completed() {
    bool ok = true;
    for (int pe = 0; pe < kMaxPEs; ++pe) {
      if (outstanding_cmd_[pe] != 0) {
        ok = false;
        log(ERROR_EVENT, pe, 0, false, 0, static_cast<uint32_t>(outstanding_cmd_[pe]),
            "outstanding_cmd_at_end");
      }
    }
    return ok;
  }

  void print_summary() {
    std::printf("\n=== GBP system event summary ===\n");
    for (int i = 0; i < EVENT_KIND_COUNT; ++i) {
      std::printf("  %-16s %llu\n", event_name(static_cast<EventKind>(i)),
                  static_cast<unsigned long long>(counters_[i]));
    }
    for (int pe = 0; pe < kMaxPEs; ++pe) {
      std::printf("  PE%d cmd_accept=%llu done=%llu outstanding=%llu\n", pe,
                  static_cast<unsigned long long>(accepted_cmd_[pe]),
                  static_cast<unsigned long long>(completed_cmd_[pe]),
                  static_cast<unsigned long long>(outstanding_cmd_[pe]));
    }
    std::printf("  errors=%llu\n", static_cast<unsigned long long>(errors_));
  }

  uint64_t errors() const { return errors_; }

 private:
  bool enabled_ = false;
  bool trace_spm_ = false;
  FILE* out_ = stdout;
  bool owns_file_ = false;
  uint64_t cycle_ = 0;
  uint64_t errors_ = 0;
  std::array<uint64_t, EVENT_KIND_COUNT> counters_{};
  std::array<uint64_t, kMaxPEs> outstanding_cmd_{};
  std::array<uint64_t, kMaxPEs> accepted_cmd_{};
  std::array<uint64_t, kMaxPEs> completed_cmd_{};
};

}  // namespace gbp_system_debug

#endif  // NOCBP_VERILATOR_TESTS_COMMON_GBP_SYSTEM_DEBUG_HPP_
