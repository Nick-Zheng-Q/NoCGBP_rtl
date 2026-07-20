package gbp_pkg;

  // ============================================================
  // New Architecture Parameters (June 2026 unified spec)
  // Source of truth for all GBP PE modules.
  // ============================================================

  // -- SPM physical parameters --
  // The chip-level SPM budget is 1 MiB total.  It is partitioned across
  // the target PE array, so a 16-PE configuration has 64 KiB per PE.
  parameter int unsigned TOTAL_SPM_BYTES  = 1048576;   // 1 MiB total SPM
  parameter int unsigned TARGET_NUM_PE    = 16;        // target PE count sharing TOTAL_SPM_BYTES
  parameter int unsigned SPM_BYTES_PER_PE = TOTAL_SPM_BYTES / TARGET_NUM_PE; // 64 KiB for 16 PE
  parameter int unsigned NUM_BANKS        = 8;         // 8 banks per PE
  parameter int unsigned WORD_BYTES       = 4;         // 32-bit word
  parameter int unsigned BEAT_BYTES       = 8;         // 64-bit SPM beat
  parameter int unsigned BEAT_BITS        = BEAT_BYTES * 8; // 64

  // -- Address widths (word address) --
  parameter int unsigned SPM_WORDS_PER_PE = SPM_BYTES_PER_PE / WORD_BYTES; // 16K words for 64 KiB
  parameter int unsigned SPM_ADDR_W = $clog2(SPM_WORDS_PER_PE); // 14 for 64 KiB/PE
  parameter int unsigned ROW_ADDR_W = $clog2(SPM_BYTES_PER_PE / NUM_BANKS / BEAT_BYTES); // 10 for 8 KiB/bank
  parameter int unsigned BANK_ID_W  = $clog2(NUM_BANKS); // 3

  // -- Graph / node parameters --
  parameter int unsigned NUM_NODES_PER_PE = 2048;
  parameter int unsigned NODE_ID_W        = $clog2(NUM_NODES_PER_PE); // 11
  parameter int unsigned VAR_NODE_BASE    = 128;
  parameter int unsigned FAC_NODE_BASE    = 512;
  parameter int unsigned LOCAL_VAR_CAP    = FAC_NODE_BASE - VAR_NODE_BASE;
  parameter int unsigned LOCAL_FAC_CAP    = NUM_NODES_PER_PE - FAC_NODE_BASE;
  // Compatibility limit for the old command ports that still carry an array
  // of neighbors.  Do not increase this value to support high-degree nodes;
  // those paths must consume the adjacency stream instead.
  parameter int unsigned MAX_ADJ_COUNT    = 8;
  parameter int unsigned ADJ_COUNT_W      = 4;
  // Node headers and streaming adjacency counters support degrees up to 2047.
  parameter int unsigned NODE_ADJ_COUNT_W = 11;
  parameter int unsigned DOF_W            = 4;
  parameter int unsigned STATE_WORDS_W    = 9;  // max 512 words per state block

  // -- Data width --
  parameter int unsigned FP32_W    = 32;
  parameter int unsigned WSTRB_W   = BEAT_BYTES; // 8 (byte mask per beat)
  parameter int unsigned NOC_DATA_W = 32;

  // -- Reverse CSR parameters --
  parameter int unsigned REV_ID_W    = NODE_ID_W;  // max unique neighbors = NUM_NODES
  parameter int unsigned REV_LEN_W   = NODE_ID_W;  // max affected nodes per neighbor
  parameter int unsigned EDGE_IDX_W  = NODE_ID_W;  // max edges in FwdEdgeArray
  parameter int unsigned REV_KEY_ENTRIES = 1024;   // hash table size (power of 2)
  parameter int unsigned REV_MAX_KEYS    = 576;    // exact BA map peaks at 533/1024 entries
  parameter int unsigned REV_MAX_PROBE   = 32;     // max linear probes

  // -- Fetch / scoreboard parameters --
  parameter int unsigned SCOREBOARD_DEPTH = 64;
  parameter int unsigned TXN_ID_W         = $clog2(SCOREBOARD_DEPTH); // 6
  parameter int unsigned FETCH_SERVER_MAX_PER_CYCLE = 1;
  // Largest remote record is the 33-word BA camera snapshot. Round it to one
  // complete 64-bit beat; the prior 36-word stride wasted two words per slot.
  parameter int unsigned STAGING_ENTRY_WORDS = 34;
  parameter int unsigned STAGING_ENTRIES     = 32;
  parameter int unsigned STAGING_REGION_WORDS = STAGING_ENTRY_WORDS * STAGING_ENTRIES;
  // Place staging at the top of the per-PE SPM address space.
  parameter int unsigned STAGING_BASE_WORD   = SPM_WORDS_PER_PE - STAGING_REGION_WORDS;
  parameter int unsigned STAGING_ENTRY_ID_W  = $clog2(STAGING_ENTRIES);

  // -- BA record sizes (32-bit words, including beat-alignment padding) --
  parameter int unsigned BA_CAMERA_STATE_WORDS   = 60;
  parameter int unsigned BA_LANDMARK_STATE_WORDS = 22;
  parameter int unsigned BA_FACTOR_STATE_WORDS   = 72;
  // Remote BA variable snapshots contain only current belief and mean.  The
  // old directed messages remain owned by the requesting factor record.
  parameter int unsigned BA_REMOTE_CAMERA_SNAPSHOT_WORDS   = 33;
  parameter int unsigned BA_REMOTE_LANDMARK_SNAPSHOT_WORDS = 12;
  // Shared fx, fy, cx, cy record present in every BA PE image.
  parameter int unsigned BA_INTRINSICS_BASE_WORD = 0;
  parameter int unsigned BA_INTRINSICS_WORDS     = 4;
  parameter int unsigned BA_GLOBAL_CONFIG_WORDS  = 8;

  // -- 64-bit node-header bit positions --
  // Bits [55:0] preserve the original four-bit adjacency-count layout.
  // The seven high count bits and BA-factor marker use the previously unused
  // high byte.
  parameter int unsigned HDR_NODE_ID_LSB       = 0;
  parameter int unsigned HDR_DOF_LSB           = HDR_NODE_ID_LSB + NODE_ID_W;
  parameter int unsigned HDR_ADJ_COUNT_LO_LSB  = HDR_DOF_LSB + DOF_W;
  parameter int unsigned HDR_ADJ_BASE_LSB      = HDR_ADJ_COUNT_LO_LSB + ADJ_COUNT_W;
  parameter int unsigned HDR_STATE_BASE_LSB    = HDR_ADJ_BASE_LSB + SPM_ADDR_W;
  parameter int unsigned HDR_STATE_WORDS_LSB   = HDR_STATE_BASE_LSB + SPM_ADDR_W;
  parameter int unsigned HDR_ADJ_COUNT_HI_LSB  = 56;
  parameter int unsigned HDR_IS_BA_FACTOR_BIT  = 63;

  function automatic logic [BEAT_BITS-1:0] pack_node_header(
      input logic [NODE_ID_W-1:0]        node_id,
      input logic [DOF_W-1:0]            dof,
      input logic [NODE_ADJ_COUNT_W-1:0] adj_count,
      input logic [SPM_ADDR_W-1:0]       adj_base,
      input logic [SPM_ADDR_W-1:0]       state_base,
      input logic [STATE_WORDS_W-1:0]    state_words,
      input logic                        is_ba_factor
  );
    logic [BEAT_BITS-1:0] header;
    begin
      header = '0;
      header[HDR_NODE_ID_LSB +: NODE_ID_W] = node_id;
      header[HDR_DOF_LSB +: DOF_W] = dof;
      header[HDR_ADJ_COUNT_LO_LSB +: ADJ_COUNT_W] =
          adj_count[ADJ_COUNT_W-1:0];
      header[HDR_ADJ_BASE_LSB +: SPM_ADDR_W] = adj_base;
      header[HDR_STATE_BASE_LSB +: SPM_ADDR_W] = state_base;
      header[HDR_STATE_WORDS_LSB +: STATE_WORDS_W] = state_words;
      header[HDR_ADJ_COUNT_HI_LSB +: NODE_ADJ_COUNT_W-ADJ_COUNT_W] =
          adj_count[NODE_ADJ_COUNT_W-1:ADJ_COUNT_W];
      header[HDR_IS_BA_FACTOR_BIT] = is_ba_factor;
      return header;
    end
  endfunction

  function automatic logic [NODE_ADJ_COUNT_W-1:0] node_header_adj_count(
      input logic [BEAT_BITS-1:0] header
  );
    return {
      header[HDR_ADJ_COUNT_HI_LSB +: NODE_ADJ_COUNT_W-ADJ_COUNT_W],
      header[HDR_ADJ_COUNT_LO_LSB +: ADJ_COUNT_W]
    };
  endfunction

  // -- NoC coordinate parameters (overridden at top level) --
  parameter int unsigned X_CORD_W = 6;
  parameter int unsigned Y_CORD_W = 5;

  // -- Mailbox base address --
  parameter int unsigned GBP_BASE_ADDR = 32'h0000_1000;

  // ============================================================
  // GBP Control FSM state encoding
  // ============================================================
  typedef enum logic [4:0] {
    GFSM_IDLE,
    // Variable node
    GFSM_VAR_LOAD_DATA,
    GFSM_VAR_ACCUMULATE,
    GFSM_VAR_INVERT_LAM,
    GFSM_VAR_MVMUL,
    GFSM_VAR_STORE_RESULT,
    GFSM_VAR_DONE,
    // Factor node
    GFSM_FAC_LOAD_DATA,
    GFSM_FAC_BUILD_JT,
    GFSM_FAC_COMPUTE_ETAF,
    GFSM_FAC_COMPUTE_LF,
    GFSM_FAC_UNPACK_MSG0,
    GFSM_FAC_UNPACK_MSG1,
    GFSM_FAC_ADD_BLOCK,
    GFSM_FAC_INVERT_BLOCK,
    GFSM_FAC_MUL_BLOCK1,
    GFSM_FAC_MUL_BLOCK2,
    GFSM_FAC_SUB_LAMBDA,
    GFSM_FAC_ADD_ETA,
    GFSM_FAC_MVMUL_ETA,
    GFSM_FAC_SUB_ETA,
    GFSM_FAC_PACK_MSG,
    GFSM_FAC_STORE_MESSAGE,
    GFSM_FAC_NEXT_ADJACENT,
    GFSM_FAC_DONE
  } gbp_fsm_state_e;

  // ============================================================
  // New descriptor type (replaces legacy desc_t)
  // ============================================================
  typedef struct packed {
      logic [SPM_ADDR_W-1:0]    base_addr;     // word address (STATE or STAGING)
      logic [15:0]              word_count;    // 32-bit words to transfer
      logic                     is_staging;    // 1=STAGING, 0=STATE
  } stream_descriptor_t;

  // ============================================================
  // Reverse CSR types (SPM-resident)
  // ============================================================
  typedef struct packed {
      logic                    valid;
      logic [NODE_ID_W-1:0]    key;      // neighbor global ID
      logic [REV_ID_W-1:0]     rev_id;   // index into RevHeader
  } rev_key_entry_t;

  typedef struct packed {
      logic [REV_LEN_W-1:0]       rev_len;   // number of affected S1 nodes
      logic [SPM_ADDR_W-1:0]      rev_base;  // word addr of first RevEntry
  } rev_header_t;

  typedef struct packed {
      logic [NODE_ID_W-1:0]    local_id;     // S1 local node index (consumer)
      logic [EDGE_IDX_W-1:0]   fwd_edge_idx; // index into FwdEdgeArray
  } rev_entry_t;

  // ============================================================
  // DEPRECATED: Legacy parameters and types
  // These are kept temporarily for backward compatibility with
  // modules that have not yet been rewritten (agu, read_stream_engine,
  // write_stream_engine, etc.). They will be removed once all
  // legacy modules are deleted or updated.
  // ============================================================

  // Legacy alias
  parameter int unsigned NB = NUM_BANKS;

  // Byte/word offset widths (for bank interleave math)
  parameter int unsigned BYTE_OFF_W = $clog2(WORD_BYTES); // 2
  parameter int unsigned WORD_OFF_W = $clog2(BEAT_BYTES / WORD_BYTES); // 1 (2 words per 64-bit beat)

  // Legacy derived
  localparam int unsigned BEAT_MAX = (16 > $clog2(BEAT_BYTES))
      ? 16 - $clog2(BEAT_BYTES)
      : 1;

  // Legacy transfer/stride widths
  parameter int unsigned XFER_BYTES_W = 16;
  parameter int unsigned STEP_BYTES_W = 16;

  // Legacy FIFO depths
  parameter int unsigned DATA_ELS_DEPTH = 16;
  parameter int unsigned ADDR_ELS_DEPTH = 16;

  // Legacy enums
  typedef enum logic { OP_READ = 1'b0, OP_WRITE = 1'b1 } op_e;
  typedef enum logic [1:0] {
    WSTRB_FULL  = 2'b00,
    WSTRB_MASK  = 2'b01,
    WSTRB_CONST = 2'b10
  } wstrb_mode_e;
  typedef enum logic [1:0] {
    STREAM_META = 2'b00,
    STREAM_VEC  = 2'b01,
    STREAM_MESSAGE = 2'b10
  } stream_type_e;

  // Legacy descriptor (used by old agu/read_stream_engine/write_stream_engine)
  // NOTE: base_addr is now WORD ADDRESS (18 bits), not byte address (20 bits)
  typedef struct packed {
    op_e                     op;
    logic [TXN_ID_W-1:0]     txn_id;
    logic                    start;
    logic [SPM_ADDR_W-1:0]   base_addr;
    logic [XFER_BYTES_W-1:0] xfer_bytes;
    logic [STEP_BYTES_W-1:0] addr_step_bytes;
    logic [3:0]              operand_id;
    wstrb_mode_e             wstrb_mode;
    logic                    dim;
    logic [11:0]             y_count;
    logic [15:0]             y_stride_bytes;
    logic                    addr_src;
  } desc_t;

  // Legacy ingress constants (used by old gbp_pe/gbp_pe_noc_bridge)
  parameter int unsigned GBP_INGRESS_BANK_W = 3;
  parameter int unsigned GBP_INGRESS_ROW_BYTES_LG = BYTE_OFF_W + WORD_OFF_W;

  localparam logic [GBP_INGRESS_BANK_W-1:0] GBP_INGRESS_MMIO_BANK_B0 = 3'd0;
  localparam logic [GBP_INGRESS_BANK_W-1:0] GBP_INGRESS_FWD_BANK_B1 = 3'd1;
  localparam logic [GBP_INGRESS_BANK_W-1:0] GBP_INGRESS_FWD_BANK_B2 = 3'd2;
  localparam logic [GBP_INGRESS_BANK_W-1:0] GBP_INGRESS_FWD_BANK_B3 = 3'd3;
  localparam logic [GBP_INGRESS_BANK_W-1:0] GBP_INGRESS_PAYLOAD_BANK_B4 = 3'd4;
  localparam logic [GBP_INGRESS_BANK_W-1:0] GBP_INGRESS_PAYLOAD_BANK_B5 = 3'd5;
  localparam logic [GBP_INGRESS_BANK_W-1:0] GBP_INGRESS_PAYLOAD_BANK_B6 = 3'd6;
  localparam logic [GBP_INGRESS_BANK_W-1:0] GBP_INGRESS_PAYLOAD_BANK_B7 = 3'd7;

  localparam logic [2:0] GBP_MMIO_FIELD_Q_BASE_ADDR = 3'd0;
  localparam logic [2:0] GBP_MMIO_FIELD_Q_DEPTH = 3'd1;
  localparam logic [2:0] GBP_MMIO_FIELD_Q_HEAD = 3'd2;
  localparam logic [2:0] GBP_MMIO_FIELD_Q_TAIL = 3'd3;
  localparam logic [2:0] GBP_MMIO_FIELD_Q_CREDIT = 3'd4;
  localparam logic [2:0] GBP_MMIO_FIELD_Q_EPOCH_DOORBELL = 3'd5;

  localparam logic [XFER_BYTES_W-1:0] SPM_RD_REQ_BYTES_FULL_BEAT = XFER_BYTES_W'(BEAT_BYTES);

endpackage
