ZIG ?= zig
OPTIMIZE ?= ReleaseSafe
CORPUS ?= vendor/zig-0.17.1
OUT ?= .zig-cache/knowledge.zhg
FILTER ?=

.PHONY: all help build test eval search-eval fmt fmt-check graph verify clean

all: build

help:
	@printf '%s\n' \
	  'make build   Build the release binary' \
	  'make test    Run unit and corpus tests' \
	  'make eval    Evaluate the golden search set (fails below 60% top-1 / 85% top-5)' \
	  'make search-eval  Run the CLI search regression checks against the real artifact' \
	  'make fmt     Format Zig sources' \
	  'make graph   Build knowledge.zhg from the vendored corpus' \
	  'make verify  Run tests, formatting, determinism, and offline checks'

build:
	$(ZIG) build -Doptimize=$(OPTIMIZE)

test:
	$(ZIG) build test $(if $(FILTER),-Dtest-filter='$(FILTER)')

eval:
	$(ZIG) build eval -- --artifact $(OUT) --golden tests/search-golden.tsv

search-eval:
	bash tests/search-eval.sh

fmt:
	$(ZIG) fmt build.zig src

fmt-check:
	$(ZIG) fmt --check build.zig src

graph: build
	./zig-out/bin/zighow build --corpus $(CORPUS) --out $(OUT) --json-report

verify: fmt-check test
	bash tests/determinism.sh
	bash tests/offline.sh

clean:
	rm -rf .zig-cache zig-out
