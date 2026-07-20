#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <deque>
#include <memory>
#include <string>
#include <vector>

#include "Config.h"
#include "DDR4.h"
#include "Memory.h"
#include "MemoryFactory.h"
#include "Request.h"

// Timing-only AXI bridge. Ramulator schedules one 64-byte transaction per AXI
// read or write burst. Data remains in the testbench backing store.
class RamulatorAxiReadBfm {
 public:
  struct Stats {
    uint64_t axi_requests = 0;
    uint64_t ramulator_accepted = 0;
    uint64_t ramulator_retries = 0;
    uint64_t ramulator_completed = 0;
    uint64_t read_beats = 0;
    uint64_t ar_stall_cycles = 0;
    uint64_t r_wait_cycles = 0;
    uint64_t total_completion_latency = 0;
    size_t peak_axi_outstanding = 0;
    size_t peak_issue_queue = 0;
    uint64_t axi_write_requests = 0;
    uint64_t ramulator_write_accepted = 0;
    uint64_t ramulator_write_retries = 0;
    uint64_t ramulator_write_completed = 0;
    uint64_t write_beats = 0;
    uint64_t aw_stall_cycles = 0;
    uint64_t w_stall_cycles = 0;
    uint64_t b_wait_cycles = 0;
    uint64_t total_write_completion_latency = 0;
    size_t peak_axi_write_outstanding = 0;
    size_t peak_write_issue_queue = 0;
  };

  RamulatorAxiReadBfm(const std::string& config_path,
                      std::vector<uint64_t>* backing,
                      int cpu_ticks = 1, int dram_ticks = 1,
                      size_t max_axi_outstanding = 16)
      : config_(config_path),
        backing_(backing),
        cpu_ticks_(std::max(cpu_ticks, 1)),
        dram_ticks_(std::max(dram_ticks, 1)),
        max_axi_outstanding_(max_axi_outstanding) {
    config_.set_core_num(1);
    memory_.reset(ramulator::MemoryFactory<ramulator::DDR4>::create(config_, 64));
  }

  ~RamulatorAxiReadBfm() {
    if (memory_) memory_->finish();
  }

  RamulatorAxiReadBfm(const RamulatorAxiReadBfm&) = delete;
  RamulatorAxiReadBfm& operator=(const RamulatorAxiReadBfm&) = delete;

  bool ar_ready() const { return transactions_.size() < max_axi_outstanding_; }
  bool r_valid() const { return !transactions_.empty() && transactions_.front()->complete; }
  bool r_last() const { return r_valid() && transactions_.front()->beats_remaining == 1; }
  bool aw_ready() const {
    return write_transactions_.size() < max_axi_outstanding_;
  }
  bool w_ready() const {
    return std::any_of(write_transactions_.begin(), write_transactions_.end(),
                       [](const std::shared_ptr<WriteTransaction>& transaction) {
                         return transaction->beats_received <
                                transaction->beats_expected;
                       });
  }
  bool b_valid() const {
    return !write_transactions_.empty() && write_transactions_.front()->complete;
  }

  uint64_t r_data() const {
    if (!r_valid() || backing_ == nullptr) return 0;
    const uint32_t index = transactions_.front()->next_beat_index;
    return index < backing_->size() ? (*backing_)[index] : 0;
  }

  void observe_ar_valid(bool valid) {
    if (valid && !ar_ready()) ++stats_.ar_stall_cycles;
  }

  void observe_aw_valid(bool valid) {
    if (valid && !aw_ready()) ++stats_.aw_stall_cycles;
  }

  void observe_w_valid(bool valid) {
    if (valid && !w_ready()) ++stats_.w_stall_cycles;
  }

  void observe_b_ready(bool ready) {
    if (b_valid() && !ready) ++stats_.b_wait_cycles;
  }

  void accept_ar(uint32_t byte_addr, uint8_t arlen) {
    const uint16_t beats = static_cast<uint16_t>(arlen) + 1u;
    const uint32_t last_addr = byte_addr + (static_cast<uint32_t>(beats) - 1u) * 8u;
    if (beats == 0 || beats > 8 || (byte_addr >> 6) != (last_addr >> 6)) {
      std::fprintf(stderr,
                   "FAIL: invalid AXI read burst for Ramulator addr=0x%08x beats=%u\n",
                   byte_addr, unsigned(beats));
      protocol_error_ = true;
      return;
    }

    auto transaction = std::make_shared<Transaction>();
    transaction->cacheline_addr = byte_addr & ~uint32_t(63);
    transaction->next_beat_index = byte_addr >> 3;
    transaction->beats_remaining = beats;
    transaction->accept_cycle = cycle_;
    transactions_.push_back(transaction);
    issue_queue_.push_back(transaction);
    ++stats_.axi_requests;
    stats_.peak_axi_outstanding =
        std::max(stats_.peak_axi_outstanding, transactions_.size());
    stats_.peak_issue_queue = std::max(stats_.peak_issue_queue, issue_queue_.size());
  }

  void accept_r() {
    if (!r_valid()) {
      protocol_error_ = true;
      return;
    }
    auto& transaction = transactions_.front();
    ++transaction->next_beat_index;
    --transaction->beats_remaining;
    ++stats_.read_beats;
    if (transaction->beats_remaining == 0) transactions_.pop_front();
  }

  void accept_aw(uint32_t byte_addr, uint8_t awlen) {
    const uint16_t beats = static_cast<uint16_t>(awlen) + 1u;
    const uint32_t last_addr = byte_addr + (static_cast<uint32_t>(beats) - 1u) * 8u;
    if (beats == 0 || beats > 8 || (byte_addr & 7u) != 0u ||
        (byte_addr >> 6) != (last_addr >> 6) || !aw_ready()) {
      std::fprintf(stderr,
                   "FAIL: invalid AXI write address for Ramulator addr=0x%08x awlen=%u\n",
                   byte_addr, unsigned(awlen));
      protocol_error_ = true;
      return;
    }
    auto transaction = std::make_shared<WriteTransaction>();
    transaction->byte_addr = byte_addr;
    transaction->cacheline_addr = byte_addr & ~uint32_t(63);
    transaction->accept_cycle = cycle_;
    transaction->beats_expected = beats;
    transaction->data.resize(beats);
    transaction->strobes.resize(beats);
    write_transactions_.push_back(transaction);
    ++stats_.axi_write_requests;
    stats_.peak_axi_write_outstanding =
        std::max(stats_.peak_axi_write_outstanding, write_transactions_.size());
  }

  void accept_w(uint64_t data, uint8_t strobe, bool last) {
    const auto transaction = std::find_if(
        write_transactions_.begin(), write_transactions_.end(),
        [](const std::shared_ptr<WriteTransaction>& candidate) {
          return candidate->beats_received < candidate->beats_expected;
        });
    if (transaction == write_transactions_.end()) {
      std::fprintf(stderr, "FAIL: AXI write data without matching address\n");
      protocol_error_ = true;
      return;
    }
    const uint16_t beat = (*transaction)->beats_received;
    const bool expected_last = beat + 1u == (*transaction)->beats_expected;
    if (last != expected_last) {
      std::fprintf(stderr,
                   "FAIL: AXI write last mismatch beat=%u expected_beats=%u\n",
                   unsigned(beat), unsigned((*transaction)->beats_expected));
      protocol_error_ = true;
      return;
    }
    (*transaction)->data[beat] = data;
    (*transaction)->strobes[beat] = strobe;
    ++(*transaction)->beats_received;
    if ((*transaction)->beats_received == (*transaction)->beats_expected) {
      write_issue_queue_.push_back(*transaction);
    }
    ++stats_.write_beats;
    stats_.peak_write_issue_queue =
        std::max(stats_.peak_write_issue_queue, write_issue_queue_.size());
  }

  void accept_b() {
    if (!b_valid()) {
      protocol_error_ = true;
      return;
    }
    write_transactions_.pop_front();
  }

  void tick() {
    ++cycle_;
    issue_one_read();
    issue_one_write();
    tick_credit_ += dram_ticks_;
    while (tick_credit_ >= cpu_ticks_) {
      memory_->tick();
      tick_credit_ -= cpu_ticks_;
      issue_one_read();
      issue_one_write();
    }
    if (!transactions_.empty() && !transactions_.front()->complete) {
      ++stats_.r_wait_cycles;
    }
  }

  bool protocol_error() const { return protocol_error_; }
  bool idle() const {
    return transactions_.empty() && issue_queue_.empty() &&
           write_transactions_.empty() && write_issue_queue_.empty();
  }
  const Stats& stats() const { return stats_; }

  void print_stats(const char* label) const {
    const double avg_latency = stats_.ramulator_completed == 0
        ? 0.0
        : static_cast<double>(stats_.total_completion_latency) /
              static_cast<double>(stats_.ramulator_completed);
    const double avg_write_latency = stats_.ramulator_write_completed == 0
        ? 0.0
        : static_cast<double>(stats_.total_write_completion_latency) /
              static_cast<double>(stats_.ramulator_write_completed);
    std::printf(
        "  Ramulator AXI %s requests=%llu accepted=%llu retries=%llu completed=%llu "
        "beats=%llu avg_completion_cycles=%.2f peak_outstanding=%zu peak_issue_queue=%zu "
        "ar_stall_cycles=%llu ordered_r_wait_cycles=%llu\n",
        label,
        static_cast<unsigned long long>(stats_.axi_requests),
        static_cast<unsigned long long>(stats_.ramulator_accepted),
        static_cast<unsigned long long>(stats_.ramulator_retries),
        static_cast<unsigned long long>(stats_.ramulator_completed),
        static_cast<unsigned long long>(stats_.read_beats), avg_latency,
        stats_.peak_axi_outstanding, stats_.peak_issue_queue,
        static_cast<unsigned long long>(stats_.ar_stall_cycles),
        static_cast<unsigned long long>(stats_.r_wait_cycles));
    std::printf(
        "  Ramulator AXI %s writes=%llu accepted=%llu retries=%llu completed=%llu "
        "beats=%llu avg_completion_cycles=%.2f peak_outstanding=%zu "
        "peak_issue_queue=%zu aw_stall_cycles=%llu w_stall_cycles=%llu "
        "b_wait_cycles=%llu\n",
        label,
        static_cast<unsigned long long>(stats_.axi_write_requests),
        static_cast<unsigned long long>(stats_.ramulator_write_accepted),
        static_cast<unsigned long long>(stats_.ramulator_write_retries),
        static_cast<unsigned long long>(stats_.ramulator_write_completed),
        static_cast<unsigned long long>(stats_.write_beats), avg_write_latency,
        stats_.peak_axi_write_outstanding, stats_.peak_write_issue_queue,
        static_cast<unsigned long long>(stats_.aw_stall_cycles),
        static_cast<unsigned long long>(stats_.w_stall_cycles),
        static_cast<unsigned long long>(stats_.b_wait_cycles));
  }

 private:
  struct Transaction {
    uint32_t cacheline_addr = 0;
    uint32_t next_beat_index = 0;
    uint16_t beats_remaining = 0;
    uint64_t accept_cycle = 0;
    bool complete = false;
  };

  struct WriteTransaction {
    uint32_t byte_addr = 0;
    uint32_t cacheline_addr = 0;
    uint64_t accept_cycle = 0;
    std::vector<uint64_t> data;
    std::vector<uint8_t> strobes;
    uint16_t beats_expected = 0;
    uint16_t beats_received = 0;
    bool complete = false;
  };

  void issue_one_read() {
    if (issue_queue_.empty()) return;
    const std::shared_ptr<Transaction> transaction = issue_queue_.front();
    ramulator::Request request(
        transaction->cacheline_addr, ramulator::Request::Type::READ,
        [this, transaction](ramulator::Request&) {
          transaction->complete = true;
          ++stats_.ramulator_completed;
          stats_.total_completion_latency += cycle_ - transaction->accept_cycle;
        });
    if (memory_->send(request)) {
      issue_queue_.pop_front();
      ++stats_.ramulator_accepted;
    } else {
      ++stats_.ramulator_retries;
    }
  }

  void issue_one_write() {
    if (write_issue_queue_.empty()) return;
    const std::shared_ptr<WriteTransaction> transaction = write_issue_queue_.front();
    ramulator::Request request(
        transaction->cacheline_addr, ramulator::Request::Type::WRITE,
        [this, transaction](ramulator::Request&) {
          if (backing_ != nullptr) {
            for (uint16_t beat = 0; beat < transaction->beats_expected; ++beat) {
              const size_t index = (transaction->byte_addr >> 3) + beat;
              if (index >= backing_->size()) {
                protocol_error_ = true;
                break;
              }
              uint64_t value = (*backing_)[index];
              for (unsigned byte = 0; byte < 8; ++byte) {
                if (((transaction->strobes[beat] >> byte) & 1u) == 0u) continue;
                const uint64_t mask = uint64_t{0xff} << (byte * 8);
                value = (value & ~mask) | (transaction->data[beat] & mask);
              }
              (*backing_)[index] = value;
            }
          }
          transaction->complete = true;
          ++stats_.ramulator_write_completed;
          stats_.total_write_completion_latency += cycle_ - transaction->accept_cycle;
        });
    if (memory_->send(request)) {
      write_issue_queue_.pop_front();
      ++stats_.ramulator_write_accepted;
    } else {
      ++stats_.ramulator_write_retries;
    }
  }

  ramulator::Config config_;
  std::unique_ptr<ramulator::MemoryBase> memory_;
  std::vector<uint64_t>* backing_ = nullptr;
  int cpu_ticks_ = 1;
  int dram_ticks_ = 1;
  int tick_credit_ = 0;
  size_t max_axi_outstanding_ = 16;
  uint64_t cycle_ = 0;
  bool protocol_error_ = false;
  Stats stats_;
  std::deque<std::shared_ptr<Transaction>> transactions_;
  std::deque<std::shared_ptr<Transaction>> issue_queue_;
  std::deque<std::shared_ptr<WriteTransaction>> write_transactions_;
  std::deque<std::shared_ptr<WriteTransaction>> write_issue_queue_;
};
