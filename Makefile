SHELL := /bin/bash
ROOT := $(CURDIR)
COYOTE_APPLE ?= $(HOME)/coyote-apple
TARGET_DIR ?= $(ROOT)/target
CARGO ?= cargo
SWIFTC ?= swiftc
PATCHES := $(ROOT)/patches/coyote-apple-pcc-se.patch $(ROOT)/patches/coyote-apple-ring.patch

.PHONY: all build prove prove-swarm prove-all clean

all: prove

build:
	@mkdir -p $(ROOT)/bin
	@for p in $(PATCHES); do \
		if git -C $(COYOTE_APPLE) apply --reverse --check "$$p" >/dev/null 2>&1; then \
			:; \
		elif git -C $(COYOTE_APPLE) apply --check "$$p" >/dev/null 2>&1; then \
			git -C $(COYOTE_APPLE) apply "$$p"; \
		else \
			echo "$$p does not apply cleanly to $(COYOTE_APPLE)" >&2; exit 1; \
		fi; \
	done
	@command -v $(SWIFTC) >/dev/null 2>&1 || { echo "$(SWIFTC) not found" >&2; exit 1; }
	$(SWIFTC) -O $(ROOT)/src/se_attest.swift -o $(ROOT)/bin/csp-se
	codesign -s - --force $(ROOT)/bin/csp-se
	cp $(ROOT)/bin/csp-se $(ROOT)/bin/nomad-se
	codesign -s - --force $(ROOT)/bin/nomad-se
	COYOTE_PLUGIN_SRC=$(ROOT)/src/csp.rs CARGO_TARGET_DIR=$(TARGET_DIR) \
		$(CARGO) build --release --offline --manifest-path $(COYOTE_APPLE)/Cargo.toml
	cp $(TARGET_DIR)/release/coyote-apple $(ROOT)/bin/csp
	chmod +x $(ROOT)/bin/csp

prove: build
	COYOTE=$(ROOT)/bin/csp bash tests/prove_csp.sh

prove-swarm: build
	CSP_BIN=$(ROOT)/bin/csp bash tests/prove_synapse_cy.sh

prove-all: prove prove-swarm

clean:
	rm -rf $(ROOT)/target $(ROOT)/bin $(ROOT)/coyote_out $(ROOT)/coyote_bench $(ROOT)/build
	rm -f $(ROOT)/witness/*.jsonl $(ROOT)/witness/*.json
