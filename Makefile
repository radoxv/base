SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
export V_C_ERROR_BUG_REPORT_DISABLED := 1

# Verified compiler baseline is pinned in .v-version and tools/v-commit.
# If bootstrapping a local compiler archive under .toolchain/v, verify its
# SHA-256 before extraction and remove .toolchain/v/AGENTS.md after unzipping.
V ?= $(or $(wildcard .toolchain/v/v),$(shell command -v v))
VLINT ?= $(shell command -v vlint)
DRIFT ?= $(shell command -v drift)
VERSION := $(shell sed -n "s/^[[:space:]]*version: '\(.*\)'[[:space:]]*$$/\1/p" v.mod)
EPOCH := $(shell git log -1 --format=%ct 2>/dev/null || date +%s)
OUT ?= .build/dist
BIN ?=
VMOD_ROOT := $(CURDIR)/.build/vmodules
MODULE_DIRS := types errors validate resources context clock config realtime files
FMT_TARGETS := base.v $(MODULE_DIRS) examples

# base.v only declares a version constant; the Windows backend is not built on Linux.
COVERAGE_FILES := clock/clock.v config/config.v config/diff.v config/index.v \
	config/parser.v config/snapshot.v config/sources.v config/watcher.v \
	context/context.v errors/errors.v files/files.v files/files_nix.c.v \
	realtime/realtime.v resources/resources.v types/types.v validate/validate.v

.PHONY: vmod-shim test coverage fmt vet lsan tsan lint check-imports check-docs ext-probe drift-check drift-gate bridge-provenance check package clean

vmod-shim:
	@mkdir -p '$(VMOD_ROOT)'
	@ln -sfn '$(CURDIR)' '$(VMOD_ROOT)/base'

test:
	V='$(V)' python3 tools/test.py

coverage: vmod-shim
	rm -rf -- .build/cover
	mkdir -p .build/cover
	VMODULES='$(VMOD_ROOT)' '$(V)' -coverage .build/cover test $(MODULE_DIRS)
	'$(V)' cover --json .build/cover/report.json .build/cover
	@expected=(); for file in $(COVERAGE_FILES); do \
		path=$$(realpath -e -- "$$file"); expected+=(--expect "$$path"); \
	done; python3 tools/check_v_coverage.py .build/cover/report.json --fail-under 70 "$${expected[@]}"

fmt:
	'$(V)' fmt -verify $(FMT_TARGETS)

vet: vmod-shim
	@out=$$(VMODULES='$(VMOD_ROOT)' '$(V)' vet $(FMT_TARGETS) 2>&1); \
	if [ -n "$$out" ]; then echo "$$out" >&2; exit 1; fi

# Compile and run every module test binary AND public example directly under
# -gc none + ASan/LSan/UBSan to verify 0 leaks without instrumenting vtest.
lsan: vmod-shim
	@mkdir -p .build/lsan
	@mapfile -t test_files < <(find . -maxdepth 2 \( -name '*_test.v' \) ! -path './tools/*' ! -path './.build/*' ! -path './.vendor/*' | sed 's|^\./||' | sort); \
	if [ "$${#test_files[@]}" -eq 0 ]; then echo "no *_test.v files found" >&2; exit 1; fi; \
	for f in "$${test_files[@]}"; do \
		slug="$${f%.v}"; \
		slug="$${slug//\//_}"; \
		out=".build/lsan/$$slug"; \
		echo "[lsan] $$f"; \
		VMODULES='$(VMOD_ROOT)' '$(V)' -nocache -skip-running -gc none -cc gcc -cflags '-O0 -fsanitize=address,leak,undefined' -o "$$out" "$$f"; \
		ASAN_OPTIONS=detect_leaks=1:halt_on_error=1 LSAN_OPTIONS=exitcode=23 \
		UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 "$$out"; \
	done
	@mapfile -t example_files < <(find examples -mindepth 2 -maxdepth 2 -name 'main.v' | sort); \
	if [ "$${#example_files[@]}" -eq 0 ]; then echo "no examples/*/main.v files found" >&2; exit 1; fi; \
	for ef in "$${example_files[@]}"; do \
		dir="$${ef%/main.v}"; \
		slug="$${dir//\//_}"; \
		out=".build/lsan/$$slug"; \
		echo "[lsan] $$ef"; \
		VMODULES='$(VMOD_ROOT)' '$(V)' -nocache -gc none -cc gcc -cflags '-O0 -fsanitize=address,leak,undefined' -o "$$out" "$$dir"; \
		ASAN_OPTIONS=detect_leaks=1:halt_on_error=1 LSAN_OPTIONS=exitcode=23 \
		UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 "$$out" >/dev/null; \
	done

# Compile and run concurrency-bearing test suites under -gc none + ThreadSanitizer.
# Uses setarch -R to avoid Linux high-entropy PIE ASLR conflicts with GCC TSan.
TSAN_TESTS := resources/resources_test.v resources/resources_laws_test.v \
	context/context_test.v context/context_laws_test.v \
	config/config_test.v clock/clock_test.v

tsan: vmod-shim
	@mkdir -p .build/tsan
	@for f in $(TSAN_TESTS); do \
		slug="$${f%.v}"; \
		slug="$${slug//\//_}"; \
		out=".build/tsan/$$slug"; \
		echo "[tsan] $$f"; \
		VMODULES='$(VMOD_ROOT)' '$(V)' -nocache -skip-running -gc none -cc gcc -cflags '-O0 -fsanitize=thread' -o "$$out" "$$f"; \
		TSAN_OPTIONS=halt_on_error=1 setarch "$$(uname -m)" -R "$$out"; \
	done

# Verify external VMODULES imports, including base.files in standalone binaries.
# Stop ancestor lookup so the probe can only find base through the module shim.
ext-probe: vmod-shim
	@tmp='$(CURDIR)/.build/ext-probe.'$$$$; \
	mkdir "$$tmp"; \
	trap 'rm -rf "$$tmp"' EXIT; \
	touch "$$tmp/.v.mod.stop"; \
	printf 'module main\nimport base\nimport base.types\nimport base.errors\nimport base.validate\nimport base.resources\nimport base.context as bctx\nimport base.clock\nimport base.config\nimport base.realtime\nfn main() {\n\t_ = base.version\n\t_ = types.err_invalid_input\n\t_ = errors.Code.invalid_input\n\t_ = validate.err_validation_failed\n\t_ = resources.err_limit_exceeded\n\tbg := bctx.background()\n\t_ = bg.is_done()\n\t_ = clock.new_monotonic_clock()\n\t_ = config.err_missing_key\n\t_ = realtime.err_deadline_missed\n}\n' > "$$tmp/ext_probe.v"; \
	VMODULES='$(VMOD_ROOT)' '$(V)' -W -check "$$tmp/ext_probe.v"; \
	VMODULES='$(VMOD_ROOT)' '$(V)' -W -gc none -check "$$tmp/ext_probe.v"; \
	for probe in files_only files_with_os; do \
		cp "tools/probes/$$probe.v" "$$tmp/"; \
		awk '/^import base.files$$/ { print; print "import time"; next } \
			/^fn main\(\) \{$$/ { print; print "\t_ = time.now()"; next } \
			{ print }' "tools/probes/$$probe.v" > "$$tmp/$${probe}_and_time.v"; \
	done; \
	export VMODULES='$(VMOD_ROOT)'; \
	cd "$$tmp"; \
	for probe in files_only.v files_with_os.v files_only_and_time.v files_with_os_and_time.v; do \
		echo "[ext-probe] $$probe (default GC)"; \
		'$(V)' -W run "$$tmp/$$probe"; \
		echo "[ext-probe] $$probe (-gc none)"; \
		'$(V)' -W -gc none run "$$tmp/$$probe"; \
	done

lint:
	@test -n '$(VLINT)' || { echo 'vlint not found in PATH' >&2; exit 2; }
	'$(VLINT)' check-config --config vlint.toml .
	'$(VLINT)' --config vlint.toml --fail-on-warn --check-suppressions .

check-imports:
	python3 tools/check_imports.py

check-docs:
	V='$(V)' python3 tools/check_docs.py --check-snippets

drift-check:
	@test -n '$(DRIFT)' || { echo 'drift not found in PATH' >&2; exit 2; }
	'$(DRIFT)' check .drift

drift-gate: vmod-shim bridge-provenance
	@mkdir -p .build
	VMODULES='$(VMOD_ROOT)' '$(V)' -nocache -skip-running -gc none -cc gcc \
		-cflags '-O0 -fsanitize=address,leak,undefined' \
		-o .build/drift-errors-lsan errors/errors_test.v
	@test -n '$(DRIFT)' || { echo 'drift not found in PATH' >&2; exit 2; }
	@rm -rf .build/events .build/mut-events .build/resolved
	@mkdir -p .build/resolved .build/events .build/mut-events
	'$(DRIFT)' show .drift/contracts --as json --out .build/resolved >/dev/null
	'$(DRIFT)' mutants .drift/contracts --out .build/mutants.json >/dev/null
	VJOBS=1 VMODULES="$(VMOD_ROOT):$(CURDIR)/tools/drift/bridges" DRIFT_CLI='$(DRIFT)' \
		DRIFT_RESOLVED=.build/resolved DRIFT_EVENTS=.build/events \
		DRIFT_MUTANTS=.build/mutants.json DRIFT_MUTATION_EVENTS=.build/mut-events \
		'$(V)' -W -gc none test tools/drift/tests
	'$(DRIFT)' gate .drift/contracts --events .build/events \
		--mutants .build/mutants.json --mutation-events .build/mut-events --explain

bridge-provenance:
	sha256sum -c --quiet tools/drift/bridges/drift_v/PROVENANCE.sha256

check: check-imports check-docs ext-probe fmt vet test lsan tsan lint drift-check drift-gate bridge-provenance

package:
	tools/package.sh base '$(VERSION)' '$(EPOCH)' '$(OUT)' $(if $(BIN),'$(BIN)')

clean:
	rm -rf .build dist
