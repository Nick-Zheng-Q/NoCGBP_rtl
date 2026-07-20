# Global Scheduler & DMA Spec

> 版本：2026-06-11
> 状态：Draft，V0 decisions updated 2026-07-19

## 0. Region transition overlap target

The Region-transition path separates policy from execution:

- The host/image builder decides which next-Region ranges must be preloaded and
  programs their DRAM/SPM descriptors before the current Region finishes.
- RTL observes the final node retirement pulse and autonomously starts the
  matching result-store descriptor. Retirement is later than compute
  completion: the write stream has been accepted and the completed-node walker
  has drained every notification. A matched store remains gated until the
  corresponding PE reports that all accepted SPM writes have reached the SRAM
  banks. The host does not issue per-node stores at run time.
- RTL starts a programmed preload only after its destination range's release
  condition is true. An immediate preload has no dependency; a node-dependent
  preload waits for that node's notification drain and result store; a
  Region-dependent preload waits for current-Region quiescence.
- One existing DMA is retained per 2x2 tile. Store and preload descriptors share
  it and may be interleaved at descriptor boundaries while GBP compute remains
  active. There is no second data mover or GBP arithmetic unit.
- At Region quiescence, each tile drains every programmed store before issuing
  a Region-triggered preload. This prevents preload from overwriting SPM data
  before the final value reaches DRAM.

`gbp_pe.sys_done_*` is the retirement interface consumed by transition DMA.
It is a one-cycle pulse with stable node id/type in that cycle. The earlier
backpressured `gbp_pe_compute_subsystem.done_*` interface remains internal and
must not trigger an SPM-to-DRAM store.

`sys_spm_writes_idle_o` closes the final write-buffer visibility gap. The SPM
write input is decoupled, so `write_stream_engine.done_valid_o` alone only
proves acceptance into that buffer. Transition DMA may read a matched node only
after its completion has been seen and this idle signal is high.

The integration wrapper latches `region_final_round` per PE for the current
Region epoch. A final node may retire in the same cycle that Region completion
deasserts the live final-round signal, so node-trigger matching uses this
latched bit. `region_clear` clears the bit before the next epoch.

For the first BA implementation, result stores preserve the complete variable
record and complete 72-word physical-factor record. The two directed nodes of a
physical factor share one store descriptor, which becomes ready only after both
final directed completions. This preserves nonlinear cache, relinearization,
and damping state across Regions.

---

## 1. 架构总览

```
Host (C++ testbench)
  │ 寄存器接口（独立设计）
  ▼
┌─────────────────────────────┐
│     Global Scheduler         │
│  ┌───────────┐ ┌──────────┐ │
│  │ Host IF   │ │ PE Array │ │
│  │ (regs)    │ │ IF       │ │
│  └───────────┘ └──────────┘ │
└──────────────┬──────────────┘
               │ task_start / subgraph_done
               ▼
┌─────────────────────────────┐         ┌──────────┐
│         DMA Engine           │ ◄─────► │   DRAM   │
│  ┌───────────┐ ┌──────────┐ │  AXI    │          │
│  │ AXI Master│ │ PE SPM   │ │         └──────────┘
│  │ (read)    │ │ Writer   │ │
│  └───────────┘ └──────────┘ │
└──────────────┬──────────────┘
               │ spm_write (per PE)
               ▼
┌─────────────────────────────┐
│     PE Array (N×M mesh)      │
│  ┌─────┐ ┌─────┐ ┌─────┐   │
│  │PE00 │ │PE10 │ │PE20 │   │
│  └──┬──┘ └──┬──┘ └──┬──┘   │
│     │       │       │       │
│  ┌──▼──┐ ┌──▼──┐ ┌──▼──┐   │
│  │PE01 │ │PE11 │ │PE21 │   │
│  └─────┘ └─────┘ └─────┘   │
└─────────────────────────────┘
```

---

## 2. Global Scheduler

### 2.1 职责

1. 接收 host 的 subgraph 任务配置
2. 触发 DMA 加载 subgraph 数据到所有 PE
3. 等待所有 PE 完成当前 subgraph
4. 切换到下一个 subgraph
5. 报告状态给 host

### 2.2 Subgraph 任务模型

一个 subgraph 包含：
- **subgraph_id**：当前 subgraph 编号
- **n_pes**：参与的 PE 数量
- **pe_task_list**：每个 PE 的任务描述（DRAM 地址、SPM 地址、长度）
- **iteration_count**：当前迭代轮次

Global Scheduler 维护一个 subgraph 列表（循环执行）：
```
subgraph_0 → subgraph_1 → ... → subgraph_K → subgraph_0 → ...
```

每个 subgraph 对应所有 PE。PE 之间通过 NoC 交换消息（NOTIFICATION/FETCH），不需要 Global Scheduler 干预。

### 2.3 状态机

```
IDLE
  │ host writes task_start
  ▼
LOADING
  │ DMA loads subgraph data to all PEs
  │ DMA done for all PEs
  ▼
RUNNING
  │ PEs execute GBP nodes
  │ All PEs signal pe_subgraph_done
  ▼
COLLECTING
  │ Read results (optional DMA back to DRAM)
  │ Update iteration counter
  ▼
SWITCHING
  │ Advance to next subgraph
  │ If all iterations done → IDLE
  │ Else → LOADING
```

### 2.4 接口定义

```systemverilog
module global_scheduler #(
    parameter int NUM_PE_X = 2,
    parameter int NUM_PE_Y = 2,
    parameter int MAX_SUBGRAPHS = 64
)(
    input  logic clk_i,
    input  logic rst_n_i,

    // ── Host Register Interface ──
    // (独立设计，此处定义信号方向)
    input  logic        host_task_start_i,       // 启动任务
    input  logic [31:0] host_subgraph_count_i,    // subgraph 总数
    input  logic [31:0] host_max_iterations_i,    // 最大迭代轮数
    input  logic [31:0] host_dram_base_addr_i,    // DRAM 基地址
    output logic [31:0] host_status_o,            // 状态寄存器
    output logic [31:0] host_current_subgraph_o,  // 当前 subgraph ID
    output logic [31:0] host_iteration_count_o,   // 当前迭代轮次
    output logic        host_task_done_o,         // 任务完成

    // ── DMA Interface ──
    output logic        dma_start_o,              // DMA 启动
    output logic [31:0] dma_dram_addr_o,          // DRAM 源地址
    output logic [31:0] dma_spm_addr_o,           // SPM 目标地址
    output logic [15:0] dma_length_o,             // 传输长度（字）
    output logic [NUM_PE_X*NUM_PE_Y-1:0] dma_pe_mask_o,  // 目标 PE 掩码
    input  logic        dma_done_i,               // DMA 完成
    input  logic [NUM_PE_X*NUM_PE_Y-1:0] dma_pe_done_i, // 每个 PE 的 DMA 完成

    // ── PE Array Interface ──
    input  logic [NUM_PE_X*NUM_PE_Y-1:0] pe_subgraph_done_i,  // PE subgraph 完成
    output logic        subgraph_switch_o,         // subgraph 切换脉冲
    output logic [31:0] current_subgraph_id_o      // 当前 subgraph ID
);
```

### 2.5 时序

```
Cycle 0:   host_task_start_i = 1, subgraph_count=4, max_iterations=10
Cycle 1:   Global Scheduler → IDLE → LOADING
Cycle 1:   dma_start_o = 1, dma_dram_addr = base + subgraph_0_offset
Cycle 2-N: DMA loads data to all PEs
Cycle N+1: dma_done_i = 1 → LOADING → RUNNING
Cycle N+1: subgraph_switch_o = 1 (pulse)
Cycle N+2: PEs start executing
...
Cycle M:   All PEs signal pe_subgraph_done → RUNNING → COLLECTING
Cycle M+1: COLLECTING → SWITCHING → LOADING (next subgraph)
...
Cycle Z:   All iterations done → IDLE, host_task_done_o = 1
```

---

## 3. DMA Engine

### 3.1 职责

V0 使用 4 个 PE 共用 1 个 DMA。DMA 由 Global Scheduler / host-side control 下发 descriptor，不由 PE 自己发起请求。

1. 接收 Global Scheduler / host-side control 的 DMA descriptor
2. 支持 DRAM → SPM load
3. 支持 SPM → DRAM dump
4. 通过一个 AXI master 和 DRAM 交互
5. 直接访问每个 PE memory subsystem 暴露的 DMA SPM port
6. 报告每个 descriptor 完成状态

### 3.2 设计约束

- **Scheduler/host-side control 触发**：V0 不让 PE 自己知道 DRAM layout。
- **AXI 接口**：64-bit AXI4 memory-mapped master。Read 最多允许 16 个
  outstanding burst；write 允许一个 outstanding burst。
- **SPM 访问**：直接访问每个 PE 的 SPM DMA client port，不走 NoC。
- **传输粒度**：descriptor 长度使用 32-bit word count；AXI/SPM 传输使用 64-bit beat；奇数 word 的最后一个 beat 使用 byte strobe。
- **调度粒度**：V0 一次只执行一个 descriptor；多个 PE 的 descriptor 由 scheduler/host-side control 顺序下发。
- **V0 legacy mode**：保留先 load → run → dump 的顺序模式用于回归。
- **Region transition mode**：允许 RTL 自动 store 和 host-programmed preload
  在 GBP compute 期间执行；同一 tile 内仍一次只执行一个 descriptor。

### 3.2.1 SPM 到 DRAM burst 规则

- Store 与 load 互斥复用同一个 beat FIFO，不实例化第二套数据缓冲。
- 一个 store burst 最多包含 8 个 64-bit beat，且不得跨越 64-byte
  cacheline 边界。
- SPM `ready` 是上一拍 read request 的 response-valid，而不是当前拍的
  request-accept。DMA 保存已发地址；未收到 response 时重发该地址，收到
  response 的同拍可发下一个地址。无争用时，FIFO 填充阶段每拍接收一个
  beat，且不会重复请求。
- DMA 在发 AW 前收齐本 burst 的全部 SPM beat；AW payload 在 stall 期间
  保持稳定。
- W 按 SPM 地址递增顺序发送，`wlast` 只随本 burst 最后一个 beat 置位；
  W payload、strobe 和 `wlast` 在 stall 期间保持稳定。
- descriptor 为奇数个 32-bit word 时，仅整个 descriptor 的最后一个
  beat 使用低四字节 strobe；其他 beat 使用全字节 strobe。
- 一个 burst 的 B response 被接受后才可开始下一 burst。descriptor 的
  最后一个 B response 被接受后才报告完成。
- Reset 清空 FIFO valid/count、burst fill/send 计数以及 descriptor 状态。

### 3.3 DMA 请求格式

Global Scheduler / host-side control 下发 descriptor：
```systemverilog
typedef struct packed {
    logic         direction;      // 0 = DRAM -> SPM, 1 = SPM -> DRAM
    logic [1:0]   pe_id;          // target PE in the 2x2 tile
    logic [31:0]  dram_addr;      // byte address
    logic [SPM_ADDR_W-1:0] spm_addr; // SPM word address
    logic [15:0]  length_words;   // 32-bit words to transfer
    logic [7:0]   tag;            // completion tag
} dma_descriptor_t;
```

### 3.4 接口定义

```systemverilog
module dma_engine #(
    parameter int NUM_PE = 4,
    parameter int SPM_ADDR_W = 18,
    parameter int AXI_ADDR_W = 32,
    parameter int AXI_DATA_W = 64
)(
    input  logic clk_i,
    input  logic rst_n_i,

    // ── PE Request Interface (per PE) ──
    input  logic [NUM_PE-1:0]                 pe_dma_valid_i,
    output logic [NUM_PE-1:0]                 pe_dma_ready_o,
    input  logic [NUM_PE-1:0][31:0]           pe_dma_dram_addr_i,
    input  logic [NUM_PE-1:0][SPM_ADDR_W-1:0] pe_dma_spm_addr_i,
    input  logic [NUM_PE-1:0][15:0]           pe_dma_length_i,

    // ── PE Done (per PE) ──
    output logic [NUM_PE-1:0]                 pe_dma_done_o,

    // ── AXI Master Read Interface ──
    output logic [AXI_ADDR_W-1:0]            axi_araddr_o,
    output logic [7:0]                       axi_arlen_o,
    output logic [2:0]                       arsize_o,
    output logic                             axi_arvalid_o,
    input  logic                             axi_arready_i,
    input  logic [AXI_DATA_W-1:0]           axi_rdata_i,
    input  logic                             axi_rvalid_i,
    output logic                             axi_rready_o,
    input  logic                             axi_rlast_i,

    // ── PE SPM Write Interface (per PE) ──
    output logic [NUM_PE-1:0]                 spm_wr_valid_o,
    input  logic [NUM_PE-1:0]                 spm_wr_ready_i,
    output logic [NUM_PE-1:0][SPM_ADDR_W-1:0] spm_wr_addr_o,
    output logic [NUM_PE-1:0][63:0]           spm_wr_data_o,

    // ── Global Scheduler Interface ──
    input  logic                             gs_start_i,
    input  logic [31:0]                      gs_dram_addr_i,
    input  logic [31:0]                      gs_spm_addr_i,
    input  logic [15:0]                      gs_length_i,
    input  logic [NUM_PE-1:0]                gs_pe_mask_i,
    output logic                             gs_done_o,
    output logic [NUM_PE-1:0]                gs_pe_done_o
);
```

### 3.5 状态机（per PE）

```
IDLE
  │ pe_dma_valid_i OR gs_start_i (with pe_mask)
  ▼
AXI_READ
  │ Issue AXI read request
  │ Receive data beats
  ▼
SPM_WRITE
  │ Write 64-bit beats to PE SPM
  │ If more data → AXI_READ
  ▼
DONE
  │ Assert pe_dma_done / gs_pe_done
  ▼
IDLE
```

### 3.5 仲裁

当多个 PE 同时请求 DMA 时，使用 round-robin 仲裁：
- 每次只服务一个 PE 的请求
- 一个 PE 的请求完成后，切换到下一个
- Global Scheduler 的请求（gs_start_i）优先级高于 PE 自发请求

### 3.6 AXI 时序

```
Cycle 0: axi_arvalid=1, axi_araddr=dram_addr, axi_arlen=length-1
Cycle 1: axi_arready=1 → AXI read issued
Cycle 2-N: axi_rvalid=1, axi_rdata=beat_data
           spm_wr_valid=1, spm_wr_addr=spm_addr+offset
Cycle N+1: axi_rlast=1 → transfer complete
```

---

## 4. PE 端接口变更

### 4.1 新增端口

PE 需要新增以下端口：

```systemverilog
// ── DMA Request ──
output logic                 dma_valid_o,
input  logic                 dma_ready_i,
output logic [31:0]          dma_dram_addr_o,
output logic [SPM_ADDR_W-1:0] dma_spm_addr_o,
output logic [15:0]          dma_length_o,

// ── Subgraph Control ──
input  logic                 subgraph_switch_i,    // 新 subgraph 开始
input  logic [31:0]          subgraph_id_i,        // 当前 subgraph ID
output logic                 subgraph_done_o,      // 当前 subgraph 完成
```

### 4.2 PE 内部行为变更

```
1. subgraph_switch_i 脉冲 → PE 进入 "loading" 状态
2. PE 发送 DMA 请求（dram_addr, spm_addr, length）
3. DMA 完成后，PE 进入 "running" 状态
4. PE 内部 node scheduler 开始调度当前 subgraph 的节点
5. 所有节点完成后，PE 发送 subgraph_done_o
6. PE 等待下一个 subgraph_switch_i
```

### 4.3 Node Scheduler 变更

当前 node_scheduler 调度 `NUM_NODES_PER_PE` 个节点。需要改为：
- 调度当前 subgraph 的 active node list
- active list 从 SPM 中的 NodeHeader 读取
- subgraph 完成后，清除 visited_mask，准备下一个 subgraph

---

## 5. Subgraph 数据格式

### 5.1 DRAM 布局

每个 subgraph 在 DRAM 中的布局：

```
DRAM[base_addr + offset]:
  ┌──────────────────────────────┐
  │ Subgraph Header              │
  │  - subgraph_id               │
  │  - n_pes                     │
  │  - pe_data_offset[0..n-1]    │
  └──────────────────────────────┘
  ┌──────────────────────────────┐
  │ PE 0 Data                    │
  │  - NodeHeaders               │
  │  - FwdEdgeArray              │
  │  - RevKeyHash + RevHeader    │
  │  - RevEntryArray             │
  │  - STATE (per node)          │
  └──────────────────────────────┘
  ┌──────────────────────────────┐
  │ PE 1 Data                    │
  │  ...                         │
  └──────────────────────────────┘
  ...
```

### 5.2 SPM 布局

DMA 将 PE 数据直接写入 SPM 的对应区域：
- META region：NodeHeader + FwdEdgeArray + RevCSR
- STATE region：每个节点的 state block

DMA 不需要理解数据格式，只做地址映射。

---

## 6. 与端到端测试的关系

### 6.1 测试流程

```
1. Host 初始化：
   - 配置 subgraph 列表（DRAM 地址、长度）
   - 设置 max_iterations
   - 写入 task_start

2. Global Scheduler 自动执行：
   - 对每个 subgraph：
     a. 触发 DMA 加载
     b. 等待所有 PE 完成
     c. 切换到下一个 subgraph

3. PE 自动执行：
   - DMA 完成后，node scheduler 开始
   - 遍历当前 subgraph 的所有节点
   - 完成后发送 subgraph_done

4. Host 检查结果：
   - 等待 task_done
   - 从 SPM 读取 variable beliefs
   - 计算 ARE
```

### 6.2 分层验证

| 层级 | 测试内容 | 状态 |
|------|---------|------|
| L1: DMA 单元 | AXI read/write + SPM read/write | 已实现并通过 unit test |
| L2: Global Scheduler 单元 | 状态机 + PE 交互 | 待实现 |
| L3: DMA + GS 集成 | DMA + GS 联动 | 待实现 |
| L4: PE + DMA 集成 | C++ 通过 top-level descriptor 触发 DMA load/dump，PE 计算 | 已实现 system test 路径；还未接 Global Scheduler |
| L5: 全系统端到端 | 4 PE mesh + GBP 收敛 | line1000 1D smoke 已通过；完整真实数据调度仍待实现 |

---


### 3.8 Global Scheduler DMA descriptor sequencer status

Implemented first P1 substep: `v/gbp_pe/global_scheduler_dma_v0.sv`.

Current behavior:

- Host/testbench writes DMA descriptors into a small RTL table.
- Each descriptor contains direction, PE id, DRAM address, SPM address, length, and tag.
- `start_direction=0` issues only DRAM -> SPM load descriptors.
- `start_direction=1` issues only SPM -> DRAM dump descriptors.
- The sequencer issues one descriptor to `dma_engine`, waits for the matching `(pe_id, tag)` completion, then advances to the next matching descriptor.
- Mismatched completion or DMA error sets `mismatch_o`.

Unit test:

```sh
make -C nocbp_verilator LEVEL=unit TEST=global_scheduler_dma_v0 VERILATOR_WARNINGS=none run
```

Covered cases:

- mixed load/dump descriptor table
- load-only run skips dump descriptors
- dump-only run skips load descriptors
- table clear

This sequencer is now connected to `mesh_2x2_gbp_system_top` behind `gs_dma_enable_i`. The legacy direct `dma_desc_*` path is preserved when `gs_dma_enable_i=0`.

System test path:

```sh
NOCBP_USE_DMA_LOAD=1 NOCBP_USE_DMA_DUMP=1 NOCBP_USE_GS_DMA=1 \
  make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
```

Observed small 10-node result:

- load through RTL sequencer: 23 descriptors / 182 words / 320 cycles
- compute pass: 10 nodes completed
- dump through RTL sequencer: 23 descriptors / 192 words / 623 cycles

The PE node starts are still driven by C++ in this test. The next step is PE-side automatic node scheduling, so host/global control does not issue every node wave.

## 7. 待确认项

1. **AXI 接口宽度**：64-bit? 128-bit? 256-bit?
2. **DRAM 地址空间**：32-bit? 48-bit?
3. **PE 发起 DMA 的时机**：收到 subgraph_switch_i 后立即发起？还是需要额外的触发？
4. **多个 subgraph 的迭代**：一个 subgraph 迭代多少轮才切换到下一个？还是所有 subgraph 各迭代一轮算一轮？
5. **subgraph 之间的 overlap**：你提到"需要判断 overlap 来进行 load"。overlap 是指什么？相邻 subgraph 共享的节点？还是指 DMA 加载和 PE 执行可以重叠？

### 3.7 V0 implementation status

Implemented module: `v/gbp_pe/dma_engine.sv`.

Current verified behavior:

- DRAM → SPM load
- SPM → DRAM dump
- zero-length descriptor completion
- AXI read and SPM write backpressure during load
- sequential descriptors targeting all 4 PE ports

The DRAM-to-SPM read path groups contiguous 64-bit beats into AXI bursts of up
to 64 bytes. A burst never crosses a 64-byte cacheline boundary. Up to 16
ordered read bursts may be outstanding for one descriptor.
AXI read data is decoupled from the selected PE's SPM write port by an eight-beat
FIFO; `axi_rready_o` deasserts when that FIFO is full. Responses use one ordered
AXI ID, so the bridge must return bursts in request order and assert `rlast`
exactly on the final beat of each accepted burst. An early or missing `rlast`
terminates the descriptor with `error_o=1`. Descriptor completion is reported
only after the final accepted read beat has been written to SPM.

Unit tests:

```sh
make -C nocbp_verilator LEVEL=unit TEST=dma_engine VERILATOR_WARNINGS=none run
make -C nocbp_verilator LEVEL=unit TEST=dma_memory_tile VERILATOR_WARNINGS=none run
```

`dma_memory_tile` instantiates one shared DMA and four `gbp_pe_memory_subsystem` instances. It verifies DMA load into a real PE SPM and DMA dump from a real PE SPM through memory subsystem client 7.

System-level C++ path:

```sh
NOCBP_USE_DMA_LOAD=1 make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
NOCBP_USE_DMA_LOAD=1 NOCBP_USE_DMA_DUMP=1 make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
NOCBP_USE_DMA_LOAD=1 NOCBP_USE_DMA_DUMP=1 NOCBP_SYNTHETIC_DATASET=/tmp/line1000_1d.yaml NOCBP_DATASET_ITERS=1 NOCBP_REMOTE_FACTORS=1 \
  make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
```

With `NOCBP_USE_DMA_LOAD=1`, the C++ loader writes a host-side SPM image, packs it into a DRAM BFM, issues DMA load descriptors through `mesh_2x2_gbp_system_top`, and starts PE compute only after DMA completion. The default path still uses direct DPI SPM writes for compatibility.

The same path can use the checked-in Ramulator DDR4-2400 timing model. Ramulator
controls request completion; the existing testbench DRAM array still supplies
functional data:

```sh
NOCBP_USE_DMA_LOAD=1 \
NOCBP_DMA_RAMULATOR=1 \
NOCBP_RAMULATOR_CPU_TICKS=1 \
NOCBP_RAMULATOR_DRAM_TICKS=1 \
  make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node \
  VERILATOR_WARNINGS=none run
```

On 2026-07-19, the `small_local` load moved 382 32-bit words in 23
descriptors. Both modes transferred 191 64-bit beats in 44 cacheline-bounded
bursts.

| Read timing model | DMA load cycles | Factor latency avg | Variable latency avg |
|---|---:|---:|---:|
| zero-latency ordered BFM | 428 | 218.20 | 156.40 |
| Ramulator DDR4, CPU:DRAM 1:1 | 1000 | 218.20 | 156.40 |

Ramulator added 572 cold-load cycles (2.34x load time). The 44 completion
latencies averaged 29.34 system cycles; there were no rejected requests, and
the ordered response head waited for 582 cycles. GBP compute latency was
unchanged after the image became resident. Charge this cost to region reload or
migration, not to every resident node execution.

With `NOCBP_USE_DMA_DUMP=1`, the testbench issues SPM → DRAM descriptors after compute and verifies the DRAM BFM contents against the final SPM contents. The C++ path now checks both directions at the system top.

The system test does not dump one large min-to-max SPM span. It builds descriptor ranges from explicit loader sections for dataset loads.  For the current dim=1 synthetic datasets, the loader places variable state, factor state, variable adjacency, and factor adjacency in compact per-PE sections, so DMA load uses a small number of long descriptors instead of many small sparse descriptors. Current observed examples:

- small local 10-node test: load 23 descriptors / 382 words / 428 cycles.
- Historical pre-burst V0 line1000: 12 descriptors / 75930 words / 113920 cycles.
- Historical pre-burst V0 lattice1000: 12 descriptors / 140422 words / 210658 cycles.

The line1000 and lattice1000 cycle counts predate the burst/outstanding read
path and are retained only as old baselines; they require remeasurement before
being used as current performance numbers.

SPM -> DRAM dump remains available for functional checking, but the current synthetic-dataset flow does not need to dump results back before subgraph scheduling is implemented.

## 8. PE-local contiguous node range start (implemented V0)

The system top now exposes a PE-local range start path so the host/global control can start many contiguous local node IDs with one command per PE:

```systemverilog
sys_range_start_valid_i[pe]
sys_range_start_ready_o[pe]
sys_range_start_base_node_id_pe{0,1,2,3}_i
sys_range_start_count_pe{0,1,2,3}_i
sys_range_start_is_factor_i[pe]
sys_range_seed_busy_o[pe]
sys_range_seed_done_o[pe]
```

Timing rules:

- A range command is accepted on `valid && ready`.
- After accept, `gbp_pe_control_subsystem` writes one node ID per cycle into the existing `node_scheduler` affected-node input.
- `range_seed_done_o` means all IDs in the range have been seeded into `node_scheduler`; it does not mean all nodes have finished compute.
- The normal compute done path is still `sys_done_valid_o` / `sys_done_node_id_*_o`.
- In the current system top, range-seeded nodes use the same explicit-start scheduler path as the old one-node start command. This keeps factor and variable phases controlled by the existing C++/global control sequence for now.

C++ system test control:

```sh
NOCBP_USE_PE_RANGE=1 \
NOCBP_SYNTHETIC_DATASET=/tmp/line1000_1d.yaml \
NOCBP_DATASET_ITERS=1 NOCBP_REMOTE_FACTORS=1 \
make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
```

Observed line1000 dim=1 one-iteration result with range start:

- factor phase: 999 nodes, 1 range wave, 16329 cycles, 16.35 cycles/node
- variable phase: 999 nodes, 1 range wave, 14553 cycles, 14.57 cycles/node
- total compute: 30922 cycles, 1998 completed commands, 0.0646 command/cycle
- compute busy utilization: about 99.7% average across 4 PEs

The cycle count is almost unchanged from the old per-node C++ start loop because line1000 is already compute-bound in this test. The functional change is that host/global control no longer needs to issue 250 start waves per phase when local node IDs are contiguous per PE.

## 9. Next node-start direction: bitmap instead of contiguous range

The contiguous range start path is useful for the current line1000 layout, but it is not a general representation for real graph partitions.  Real subgraphs can assign arbitrary local variable/factor node IDs to one PE, so the next start interface should move to bitmap-style work seeding.

A practical direction is:

- Keep compact local indexing in RTL:
  - `var_start_bitmap[i]` corresponds to local variable slot `VAR_NODE_BASE + i`.
  - `fac_start_bitmap[i]` corresponds to local factor slot `FAC_NODE_BASE + i`.
- Host/global control writes one or more bitmap chunks per PE.
- PE ORs the bitmap chunks into the existing scheduler pending bits.
- The existing round-robin scheduler selects one ready node at a time from those bits.
- Phase control should still drain current-phase in-flight work before switching phase.

This avoids wasting bits for unused global node-ID holes and avoids requiring the host to know another PE's local physical IDs.  For NoC messages, the existing adjacency/mapping data still determines where remote notifications and fetch responses land.

The current range path remains a simple V0 start path and a regression target, but it should not be treated as the final real-graph start interface.

## 10. PE-local bitmap node start (implemented)

The system top now exposes a compact PE-local bitmap write path.  This is the default system-test start path for synthetic datasets unless `NOCBP_DISABLE_PE_BITMAP=1` is set.

Ports per PE:

```systemverilog
sys_bitmap_wr_valid_i[pe]
sys_bitmap_wr_ready_o[pe]
sys_bitmap_wr_is_factor_i[pe]
sys_bitmap_wr_next_i[pe]
sys_bitmap_wr_chunk_idx_pe{0,1,2,3}_i
sys_bitmap_wr_data_pe{0,1,2,3}_i
sys_bitmap_wr_mask_pe{0,1,2,3}_i
```

Indexing rules:

- variable bitmap bit `i` maps to local node id `VAR_NODE_BASE + i`.
- factor bitmap bit `i` maps to local node id `FAC_NODE_BASE + i`.
- `chunk_idx` selects a 64-bit group, so bit `b` in the data word maps to slot `chunk_idx * 64 + b`.
- `mask[b] = 1` updates that slot; `data[b]` is the new pending value.
- `bitmap_wr_next_i = 0` writes the current-phase pending bitmap.
- `bitmap_wr_next_i = 1` writes the next-phase pending bitmap.

Scheduler state per node slot is now two bits:

- current pending: eligible when the PE is in that node type's phase.
- next pending: notification or host seed for the next phase.

There is no per-node visited bit in `node_scheduler`.  A scheduled node clears its current-pending bit.  On a phase switch, the next-pending bits for the phase being entered are moved into current-pending and then cleared.  The existing phase controller still drains active compute context before switching; the control subsystem also prevents phase switching while the scheduler has no work at all, so an idle PE does not toggle phase before the host writes bitmap work.

The old one-node start and contiguous range start paths are still present for low-level regression and debugging.  They use the legacy pending path and are not the preferred system-level path for real subgraphs.

Current C++ system-test behavior:

- The C++ loader maps global graph ids to compact PE-local node ids during subgraph/SPM image construction.
- The C++ start path groups local node ids into 64-bit bitmap chunks per PE and writes those chunks to RTL.
- Bitmap-started work has no host per-node start transaction, so the C++ performance monitor treats each compute command fire as the event-level start for latency and state-breakdown accounting.

Observed dim=1 results with bitmap start:

- line1000, 1 iteration: 999 factors + 999 variables, 30,950 cycles, 0.0646 command/cycle, average compute busy utilization about 99.6%.
- line1000, 20 iterations: MAE 10.0 -> 0.4777, 618,963 cycles total, about 30,948 cycles/iteration.
- lattice1000, 5 iterations: MAE 10.0 -> 1.6680, 237,553 cycles total, about 47,511 cycles/iteration.

The old convergence numbers above used the previous one-neighbor synthetic construction.  The current pairwise dataset path is enabled with `NOCBP_SYNTHETIC_PAIRWISE_DIRECTED=1`: each input edge is expanded into two directed factor-message commands with nonzero `L_io`, the factor reads the eliminated variable belief through adjacency entry 0, and the consumer variable fetches the factor-owned message through NoC when remote.  line1000 fits the current 4-PE factor-node capacity as 1998 directed factor-message nodes.  lattice1000 would expand to 3842 directed factor-message nodes and does not fit the current 2048 total factor-node slots.

## 11. Shared DMA plus bitmap compute smoke results

The current system test can run this sequence:

```text
C++ DRAM image -> global shared DMA load -> PE SPM -> bitmap compute -> global shared DMA dump -> C++ verify
```

The command line is:

```sh
NOCBP_USE_DMA_LOAD=1 NOCBP_USE_DMA_DUMP=1 NOCBP_USE_GS_DMA=1 \
NOCBP_SYNTHETIC_DATASET=/tmp/line1000_1d.yaml NOCBP_DATASET_ITERS=1 NOCBP_REMOTE_FACTORS=1 \
make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
```

Observed line1000 dim=1 result after factor state was changed to the full padded operand-stream layout:

- DMA load: 12 descriptors, 75930 words, 113920 cycles through the shared DMA path.
- Compute: 999 factors + 999 variables, 30940 cycles, MAE 10.0 -> 5.0008.

Observed lattice1000 dim=1 result after factor state was changed to the full padded operand-stream layout:

- DMA load: 12 descriptors, 140422 words, 210658 cycles through the shared DMA path.
- Compute: 1921 factors + 991 variables, 47513 cycles, MAE 10.0 -> 5.0008.

The DMA load path is now larger than compute time for these one-iteration smoke tests because dim=1 factors use the same padded four-stream factor layout as dim=3 and dim=6.  SPM -> DRAM dump is still supported for checking, but the synthetic-dataset run path does not require it until subgraph scheduling needs result writeback.

## 12. DMA descriptor statistics and load range selection

The system dataset test now prints descriptor fragmentation statistics for each PE before DMA load:

```text
DMA range stats footprint ... descriptors, words, avg_words, max_words, length buckets
DMA range stats section   ... descriptors, words, avg_words, max_words, length buckets
DMA load plan ... chosen=footprint|section footprint_cost=... section_cost=...
```

Two correct load plans are built in C++:

1. **Written-word footprint ranges**: scan the SPM words actually written by the loader and merge only small gaps. This avoids transferring large zero-filled holes.
2. **Section ranges**: use explicit loader-known sections for headers, variable state slots, factor state slots, variable adjacency slots, and factor adjacency slots.

The synthetic-dataset loader uses compact per-PE sections, but factor state slots are no longer the old 8-word dim=1 shortcut.  Each factor state slot follows the RTL operand descriptor layout:

- variable state stride: 4 words per local variable.
- factor state stride: 64 words per local dim=1 factor.
- variable adjacency: prefix-sum packed two-word entries.
- factor adjacency: packed two-word entries.
- headers remain at the existing header section, while dataset payload sections start at `0x9000` in each PE SPM.

The factor state slot is four padded operand streams:

```text
static stream       = 2*E(d) + d*d words, padded to a 16-word boundary
cavity factor       = E(d) words, padded to a 16-word boundary
cavity belief       = E(d) words, padded to a 16-word boundary
old-to-other message = E(d) words, padded to a 16-word boundary
```

Current slot sizes are:

```text
dim=1: 16 + 16 + 16 + 16 = 64 words
dim=3: 32 + 16 + 16 + 16 = 80 words
dim=6: 96 + 32 + 32 + 32 = 192 words
```

The padding keeps every operand stream at the start of a 16-scalar operand beat.  This matches the current read-stream path, which is beat-addressed and does not realign odd or sub-beat descriptor bases.  For future dim=3 and dim=6 data, the loader has power-of-two state stride helpers so state base calculations can use shifts instead of general multiplication. The RTL header address calculations that used `node_id * 2` were changed to `node_id << 1`.

The PE-local SPM allocation stride and the node-header `state_words` field are
not the same quantity for factor nodes.  The allocation stride is the full
operand slot size above.  The header `state_words` field is the compact
factor-owned message payload length used by the NoC fetch response path; for
dim=1 synthetic factors this is 2 words.  For higher-dimensional compact
factor-owned messages the same field is `E(d)=d+d*(d+1)/2`, so dim=3 uses 9
words and dim=6 uses 27 words.  The system regression includes dim=3 and dim=6
remote fetch smoke cases to check that these larger payloads can be returned
through FETCH_RESPONSE and consumed from STAGING.

The test chooses the lower estimated-cost plan by default.  If footprint and section plans have equal cost, it chooses section ranges. `NOCBP_FORCE_DMA_SECTIONS=1` forces section ranges, and `NOCBP_DISABLE_DMA_SECTIONS=1` disables section ranges.

Observed 1-iteration shared-DMA load results after the full padded factor operand-stream layout:

```text
line1000:
  chosen plan: section
  footprint: 12 descriptors, 75930 words
  section:   12 descriptors, 75930 words
  DMA load: 113920 cycles
  compute:  30940 cycles

lattice1000:
  chosen plan: section
  footprint: 12 descriptors, 140422 words
  section:   12 descriptors, 140422 words
  DMA load: 210658 cycles
  compute:  47513 cycles
```

Compared with the old 8-word dim=1 shortcut, the descriptor count stays low but the transferred word count increases because every factor now reserves the full four-stream slot.  Recovering the old compact DMA word count would require either stream-base realignment support in the read path or a separate compact dim=1 factor layout.
