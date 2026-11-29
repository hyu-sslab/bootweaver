# BootWeaver developer targets: make test, make lint

SHELL := bash
PYTHON ?= python3
SHELLCHECK_FLAGS := --severity=warning --external-sources --exclude=SC1090,SC1091
SH_FILES = $(wildcard $(shell git ls-files -co --exclude-standard '*.sh'))
PY_FILES = $(wildcard $(shell git ls-files -co --exclude-standard '*.py'))
# orchestration.js is a workflow body (top-level return and await), so it is compiled as an async function
WORKFLOW_SYNTAX = const s = require("fs").readFileSync(process.argv[1], "utf8").replace(/^export const meta/m, "const meta"); \
	new (Object.getPrototypeOf(async function () {}).constructor)("args", "log", "agent", "phase", "budget", s)

.PHONY: test test-full lint

test:
	bash tests/run_all.sh
	$(PYTHON) tests/uart_harness_test.py

test-full:
	MUTATIONS=1 bash tests/run_all.sh
	$(PYTHON) tests/uart_harness_test.py

lint:
	ruff check scripts tests
	shellcheck $(SHELLCHECK_FLAGS) $(SH_FILES)
	node -e '$(WORKFLOW_SYNTAX)' workflows/orchestration.js
	$(PYTHON) -m py_compile $(PY_FILES)
