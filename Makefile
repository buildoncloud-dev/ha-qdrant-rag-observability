SHELL := /bin/bash
.DEFAULT_GOAL := help

# All targets must run inside WSL2/Linux: kind, docker and the CSI driver need a real Linux node.
ifeq ($(OS),Windows_NT)
$(error Run make from the WSL2 Ubuntu shell, not from Windows. See README "Prerequisites")
endif

CLUSTER      ?= rag-ha
SCENARIO     ?=
COLLECTIONS  ?= 3
export CLUSTER

SCRIPTS := scripts
KIND_CFG := manifests/kind/cluster.yaml

help: ## Show this help
	@echo "ha-qdrant-rag-observability"
	@echo
	@grep -hE '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | sort | \
	  awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'
	@echo
	@echo "  SCENARIO=<name>  one of: $(shell ls $(SCRIPTS)/scenarios | sed 's/.sh//' | tr '\n' ' ')"

up: preflight ## Bring everything up (idempotent: no-op when healthy)
	@bash $(SCRIPTS)/up.sh

preflight: ## Verify host prerequisites (<=2 min)
	@bash $(SCRIPTS)/preflight.sh

demo: ## Run every scenario end to end and write evidence to results/
	@bash $(SCRIPTS)/run-scenarios.sh all

test: test-unit ## Run all scenarios with assertions (exits non-zero on failure, always writes results/)
	@bash $(SCRIPTS)/run-scenarios.sh all

test-unit: ## Static tests that need no cluster (<60s)
	@bash $(SCRIPTS)/test-unit.sh

test-one: ## Re-run one scenario: make test-one SCENARIO=pod-kill
	@test -n "$(SCENARIO)" || { echo "SCENARIO is required"; exit 2; }
	@bash $(SCRIPTS)/run-scenarios.sh $(SCENARIO)

fast-reset: ## Reset app + benchmark state without recreating the cluster (<30s)
	@bash $(SCRIPTS)/fast-reset.sh

report: ## Regenerate summary, charts and diagrams from existing raw data
	@bash $(SCRIPTS)/report.sh

dashboards: ## Push Grafana dashboard JSON to the cluster and export PNGs if possible
	@bash $(SCRIPTS)/dashboards.sh

lint: ## Static lint (shellcheck/yamllint/kubeconform) - skips missing tools
	@bash $(SCRIPTS)/lint.sh

tools: ## Install local helper tools (matplotlib, yamllint) if missing
	@bash $(SCRIPTS)/tools.sh

clean: ## Delete the kind cluster, keep results/
	@bash $(SCRIPTS)/clean.sh cluster

clean-all: ## Delete cluster, images, .cache and results/
	@bash $(SCRIPTS)/clean.sh all

.PHONY: help up preflight demo test test-unit test-one fast-reset report dashboards lint tools clean clean-all
