# GBP PE Compute / SPM / NoC Summary

本文档汇总当前 RTL 中一个 PE 负责的两件事：

1. PE 计算核心现在算什么、使用哪些主要硬件、目前 latency/throughput 大概是多少。
2. SPM 里如何构造 node/edge/state，factor/variable 各自存什么，以及 PE 之间通过 NoC 实际发送什么。

本文档描述的是当前已实现路径，不是 `10_COMPUTE_PIPELINE_SLOT_DESIGN.md` 里的完整 V1b 多 slot pipeline 目标。

---

### 0.1 Current node-id capacity

Current RTL uses 11-bit PE-local node slots:

```text
NUM_NODES_PER_PE = 2048
NODE_ID_W        = 11
VAR_NODE_BASE    = 128   -> variable slots 128..511  = 384 slots/PE
FAC_NODE_BASE    = 512   -> factor slots   512..2047 = 1536 slots/PE
```

The host/loader maps dataset global variable/factor ids into these PE-local slots before writing SPM. RTL metadata and NoC packets carry PE-local node ids plus PE coordinates; they do not carry an unbounded software global id. This is why lattice1000 directed pairwise now fits: each PE gets fewer than 1536 directed factor-message slots.

## 1. PE 计算核心

### 1.1 计算核心的位置

当前系统路径是：

```text
host / global control
  -> PE start command
  -> control subsystem scans SPM metadata
  -> local/remote dependency fetch
  -> compute_unit_wrapper
  -> gbp_compute_core
  -> writeback packer
  -> SPM writeback
  -> notification to affected neighbors
```

`gbp_compute_core` 本身不生成 SPM 地址，也不直接处理 NoC。它只接收已经流进来的 canonical Gaussian operands，并输出一条 writeback record。

SPM 地址生成、adjacency scan、local/remote 判断、remote fetch、NoC mailbox 编解码都在 compute core 外面。

当前 `compute_unit_wrapper` 的实际实现是一个 V1a 级别的 overlap 原型：

```text
SLOT_COUNT = 2
MAX_SLOT_BEATS = 128
一个 gbp_compute_core
一个 slot 可以继续接收/read operand beats，另一个 slot 交给 core replay/compute
```

这只 overlap operand fill 和 core compute。它没有在不同 node 之间同时执行
`CAVITY / LDLT / SCHUR / DAMP` 多个 compute stage，也没有复制第二套 compute core。
当前 slot payload 保存在 `compute_unit_wrapper.sv` 的寄存器数组里：

```text
slot_beat_data_r[SLOT_COUNT][MAX_SLOT_BEATS][OPERAND_STREAM_WIDTH*32]
```

按当前参数，这个数组仅数据部分就是约 8KiB。它不是
`10_COMPUTE_PIPELINE_SLOT_DESIGN.md` 里计划的 staging SRAM / SPM-reserved slot。

---

### 1.2 支持的计算类型

当前核心主要支持两类 GBP update：

#### A. Factor-to-variable message

数学上对应：

```text
A_cav = Lambda_oo_factor + Lambda_belief_o - Lambda_old_a_to_o
b_cav = eta_o_factor    + eta_belief_o    - eta_old_a_to_o

X_L = solve(A_cav, Lambda_oi)
X_e = solve(A_cav, b_cav)

Lambda_msg_raw = Lambda_ii_factor - Lambda_io * X_L
eta_msg_raw    = eta_i_factor     - Lambda_io * X_e

message_new = raw + damping * (old_msg - raw)
```

RTL stage 顺序：

```text
ST_MSG_M1_STATIC
ST_MSG_M2_CAVITY
ST_MSG_M3_RHS
ST_MSG_M4_SOLVE
ST_MSG_M5_SCHUR
ST_MSG_M6_DAMP
ST_RSP
```

当前 factor message 的 writeback payload 是 compact Gaussian：

```text
[eta words]      dim FP32
[Lambda words]   dim*(dim+1)/2 FP32, upper-triangular packed
```

即：

```text
E(dim) = dim + dim*(dim+1)/2
E(1)=2, E(3)=9, E(6)=27
```

#### B. Variable belief update

数学上对应：

```text
Lambda_belief = Lambda_prior + sum incoming Lambda_msg
eta_belief    = eta_prior    + sum incoming eta_msg
mu            = solve(Lambda_belief, eta_belief)
residual      = ||mu - mu_old||^2
```

RTL stage 顺序：

```text
ST_BEL_B1_PRIOR
ST_BEL_B2_MSG
ST_BEL_B3_ADAPT
ST_BEL_B4_SOLVE
ST_BEL_B5_RESULT
ST_RSP
```

Variable belief 的 writeback payload 是：

```text
[eta words]       dim FP32
[Lambda words]    dim*(dim+1)/2 FP32
[mu words]        dim FP32
[residual]        1 FP32
```

也就是：

```text
E(dim) + dim + 1 words
```

dim=1 时就是：

```text
state_base + 0: eta
state_base + 1: Lambda
state_base + 2: mu
state_base + 3: residual
```

---

### 1.3 当前主要计算资源

当前 RTL 里已经实现的主要资源：

| 模块 | 当前资源 | 用途 |
|------|----------|------|
| `cavity_builder` | 8 条 FP32 add/sub lane | 并行构造 `factor_o + belief_o - old_msg` |
| `packed_accumulator` | 8 条 FP32 add lane | 累加 variable prior 和 incoming messages |
| `schur_update_unit` | 3 条 FP32 FMA lane | 计算 `factor_self - L_io * solve_X` |
| `damping_unit` | 1 条 FP32 sub + 1 条 FP32 FMA | `raw + damping * (old - raw)` |
| `belief_result_builder` | 1 条 sub + 1 条 mul + 1 条 add | 计算 `mu` writeback 和 residual |
| `ldlt_solve_core` | 8 条 FMA/MAC lane + 1 条 div/reciprocal + vector add/mul | 解 `A * X = B` |

注意：

```text
SCHUR 现在是 3 条 FMA lane，不是文档计划里的 6 或 8 条。
当前也还不是 V1b 的多 slot stage-overlap pipeline。
LDLT 当前由 gbp_compute_core 内部实例化；compute_unit_wrapper 使用 EXTERNAL_LDLT_P=0。
relin/robust decode 端口存在，但当前 compute core 没有接 relinearization 或 robust scale datapath。
```

---

### 1.4 当前 latency 情况

#### 小 10-node dim=1 system test

命令：

```sh
make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
```

当前结果：

```text
completed_cmds = 10
measured_cycles = 405
throughput = 0.024691 cmd/cycle

factor latency:
  count = 5
  avg   = 147.80 cycles
  min   = 135
  max   = 199

variable latency:
  count = 5
  avg   = 118.40 cycles
  min   = 107
  max   = 164
```

这个测试只有 5 个 factor + 5 个 variable，PE 很多时间没有命令，所以它主要看单 node latency，不适合看满载 throughput。

---

#### line1000 dim=1, directed pairwise layout, 1 iteration

命令：

```sh
NOCBP_USE_DMA_LOAD=1 NOCBP_USE_GS_DMA=1 \
NOCBP_SYNTHETIC_DATASET=/tmp/line1000_1d.yaml \
NOCBP_SYNTHETIC_PAIRWISE_DIRECTED=1 \
NOCBP_DATASET_ITERS=1 \
make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
```

当前大图一轮结果以 `docs/gbp_pe/15_A_STAGE_BRINGUP_STATUS.md` 的 A-stage run 为准。
stride anchors、DMA load、GS DMA、directed pairwise 的 line1000 一轮结果是：

```text
completed_cmds = 2998
compute cycles = 45958
throughput     = 0.065233 cmd/cycle

factor phase:
  directed factor-message nodes = 1998
  cycles                        = 33108
  cycles/node                   = 16.57

variable phase:
  variable nodes = 1000
  cycles         = 12810
  cycles/node    = 12.81

compute_pipeline_busy_util avg = 99.10%
remote_fetch tx_req/rx_req     = 1998 / 1998
DMA load                       = 12 descriptors, 209824 words, 314761 cycles
MAE                            = 9.99999998 -> 9.59344753
```

这里每个 pairwise edge 被展开成两条 directed factor-message command：

```text
edge(src,dst) -> factor message f->dst, eliminating src
edge(src,dst) -> factor message f->src, eliminating dst
```

所以 line1000 的 `F=999` 会产生 `1998` 条 factor-message command。每条 directed factor node 只拥有一条输出 message，因此 consumer adjacency 的 `msg_slot` 必须为 0。之前把 target variable 的邻接序号写进 `msg_slot` 会导致同一个 variable 有多条 remote message 时读错 factor state offset。

这个测试验证 pairwise Schur 公式和 remote fetch。现在 C++ loader 会读取 synthetic dataset 里的 `anchors` 字段，并把 anchor contribution 写成 variable 的固定 prior：

```text
prior_eta += precision * measurement
prior_lam += precision
```

未被 anchor 约束的 variable 固定 prior 为 0。`mu_old/current estimate` 仍然初始化为 dataset 的 `initial` 值，所以初始 MAE 仍然反映 `initial - ground_truth`。如果某个 variable 在前几轮还没有收到可观测信息，RTL solve 可能产生 non-finite `mu`；C++ convergence 统计在这种情况下继续使用 initial value 计算 MAE，避免把尚未传播到 anchor 信息的 node 记成 NaN。


#### Current directed pairwise capacity validation after 11-bit node ids

After increasing `NUM_NODES_PER_PE` to 2048 and fixing the NoC response-done payload width, these one-iteration directed pairwise dataset runs pass:

```text
line1000:    V=1000 F=999  directed factor nodes=1998  PASS
lattice1000: V=992  F=1921 directed factor nodes=3842  PASS
```

The current limiting count is no longer 10-bit node id space.  The current RTL package parameters are:

```text
TOTAL_SPM_BYTES   = 1 MiB total target SPM
TARGET_NUM_PE     = 16
SPM_BYTES_PER_PE  = 64 KiB
SPM_WORDS_PER_PE  = 16K 32-bit words
SPM_ADDR_W        = 14
```

Runtime staging is placed at the top of the per-PE SPM address space:

```text
STAGING_ENTRY_WORDS = 64
STAGING_ENTRIES     = 64
STAGING_REGION      = 4096 words
STAGING_BASE_WORD   = SPM_WORDS_PER_PE - 4096 = 0x3000
staging range       = 0x3000 .. 0x3fff
```

Dataset sections must not overlap this range because remote fetch responses write there during runtime.
The C++ loader/DMA model can print aggregate section and DMA word counts across all PEs; those numbers should not be confused with the 14-bit per-PE RTL SPM word address space.

#### Historical note: old one-neighbor synthetic convergence runs


> 注意：下面 50/100 轮数据来自旧的 one-neighbor synthetic construction，不是 `vars:[src,dst]` pairwise graph。旧 construction 把每个 factor 当成只指向一个 target variable 的 anchor-like message，因此能看到 MAE 下降；它不能作为 pairwise line/lattice 正确性的证据。新的 pairwise-directed dataset path 需要 `NOCBP_SYNTHETIC_PAIRWISE_DIRECTED=1`。在 `NUM_NODES_PER_PE=2048` / `NODE_ID_W=11` 后，line1000 和 lattice1000 的 directed factor-message nodes 都可以放进当前 4 PE local slot 容量。

命令口径：

```sh
NOCBP_USE_DMA_LOAD=1 NOCBP_USE_GS_DMA=1 \
NOCBP_SYNTHETIC_DATASET=/tmp/line1000_1d.yaml \
NOCBP_DATASET_ITERS=50 \
NOCBP_REMOTE_FACTORS=1 \
make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run

NOCBP_USE_DMA_LOAD=1 NOCBP_USE_GS_DMA=1 \
NOCBP_SYNTHETIC_DATASET=/tmp/lattice1000_1d.yaml \
NOCBP_DATASET_ITERS=50 \
NOCBP_REMOTE_FACTORS=1 \
make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
```

50 轮和 100 轮都能通过，MAE 稳定下降；100 轮已经非常接近 `MAE < 0.1`，但还差约 `6e-4`：

| dataset | V | F | initial MAE | iter10 | iter20 | iter50 | iter100 |
|---------|---:|---:|------------:|-------:|-------:|-------:|--------:|
| line1000 | 1000 | 999 | 9.99999998 | 0.91054180 | 0.47771058 | 0.19764285 | 0.10058991 |
| lattice1000 | 992 | 1921 | 9.99999997 | 0.91055638 | 0.47772651 | 0.19765812 | 0.10060556 |

line1000 100 轮性能：

```text
total_cycles         = 3094000
cycles/iteration     = 30940.00
completed_cmds       = 199800
throughput           = 0.064577 cmd/cycle

factor nodes         = 99900
factor cycles        = 1633550
factor cycles/node   = 16.35
factor avg latency   = 134.16

variable nodes       = 99900
variable cycles      = 1456450
variable cycles/node = 14.58
variable avg latency = 122.99

compute busy util avg = 99.60%
```

lattice1000 100 轮性能：

```text
total_cycles         = 4751202
cycles/iteration     = 47512.02
completed_cmds       = 291200
throughput           = 0.061290 cmd/cycle

factor nodes         = 192100
factor cycles        = 3182303
factor cycles/node   = 16.57
factor avg latency   = 134.10

variable nodes       = 99100
variable cycles      = 1564899
variable cycles/node = 15.79
variable avg latency = 132.38

compute busy util avg = 98.61%
per-PE busy util      = [95.10%, 99.78%, 99.79%, 99.78%]
```

line1000 / lattice1000 的满载 throughput 接近：

```text
~0.061 to 0.065 completed compute command / cycle
```

也就是 system 侧大约每 15.5 到 16.3 cycle 完成一个 factor 或 variable command。这里仍然是 4 个 PE 并行后的 system throughput，不是单 node latency。

---

### 1.5 dim=1 stage breakdown

line1000 一轮的 C++ performance counter 显示：

#### Factor core

```text
factor total sampled core cycles = 65172

ST_IDLE       2235    3.43%
ST_RSP        1998    3.07%
MSG_STATIC    2997    4.60%
MSG_CAVITY   12987   19.93%
MSG_RHS        999    1.53%
MSG_SOLVE    27972   42.92%
MSG_SCHUR     6993   10.73%
MSG_DAMP      8991   13.80%
```

Factor 主要时间仍在：

```text
MSG_SOLVE  42.92%
MSG_CAVITY 19.93%
MSG_DAMP   13.80%
MSG_SCHUR  10.73%
```

#### Variable core

```text
variable total sampled core cycles = 58109

ST_IDLE       2165    3.73%
ST_RSP        1998    3.44%
BEL_PRIOR     1998    3.44%
BEL_MSG       6993   12.03%
BEL_ADAPT     1998    3.44%
BEL_SOLVE    27972   48.14%
BEL_RESULT   14985   25.79%
```

Variable 主要时间在：

```text
BEL_SOLVE   48.14%
BEL_RESULT  25.79%
BEL_MSG     12.03%
```

---

### 1.6 dim=3 / dim=6 latency 口径

当前 system-level 长跑主要是 dim=1 synthetic line/lattice。

对 dim=3/dim=6，当前硬件支持 packed Gaussian format 和 LDLT solve 路径，但 system-level dataset 还没有长期稳定跑出和 line1000 同等级的完整统计。因此这里先给结构性判断：

```text
dim=3:
  compact message E(3)=9
  non-LDLT stage 比 dim=6 小很多
  主要看 LDLT 和 SPM stream 开销

dim=6:
  compact message E(6)=27
  factor/variable 非 LDLT stage 变重
  LDLT 和 SPM/staging fill 仍然可能是主瓶颈
```

`09_LDLT_V1_OPTIMIZATION.md` 里记录过历史 dim=6 LDLT-only 情况：

```text
旧 V0 dim=6,nrhs=7 LDLT 约 900~1000 cycles
目标 V1 优化方向是 200~400 cycles
```

当前已经做了：

```text
1. reciprocal reuse
2. RHS/vector parallel solve
3. fixed dim scheduling 的一部分
4. 8-lane FMA/MAC cluster
```

但是 PE-level dim=6 end-to-end latency 还需要单独 test 来给最终数字。

---

## 2. SPM 构造

### 2.1 SPM 中的主要区域

每个 PE 的 SPM 里放：

```text
1. NodeHeader
   每个本地 node 一条 header。

2. Forward adjacency list
   每个本地 node 的邻居列表。

3. Reverse index
   收到 notification 后，用 source node id 找到本 PE 上受影响的 consumer nodes。

4. STATE
   variable belief 或 factor-owned message/factor data。

5. STAGING
   remote fetch response 暂存区域。
```

DMA load 只负责把 host/DRAM 中已经排好的 SPM image 搬进每个 PE 的 SPM。DMA 不理解 node/factor/edge 的含义。

---

### 2.2 NodeHeader

每个本地 node 有一个 header。当前 system test 里 header 地址是：

```text
header_addr = node_id * 2
```

header packed fields use the current `gbp_pkg.sv` widths:

```text
NODE_ID_W     = 11
DOF_W         = 4
ADJ_COUNT_W   = 4
SPM_ADDR_W    = 14
STATE_WORDS_W = 9

node_id       [10:0]
dof           [14:11]
adj_count     [18:15]
adj_base      [32:19]
state_base    [46:33]
state_words   [55:47]
```

含义：

| 字段 | 含义 |
|------|------|
| `node_id` | PE-local node id |
| `dof` | node dimension，当前 synthetic 先用 1 |
| `adj_count` | 邻居数量 |
| `adj_base` | forward adjacency list 起始 word address |
| `state_base` | node 的 STATE block 起始 word address |
| `state_words` | STATE block word 数 |

当前 C++ loader 使用 PE-local node id：

```text
variable node_id = 128 + local_variable_index_on_this_PE
factor   node_id = 512 + local_factor_index_on_this_PE
```

全局 graph id 保留在 C++ loader/golden model 里。写 SPM 前，loader 已经把全局 id 映射成目标 PE 上的 local node id。

---

### 2.3 Forward adjacency entry

每条 adjacency entry 说明当前 node 的一个邻居在哪里，以及读这个邻居时需要什么信息。

当前 packed fields use the current package widths:

```text
NODE_ID_W   = 11
X_CORD_W    = 6
Y_CORD_W    = 5
DOF_W       = 4
ADJ_COUNT_W = 4

neighbor_id      [10:0]
neighbor_x       [16:11]
neighbor_y       [21:17]
neighbor_dof     [25:22]
msg_slot         [29:26]
```

含义：

| 字段 | 含义 |
|------|------|
| `neighbor_id` | 邻居在 owner PE 内的 local node id |
| `neighbor_x/y` | 邻居所在 PE 的 NoC 坐标 |
| `neighbor_dof` | 邻居 dimension |
| `msg_slot` | consumer 侧用于区分同一 consumer 的不同 incoming edge |

当前测试里 local/remote 不单独存一个 bit，而是由坐标判断：

```text
neighbor_x/y == this PE x/y => local
otherwise                   => remote
```

---

### 2.4 Variable node STATE

Variable node STATE 保存当前 belief 和上一次 `mu`。

通用 dim=d 布局：

```text
state_base + 0 ... d-1:
  eta[d]

state_base + d ... d + P(d)-1:
  Lambda upper-triangular packed, P(d)=d*(d+1)/2

state_base + E(d) ... E(d)+d-1:
  mu[d]

state_base + E(d)+d:
  residual
```

dim=1 时：

```text
state_base + 0: eta
state_base + 1: Lambda
state_base + 2: mu
state_base + 3: residual
```

Variable update 时，variable 不保存每条 incoming factor message 的永久副本。它在执行时根据 adjacency list 逐条读取邻居 factor 的 message：

```text
belief = prior/current belief + sum incoming factor-owned messages
```

如果邻居 factor 在远端 PE，则先通过 NoC fetch 到本地 STAGING，再由 variable compute 消费。

---

### 2.5 Factor node STATE

Factor node STATE 的核心原则是：

```text
factor 计算出来的 factor->variable message 写回 factor 自己的 STATE 区域。
variable 后续通过 adjacency 指向这个 factor，再去读取这个 factor-owned message。
```

也就是说，factor 计算完成后不会把 payload 直接写进 variable 的 STATE。

当前 dim=1 synthetic test 中，factor STATE 主要使用：

```text
state_base + 0: factor-owned outgoing message eta
state_base + 1: factor-owned outgoing message Lambda
state_base + 2 ...:
  factor input / old message / cavity operands
```

Factor input follows the same padded operand-stream layout for dim=1/3/6:

```text
static stream        at state_base + 0
cavity factor stream at state_base + static_stride
cavity belief stream at state_base + static_stride + stream_stride
old-to-other stream  at state_base + static_stride + 2*stream_stride
```

where `static_stride` and `stream_stride` are 16-word aligned.  Current slot
sizes are 64 words for dim=1, 80 words for dim=3, and 192 words for dim=6.

通用 factor 设计中，factor STATE 应该按 edge 保存 factor-owned messages：

```text
state_base
  [message_0]  E(dof_0) words
  [message_1]  E(dof_1) words
  ...
  [message_k]  E(dof_k) words
  [measurement]
  [Jacobian]
```

当前 directed-pairwise synthetic path 是一条 directed factor-message command 只给一个 target variable 产生一条 message，所以 message 位于该 directed factor node 的 `state_base + 0`。consumer adjacency 也必须使用 `msg_slot=0`；不同 target variable 的邻接序号不能写进这里。

后续支持真正 binary factor / BA factor 时，需要把：

```text
target endpoint
other endpoint
old message
measurement
Jacobian
```

完整线性化后写入 factor STATE，并按 `msg_slot` 或 edge offset 选择写回哪条 factor-owned message。

---

### 2.6 Reverse index

Reverse index 用于 notification。

当 PE 收到：

```text
source node S updated
```

它需要知道：

```text
本 PE 上哪些 local nodes 依赖 S？
```

因此 SPM 里有 reverse index：

```text
source_node_id -> affected local node list
```

当前 2PE remote dependency test 中，C++ loader 会写入：

```text
RevKeyHash
RevHeader
RevEntryArray
```

这样 PE1 收到 PE0 factor 的 notification 后，可以找到 PE1 上受影响的 variable node。

---

### 2.7 STAGING

STAGING 用于远端数据。

当 consumer node 的 adjacency 指向 remote neighbor 时：

```text
1. consumer PE 发 FETCH_REQUEST 到 producer PE
2. producer PE 读取 producer node 的 STATE
3. producer PE 通过 NoC 返回 FETCH_RESPONSE data
4. consumer PE 把 response 写入本地 STAGING
5. compute 从 STAGING 读 operand
```

当前实现里，STAGING 是 remote source state 的暂存，不是 variable 的永久 message table。

重复请求同一个 remote source 时，可以复用同一份 staged state；不同 consumer 是否复用由 scoreboard/prefetcher 的 tag table 决定。

---

## 3. NoC 上传输什么

### 3.1 NoC 不直接传完整 compute command

PE 间 NoC 不传：

```text
1. Host start command
2. 完整 SPM image
3. 完整 factor graph
4. 直接写 variable belief 的 payload
```

这些由 host/DMA/SPM 初始化处理。

PE 间 NoC 传的是 GBP runtime dependency 相关的 mailbox stores。

---

### 3.2 Notification

当一个 node 计算完成并写回自己的 STATE 后，writeback/controller 会给受影响邻居发送 notification。

Notification 表达的是：

```text
source node 已更新，你可能需要重新计算。
```

Notification 里核心信息是 source node identity 和 source PE 坐标。它不是 Gaussian payload。

收到 notification 的 PE 使用 reverse index：

```text
source node id -> affected local consumer nodes
```

然后把这些 local consumer nodes 标记为可调度或 pending。

---

### 3.3 Fetch request

当一个 consumer node 需要 remote neighbor 的 state/message 时，它发 FETCH_REQUEST。

FETCH_REQUEST 表达的是：

```text
请把 source node 的 STATE 发给我。
```

请求里需要：

```text
target/source node_id
requester PE x/y
必要的 tag/store index
```

producer PE 收到 request 后：

```text
1. 查 source node 的 NodeHeader
2. 得到 state_base/state_words
3. 从本地 SPM 读取 source node STATE
4. 通过 NoC 返回 response data
```

---

### 3.4 Fetch response

FETCH_RESPONSE 是真正携带 payload 的 NoC 消息。

payload 是 producer node 的 compact STATE words。对于当前最常见的 dim=1 factor message：

```text
word0 = eta
word1 = Lambda
```

对于 variable belief 或更高维 message，则是：

```text
eta + packed Lambda + optional mu/residual
```

response collector 收到 data 后写入本地 STAGING。

当前 `response_collector` 把 32-bit NoC flit 组装成 64-bit SPM write beat，
然后写入 STAGING。`STATE_WORDS_W` 现在是 9 bit，但当前
`response_collector` 的内部 write-beat FIFO 深度仍是 32。也就是说，当前
fetch response 的实际安全 payload 应保持在最多 32 个 64-bit write beat 内。
这覆盖 dim=6 compact Gaussian message：

```text
E(6) = 6 + 6*7/2 = 27 FP32 words
ceil(27/2) = 14 64-bit write beats
```

如果以后真的要通过 fetch response 返回接近 `STATE_WORDS_W` 上限的 511-word
state block，需要扩大 response collector FIFO 或改成流式写 STAGING。

---

### 3.5 Done / response done

FETCH_RESPONSE data 之后会有 done 标记，表示本次 response stream 完成。

consumer PE 只有在 required remote operands 到齐后，才会启动 compute。

---

## 4. Factor / Variable 在本地和远端时的行为

### 4.1 Local dependency

如果 factor 和 variable 在同一个 PE：

```text
factor compute:
  写 factor 自己的 STATE message slot

variable compute:
  直接从同 PE SPM 读取 factor STATE message
```

不需要 NoC payload。

---

### 4.2 Remote dependency

如果 factor 和 variable 在不同 PE：

```text
factor PE:
  factor compute 完成
  写 factor 自己的 STATE
  发 notification 给 variable PE

variable PE:
  收到 notification
  reverse index 找到受影响 variable
  variable 调度时发现邻居 factor 是 remote
  发 FETCH_REQUEST 到 factor PE
  收 FETCH_RESPONSE 到 STAGING
  compute 从 STAGING 消费 factor message
```

关键点：

```text
factor-owned message 的 owner 是 factor 所在 PE。
remote variable 不永久保存这条 message，只在需要计算时 fetch/stage。
```

---

## 5. 当前 system test 中的实际 SPM 构造

### 5.1 small 10-node test

每个 pair 包含：

```text
factor node
variable node
factor -> variable adjacency
variable -> factor adjacency
```

factor node：

```text
node_id     = 512 + local factor index
state_base  = factor_input_base
state_words = 2 for dim=1 fetch payload
```

`state_base` points to the 64-word dim=1 factor operand slot in the current
test layout.  The header `state_words` field is kept as the compact outgoing
message length because the NoC fetch path uses it to return factor-owned
message payloads to remote consumers.

variable node：

```text
node_id     = 128 或测试指定 id
state_base  = variable_state_base
state_words = 4 for dim=1
```

执行顺序：

```text
1. start all factor nodes
2. factor writes factor-owned message at factor STATE
3. wait phase gap
4. start all variable nodes
5. variable reads factor-owned messages and updates variable STATE
```

---

### 5.2 line1000 dim=1 directed-pairwise synthetic dataset

loader 做的事情：

```text
1. 将 global variable/factor 分配到 4 个 PE
2. 给每个 PE 内的 variable/factor 分配 local node_id
3. 写 NodeHeader
4. 写 adjacency entry
5. 写 variable initial belief
6. 写 factor-owned initial message/input
7. 可选：通过 DMA load 把 host-side SPM image 搬进 PE SPM
```

当前 node id 分配：

```text
variable local id: 128 + local_idx
factor   local id: 512 + local_idx
```

`NOCBP_SYNTHETIC_PAIRWISE_DIRECTED=1` 时，每条 input edge 展开成两个 directed factor-message nodes。directed factor 放在被消元 variable 所在 PE 上，使 factor CAV_BELIEF 从 adjacency entry 0 读取该 variable 的当前 belief；target variable 通过 adjacency remote fetch 读取 factor-owned message。

### 5.3 dim=3 / dim=6 remote smoke

system regression 还包含四个高维 remote fetch smoke：

```text
dim=3: PE0 factor -> PE1 variable, payload E(3)=9 words
dim=6: PE0 factor -> PE1 variable, payload E(6)=27 words
每个 dim 各跑一组 L_io=0 和一组 nonzero diagonal L_io
```

这些用例使用完整 factor operand stream 布局。`L_io=0` 版本用于覆盖
payload 搬运；nonzero `L_io` 版本用于覆盖高维 Schur 路径：

```text
eta    = [1, 2, ..., dim]
Lambda = I - L_io * inv(2I) * L_io^T
```

variable 端 prior 为：

```text
eta    = 0
Lambda = I
mu_old = 0
```

remote fetch 到达后，variable belief 的期望结果是：

```text
eta    = [1, 2, ..., dim]
Lambda = I + factor_message_Lambda
mu     = inv(Lambda) * eta
```

这些用例主要覆盖：

```text
1. dim=3/dim=6 compact payload 经 NoC FETCH_RESPONSE 返回；
2. response_collector 能完整写入 9/27 word payload；
3. variable 能从 STAGING 消费 remote message；
4. dim=3/dim=6 factor Schur、variable solve/writeback 在 system-level 路径可用。
```

---

## 6. 当前 DMA 相关说明

DMA 和 NoC 是两条不同路径：

```text
DMA:
  DRAM <-> PE SPM
  用于加载初始 SPM image 和 dump 结果
  不走 NoC

NoC:
  PE <-> PE runtime dependency
  notification / fetch request / fetch response
```

当前 system test 已支持：

```text
NOCBP_USE_DMA_LOAD=1:
  C++ DRAM BFM -> DMA -> PE SPM

NOCBP_USE_DMA_DUMP=1:
  PE SPM -> DMA -> C++ DRAM BFM -> verify
```

line1000 dim=1 directed-pairwise 一轮观察到：

```text
DMA load:
  descriptors = 12
  words       = 209824
  cycles      = 314761

compute:
  cycles      = 45958
```

lattice1000 dim=1 directed-pairwise 一轮观察到：

```text
DMA load:
  descriptors = 16
  words       = 371824
  cycles      = 557769

compute:
  cycles      = 80580
```

DMA descriptor 目前由 C++ testbench 下发。后续需要接到真正的 Global Scheduler。

### 6.1 Current directed-pairwise baseline table

The table below is the current practical baseline for speed work.  It uses the real directed pairwise path, factor-owned messages, remote fetch, and C++ golden checks.

| dataset | anchors | iters | initial MAE | final/best MAE | compute cycles/iter | factor cycles/iter | variable cycles/iter | DMA desc | DMA words | DMA cycles |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| line1000 | 17 stride64 | 1 | 9.99999998 | 9.59344753 | 45958 | 33108 | 12810 | 12 | 209824 | 314761 |
| lattice1000 | 17 stride64 | 1 | 9.99999997 | 9.54859522 | 80580 | 63822 | 16718 | 16 | 371824 | 557769 |
| line1000 | 17 stride64 | 5 | 9.99999998 | 8.28152058 | 46132 | 33039 | 13053 | 12 | 209824 | 314761 |
| lattice1000 | 17 stride64 | 3 | 9.99999997 | 8.82220116 | 80653 | 63801 | 16812 | 16 | 371824 | 557769 |

Notes:

- DMA numbers are for section load through the current C++ GS DMA path.
- The stride64 rows use the same graph and message path; only the dataset has more fixed priors.
- For compute-only profiling, omit `NOCBP_USE_DMA_LOAD`; for load+compute end-to-end profiling, include it.
- The current speed target should compare against `compute cycles/iter`, not DMA cycles, unless the experiment is about load path performance.

### 6.2 DMA section utilization

The system test can print per-section nonzero-word statistics with:

```sh
NOCBP_DMA_SECTION_VERBOSE=1
```

For line1000 stride64, the section load has only about 10% nonzero words:

```text
PE0:
  var_headers        words=500   nonzero=500   nonzero_pct=100.00%
  factor_headers     words=1000  nonzero=1000  nonzero_pct=100.00%
  var_state_d1       words=8000  nonzero=327   nonzero_pct=4.09%
  factor_state_d1    words=40000 nonzero=2500  nonzero_pct=6.25%
  var_adjacency      words=998   nonzero=499   nonzero_pct=50.00%
  factor_adjacency   words=2000  nonzero=500   nonzero_pct=25.00%
  total              words=52498 nonzero=5326  nonzero_pct=10.15%
```

The same pattern holds for the other PEs.  The dominant DMA traffic is not headers or adjacency; it is zero/padding in fixed-stride state sections:

```text
variable state stride = 32 words, mostly zeros for dim=1
factor state stride   = 80 words, mostly zeros for dim=1
```

This means the next DMA optimization should not simply switch back to sparse footprint descriptors, because that creates hundreds of tiny descriptors.  The useful choices are:

1. Add a clear/fill operation for SPM ranges, then DMA only nonzero state fields.
2. Change the dim=1 synthetic state layout so hot fields are stored more densely.
3. Keep section DMA as the simple baseline and focus first on compute cycles.

Without a clear/fill operation or a denser state layout, skipping zero words would rely on SPM already being zero and would not be a safe hardware load protocol.

The C++ testbench has an experiment mode to estimate this tradeoff:

```sh
NOCBP_DMA_NONZERO_AFTER_CLEAR=1
NOCBP_DMA_NONZERO_MAX_GAP=<words>
```

This mode assumes the target SPM has already been cleared to zero, then DMA only transfers nonzero loader words while merging gaps up to `NOCBP_DMA_NONZERO_MAX_GAP`.  This is not the default hardware-facing load protocol; it is a measurement of what an SPM clear/fill path could make possible.

Observed results:

```text
line1000 stride64:
  default section DMA:
    desc=12   words=209824 cycles=314761
  nonzero-after-clear, gap=16:
    desc=2990 words=56476  cycles=90695

lattice1000 stride64:
  default section DMA:
    desc=16   words=371824 cycles=557769
  nonzero-after-clear, gap=32:
    desc=3854 words=133516 cycles=207983
```

The tradeoff is clear:

```text
words/cycles drop by about 2.8x~3.5x,
but descriptor count grows from O(10) to O(3000~4000).
```

So this path is only attractive if the DMA descriptor table and descriptor issue path are designed for thousands of descriptors, or if the loader can produce a smaller number of dense sections after changing the dim=1 state layout.

---

## 7. 当前结论

1. **PE compute 已经能跑通 factor phase + variable phase。**
   dim=1 directed-pairwise synthetic line1000/lattice1000 路径已经能跑一轮并用 C++ golden 检查 factor message 和 variable belief。加入 dataset anchor 后，一轮 MAE 已经开始下降：

   ```text
   line1000 stride64:    initial MAE 9.99999998 -> iter1 MAE 9.59344753
   lattice1000 stride64: initial MAE 9.99999997 -> iter1 MAE 9.54859522
   ```

line100 20 轮也已经验证 MAE 持续下降：

```text
line100: initial MAE 9.99999981 -> iter20 MAE 8.77762770
```

`generate_synthetic_1d_dataset.py` 默认仍然只生成第 0 个 variable 的 anchor。为了缩短 1000-node 回归时间，工具也支持生成多个 anchor：

```sh
python3 nocbp_verilator/tests/tools/generate_synthetic_1d_dataset.py \
  --preset line1000 \
  --anchor-mode stride \
  --anchor-stride 64 \
  --output /tmp/nocgbp_line1000_stride64.json
```

`--anchor-mode stride --anchor-stride 64` 的 line1000 5 轮观察到：

```text
anchors=17
initial MAE = 9.99999998
iter1 MAE   = 9.59344753
iter2 MAE   = 9.29787439
iter3 MAE   = 8.91129075
iter4 MAE   = 8.53633292
iter5 MAE   = 8.28152058
cycles/iteration ≈ 46132
```

同样配置下的 lattice1000 3 轮观察到：

```text
anchors=17
initial MAE = 9.99999997
iter1 MAE   = 9.54859522
iter2 MAE   = 9.18252454
iter3 MAE   = 8.82220116
cycles/iteration ≈ 80653

factor_total:
  nodes=11526
  cycles=191403
  cycles/node=16.61

variable_total:
  nodes=2976
  cycles=50435
  cycles/node=16.95
```

这不是改变 RTL 计算语义，只是让 synthetic dataset 里有更多固定 prior，便于在较少迭代内观察大图收敛趋势。单 anchor 的 line1000 仍然可用，但需要更多轮才能把 anchor 信息传播到整条链。

   另外，small system regression 已经包含一个 scalar pairwise Gaussian 覆盖：

   ```text
   V128 <- F600
   V129 <- F601
   ```

   这两个 directed factor-message command 使用非零 `L_io`，factor 输出通过 remote fetch 被 consumer variable 消费，并用 C++ golden 检查 Schur update 和 belief accumulation。

2. **Factor message 当前写回 factor 自己的 STATE。**
   Variable 不应该直接拥有 factor 的 output payload；variable 通过 adjacency 读取 factor-owned message。

3. **NoC notification 不传 Gaussian payload。**
   它只通知 dependency 发生变化。真正 payload 通过 FETCH_RESPONSE 返回。

4. **Remote payload 的本地落点是 STAGING。**
   STAGING 是 fetch response 的临时存放处，不是 variable 的永久 message storage。

5. **当前 PE 满载后 throughput 主要受 compute command latency/II 限制。**
   line1000 一轮中 PE busy 接近 100%；把 per-node start 改成 PE-local range start 后，host issue wave 数减少，但 compute cycle 数基本不变。

6. **dim=6 的最终数字还需要单独 system-level benchmark。**
   当前文档给出的是结构和已验证 dim=1 数字；dim=3/6 需要后续用对应 dataset 或专门 test 测量。

---

## 8. Current compute breakdown baseline

This section records the current measured compute breakdown for the real directed-pairwise path.  The numbers are from the C++ system test counters; no RTL display statements are used.

### 8.1 line1000 stride64, dim=1, 1 iteration

Command shape:

```sh
NOCBP_SYNTHETIC_DATASET=/tmp/nocgbp_line1000_stride64.json \
NOCBP_SYNTHETIC_PAIRWISE_DIRECTED=1 \
NOCBP_DATASET_ITERS=1 \
make -C nocbp_verilator LEVEL=system TEST=mesh_small_gbp_10node VERILATOR_WARNINGS=none run
```

Top-level result:

```text
compute cycles = 45958
factor_cycles  = 33108
variable_cycles= 12810
MAE: 9.99999998 -> 9.59344753
compute_pipeline_busy_util avg = 99.10%
SPM read valid/fire/stall = 96914 / 76930 / 19984
remote_fetch tx_req/rx_req = 1998 / 1998
```

Factor core state breakdown:

| state | cycles | pct |
|---|---:|---:|
| MSG_STATIC | 5994 | 4.56% |
| MSG_CAVITY | 25974 | 19.78% |
| MSG_RHS | 1998 | 1.52% |
| MSG_SOLVE | 55944 | 42.61% |
| MSG_SCHUR | 13986 | 10.65% |
| MSG_DAMP | 17982 | 13.69% |

Factor path conclusion:

```text
MSG_SOLVE is the largest single part.
CAVITY + SCHUR + DAMP together are also significant.
SPM read stalls are visible in CAVITY/SOLVE/SCHUR, but the main first-order target remains factor solve and factor stream work.
```

Variable core state breakdown:

| state | cycles | pct |
|---|---:|---:|
| BEL_PRIOR | 2000 | 3.93% |
| BEL_MSG | 11990 | 23.57% |
| BEL_ADAPT | 2000 | 3.93% |
| BEL_SOLVE | 15637 | 30.74% |
| BEL_RESULT | 15000 | 29.49% |

Variable path conclusion:

```text
BEL_SOLVE and BEL_RESULT are similar size.
BEL_MSG is the next largest part and scales with degree/message count.
```

### 8.2 lattice1000 stride64, dim=1, 3 iterations

Top-level result:

```text
compute cycles/iteration = 80652.67
factor cycles/iteration  ≈ 63801
variable cycles/iteration≈ 16812
MAE: 9.99999997 -> 8.82220116 after 3 iterations
compute_pipeline_busy_util avg = 98.14%
SPM read valid/fire/stall = 526965 / 424242 / 102723
remote_fetch tx_req/rx_req = 5722 / 5722
```

Factor core state breakdown over 3 iterations:

| state | cycles | pct |
|---|---:|---:|
| MSG_STATIC | 34578 | 4.60% |
| MSG_CAVITY | 149838 | 19.95% |
| MSG_RHS | 11526 | 1.53% |
| MSG_SOLVE | 322728 | 42.96% |
| MSG_SCHUR | 80682 | 10.74% |
| MSG_DAMP | 103734 | 13.81% |

Variable core state breakdown over 3 iterations:

| state | cycles | pct |
|---|---:|---:|
| BEL_PRIOR | 5952 | 3.00% |
| BEL_MSG | 63582 | 32.00% |
| BEL_ADAPT | 5952 | 3.00% |
| BEL_SOLVE | 47929 | 24.12% |
| BEL_RESULT | 44640 | 22.47% |

Lattice has higher variable BEL_MSG share than line because average degree is higher.

### 8.3 dim=3/dim=6 directed-pairwise remote smoke/perf

The default system regression now prints small dim=3/dim=6 directed-pairwise remote timings:

```text
dim=3, L_io=0:
  factor_cycles=359 variable_cycles=289 total=648

dim=3, nonzero L_io:
  factor_cycles=359 variable_cycles=292 total=651

dim=6, L_io=0:
  factor_cycles=946 variable_cycles=638 total=1584

dim=6, nonzero L_io:
  factor_cycles=946 variable_cycles=638 total=1584
```

These are one factor node plus one variable node remote smoke tests, not full 1000-node datasets.  They prove the full message payload widths are exercised:

```text
dim=3 message payload = 9 FP32 words
dim=6 message payload = 27 FP32 words
```

The dim=6 smoke latency is much larger than dim=1, as expected.  Before running dim=6 large datasets, the next useful step is to decide whether to optimize LDLT/factor solve or accept this cost for small subgraphs.
