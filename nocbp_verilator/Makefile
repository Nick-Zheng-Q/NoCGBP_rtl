VERILATOR ?= verilator
LEVEL ?= unit
TEST ?= example
TOP ?= $(TEST)
TOP_SV ?=
TB ?= tests/$(LEVEL)/$(TEST).cc
SIM_MAIN ?= common/sim_main.cc
RTL_F ?=
RTL_SV ?=
INCDIRS ?=
CXX_SRCS ?=
DEFINES ?=
TRACE ?= 0
TIMEOUT ?= 1800
VERILATOR_WARNINGS ?= default
# Keep the default flow unchanged while allowing large-system builds to tune
# Verilator generation without replacing the executable command.
VERILATOR_MODE ?= --cc --exe --build
VERILATOR_RTL_OPT ?= -O2
VERILATOR_EXTRA_FLAGS ?=

ROOT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
abs_path = $(if $(filter /%,$(1)),$(1),$(abspath $(ROOT_DIR)/$(1)))
abs_list = $(foreach p,$(1),$(call abs_path,$(p)))

RUN_CONFIG ?=
RUN_CONFIG_MK := $(ROOT_DIR)/build/.run_config.mk
ifneq ($(RUN_CONFIG),)
$(shell mkdir -p $(ROOT_DIR)/build)
$(shell python3 common/run_config_to_make.py $(RUN_CONFIG) > $(RUN_CONFIG_MK))
-include $(RUN_CONFIG_MK)
endif

BUILD_DIR := build/$(LEVEL)/$(TEST)
OBJ_DIR := $(BUILD_DIR)/obj_dir

CONFIG ?= tests/$(LEVEL)/$(TEST).yaml
$(shell python3 common/yaml_to_make.py $(CONFIG) > $(CONFIG).mk)
-include $(CONFIG).mk

EXE := $(OBJ_DIR)/V$(TOP)
RUN_ENV = LEVEL='$(LEVEL)' TEST='$(TEST)' TOP='$(TOP)' RUN_CONFIG='$(RUN_CONFIG)' RUN_CONFIG_ABS='$(RUN_CONFIG_ABS)' PE_COUNT='$(PE_COUNT)' MESH_X='$(MESH_X)' MESH_Y='$(MESH_Y)' WORKLOAD='$(WORKLOAD)' DATASET='$(DATASET)' SEED='$(SEED)' PARTITION='$(PARTITION)'

# Verilator warning configuration
# Supported levels: strict, default, minimal, none
ifeq ($(VERILATOR_WARNINGS), strict)
VFLAGS += $(VERILATOR_MODE) $(VERILATOR_RTL_OPT) -Wall -Werror
else ifeq ($(VERILATOR_WARNINGS), minimal)
VFLAGS += $(VERILATOR_MODE) $(VERILATOR_RTL_OPT) -Wall -Wno-UNDRIVEN -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-PINCONNECTEMPTY -Wno-DECLFILENAME -Wno-UNOPTFLAT -Wno-IMPORTSTAR -Wno-WIDTHCONCAT -Wno-EOFNEWLINE -Wno-LATCH -Wno-VARHIDDEN
else ifeq ($(VERILATOR_WARNINGS), none)
VFLAGS += $(VERILATOR_MODE) $(VERILATOR_RTL_OPT) -Wno-fatal -Wno-lint
else
# Default configuration - suppress common warnings but keep others
VFLAGS += $(VERILATOR_MODE) $(VERILATOR_RTL_OPT) -Wall -Wno-UNDRIVEN -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-WIDTHTRUNC -Wno-WIDTHEXPAND -Wno-PINCONNECTEMPTY -Wno-DECLFILENAME -Wno-UNOPTFLAT -Wno-IMPORTSTAR
endif
VFLAGS += --top-module $(TOP)
VFLAGS += --Mdir $(OBJ_DIR)
VFLAGS += $(if $(RTL_F),-f $(call abs_path,$(RTL_F)),)
VFLAGS += $(call abs_list,$(RTL_SV))
VFLAGS += $(if $(TOP_SV),$(call abs_path,$(TOP_SV)),)
VFLAGS += $(call abs_path,$(TB))
VFLAGS += $(if $(SIM_MAIN),$(call abs_path,$(SIM_MAIN)),)
VFLAGS += $(call abs_list,$(CXX_SRCS))
ifneq ($(strip $(CXX_SRCS)),)
VFLAGS += -CFLAGS -DRAMULATOR -CFLAGS -include -CFLAGS cstdint
endif
VFLAGS += $(addprefix -I, $(call abs_list,$(INCDIRS)))
VFLAGS += $(foreach d,$(call abs_list,$(INCDIRS)),-CFLAGS -I$(d))
VFLAGS += $(addprefix +define+, $(DEFINES))
VFLAGS += $(VERILATOR_EXTRA_FLAGS)

# Tests that use the DPI SPM file also need the C++ DPI helper functions.
ifneq ($(RTL_F),)
ifneq ($(shell grep -q "spm_bank_dpi.sv" $(call abs_path,$(RTL_F)) 2>/dev/null && echo yes),)
VFLAGS += -CFLAGS -DNOCBP_USE_DPI_SPM=1
endif
endif

# C++ debug macro control. Set NOCBP_DEBUG=1 to enable testbench debug prints.
ifdef NOCBP_DEBUG
VFLAGS += -CFLAGS -DNOCBP_DEBUG=$(NOCBP_DEBUG)
endif

ifeq ($(TRACE),1)
VFLAGS += --trace
VFLAGS += -CFLAGS -DTRACE_VCD
endif

.PHONY: all build verilate lint run clean show show-config list-tests clean-all region-rtl-smoke region-rtl-large region-ba-export-probe

all: build

# Extract RTL source files from .f file (exclude flags/lines starting with -)
RTL_F_SRCS := $(if $(RTL_F),$(shell sed '/^-/d;/^$$/d' $(call abs_path,$(RTL_F))),)
RTL_ALL_SRCS := $(call abs_list,$(RTL_F_SRCS)) $(call abs_list,$(RTL_SV)) $(if $(TOP_SV),$(call abs_path,$(TOP_SV)),)

$(EXE): $(RTL_ALL_SRCS) $(call abs_path,$(TB)) $(if $(SIM_MAIN),$(call abs_path,$(SIM_MAIN)),) $(call abs_list,$(CXX_SRCS))
	mkdir -p $(OBJ_DIR)
	python3 common/update_clangd_includes.py .clangd $(abspath $(OBJ_DIR))
	$(VERILATOR) $(VFLAGS)

build: $(EXE)

# Generate the Verilated C++ model without requiring an executable target.
# Callers set VERILATOR_MODE='--cc --exe' to omit the generated Make build.
verilate:
	mkdir -p $(OBJ_DIR)
	python3 common/update_clangd_includes.py .clangd $(abspath $(OBJ_DIR))
	$(VERILATOR) $(VFLAGS)

# Syntax-only lint (no C++ compilation). Reuses the same file list / include dirs
# as a normal build but skips the testbench and sim_main.cc.
# Example: make lint LEVEL=integration TEST=new_pe_integration
# Example: make lint TOP=pe_top RTL_F=tests/integration/new_pe_integration.f
lint:
	mkdir -p $(OBJ_DIR)
	$(VERILATOR) --lint-only --top-module $(TOP) \
		$(if $(RTL_F),-f $(call abs_path,$(RTL_F)),) \
		$(call abs_list,$(RTL_SV)) \
		$(if $(TOP_SV),$(call abs_path,$(TOP_SV)),) \
		$(addprefix -I, $(call abs_list,$(INCDIRS))) \
		$(addprefix +define+, $(DEFINES)) \
		--Mdir $(OBJ_DIR)

run: build
	@if command -v timeout >/dev/null 2>&1; then \
		timeout $(TIMEOUT) env $(RUN_ENV) $(EXE); \
	else \
		env $(RUN_ENV) $(EXE); \
	fi

show:
	@echo LEVEL=$(LEVEL)
	@echo TEST=$(TEST)
	@echo TOP=$(TOP)
	@echo TOP_SV=$(TOP_SV)
	@echo TB=$(TB)
	@echo RTL_F=$(RTL_F)
	@echo RTL_SV=$(RTL_SV)

show-config:
	@echo "=== Verilator Test Configuration ==="
	@echo "VERILATOR=$(VERILATOR)"
	@echo "LEVEL=$(LEVEL)"
	@echo "TEST=$(TEST)"
	@echo "TOP=$(TOP)"
	@echo "TRACE=$(TRACE)"
	@echo "TIMEOUT=$(TIMEOUT)"
	@echo "VERILATOR_WARNINGS=$(VERILATOR_WARNINGS)"
	@echo "VFLAGS=$(VFLAGS)"
	@echo ""
	@echo "=== Available Warning Levels ==="
	@echo "  strict  - All warnings as errors"
	@echo "  default - Suppress common warnings (default)"
	@echo "  minimal - Suppress more warnings including WIDTHCONCAT, EOFNEWLINE"
	@echo "  none    - Disable all warnings"

clean:
	rm -rf build/$(LEVEL)/$(TEST)

clean-all:
	rm -rf build/
	rm -f tests/**/*.yaml.mk
	rm -f .clangd

region-rtl-smoke:
	./tests/system/run_region_rtl_smoke.sh

region-rtl-large:
	./tests/system/run_region_rtl_large.sh

region-ba-export-probe:
	./tests/system/run_region_ba_export_probe.sh

# ── Regression suite: all verified tests ──
REGRESSION_UNIT_TESTS := agu belief_operand_unpacker belief_result_builder belief_solve_adapter cavity_builder compute_unit compute_unit_wrapper damping_unit dma_engine dma_memory_tile global_region_controller_v0 global_region_descriptor_reader_v0 global_region_descriptor_walker_v0 global_region_read_arbiter_v0 global_region_run_list_controller_v0 global_region_scheduler_v0 global_scheduler_dma_v0 gbp_compute_core gbp_compute_engine_test gbp_pe gbp_pe_compute_subsystem gbp_pe_control_subsystem gbp_pe_fetch_subsystem gbp_pe_memory_subsystem ldlt_solve_core metadata_scanner noc_adapter node_scheduler op_decoder operand_window packed_accumulator phase_controller pull_client pull_server read_stream_engine_top region_transition_dma_scheduler response_collector rhs_builder_for_message scoreboard_prefetcher schur_update_unit spm_arbiter spm_bank spm_bank_array writeback_controller writeback_packer write_stream_engine_top
REGRESSION_INTEG_TESTS := control_subsystem fetch_request_flow fetch_response_flow fetch_subsystem full_pull_cycle multi_node_concurrent notification_flow phase_scheduling
REGRESSION_SYSTEM_TESTS := mesh_2x2_gbp_interconnect mesh_small_gbp_10node mesh_small_gbp_40node

.PHONY: regression
regression:
	@echo "========================================"
	@echo "  GBP PE Regression Suite"
	@echo "========================================"
	@PASS=0; FAIL=0; \
UNIT_LIST="$(REGRESSION_UNIT_TESTS)"; \
for t in $$UNIT_LIST; do \
	printf "  UNIT  %-40s " "$$t ..."; \
	if $(MAKE) LEVEL=unit TEST=$$t VERILATOR_WARNINGS=none run >/tmp/reg_$$t.log 2>&1; then \
		echo "PASS"; PASS=$$((PASS+1)); \
	else \
		echo "FAIL"; FAIL=$$((FAIL+1)); \
		tail -5 /tmp/reg_$$t.log | sed 's/^/    /'; \
	fi; \
done; \
INTEG_LIST="$(REGRESSION_INTEG_TESTS)"; \
for t in $$INTEG_LIST; do \
	printf "  INTEG %-40s " "$$t ..."; \
	if $(MAKE) LEVEL=integration TEST=$$t VERILATOR_WARNINGS=none run >/tmp/reg_$$t.log 2>&1; then \
		echo "PASS"; PASS=$$((PASS+1)); \
	else \
		echo "FAIL"; FAIL=$$((FAIL+1)); \
		tail -5 /tmp/reg_$$t.log | sed 's/^/    /'; \
	fi; \
done; \
SYSTEM_LIST="$(REGRESSION_SYSTEM_TESTS)"; \
for t in $$SYSTEM_LIST; do \
	printf "  SYSTEM %-39s " "$$t ..."; \
	if $(MAKE) LEVEL=system TEST=$$t VERILATOR_WARNINGS=none run >/tmp/reg_$$t.log 2>&1; then \
		echo "PASS"; PASS=$$((PASS+1)); \
	else \
		echo "FAIL"; FAIL=$$((FAIL+1)); \
		tail -5 /tmp/reg_$$t.log | sed 's/^/    /'; \
	fi; \
done; \
echo "========================================"; \
echo "  PASSED: $$PASS  FAILED: $$FAIL"; \
echo "========================================"; \
if [ $$FAIL -gt 0 ]; then exit 1; fi

list-tests:
	@echo "=== Unit Tests ==="
	@find tests/unit -name "*.cc" -type f 2>/dev/null | sed 's|tests/unit/||;s|\.cc$$||' | sort
	@echo ""
	@echo "=== Integration Tests ==="
	@find tests/integration -name "*.cc" -type f 2>/dev/null | sed 's|tests/integration/||;s|\.cc$$||' | sort
	@echo ""
	@echo "=== System Tests ==="
	@find tests/system -name "*.cc" -type f 2>/dev/null | sed 's|tests/system/||;s|\.cc$$||' | sort || echo "(no tests yet)"
