# Build once. The standalone server owns stdin, stdout and compiler analysis.
PREFIX ?= $(HOME)/.local
MOIL ?= moil
MOIL_SOURCE ?= ../moil
BOOTSTRAP_ENTRY ?= mois.lsp.Main
export MOIL MOIL_SOURCE BOOTSTRAP_ENTRY

.PHONY: all install run test check test-compiler test-install benchmark bootstrap-tree test-bootstrap
all: build/mois-lsp

bootstrap-tree:
	@scripts/build-server --index

test-bootstrap:
	@sh tests/bootstrap.sh

# Timestamps only invalidate the binary. Moil alone selects compilation units.
build/mois-lsp: VERSION scripts/platform moislang.properties scripts/version scripts/build-server scripts/stage-analysis scripts/library-index.awk runtime/Stdin.moi
	@scripts/build-server >&2

ifneq ($(wildcard build/mois-lsp),)
.PHONY: rebuild
ifneq ($(shell cat build/mois-lsp.entry 2>/dev/null),$(BOOTSTRAP_ENTRY))
build/mois-lsp: rebuild
endif
WATCH_DIRS := src $(wildcard $(MOIL_SOURCE)/bootstrap/src $(MOIL_SOURCE)/bootstrap/runtime $(MOIL_SOURCE)/bootstrap/library)
ifneq ($(shell find $(WATCH_DIRS) -newer build/mois-lsp -print -quit),)
build/mois-lsp: rebuild
endif
endif

install: build/mois-lsp
	install -d "$(DESTDIR)$(PREFIX)/bin"
	install -m 755 build/mois-lsp "$(DESTDIR)$(PREFIX)/bin/mois-lsp"

run: build/mois-lsp
	@exec ./build/mois-lsp

test: test-bootstrap build/mois-lsp
	./build/mois-lsp --self-test
	sh tests/drive.sh ./build/mois-lsp

test-compiler: export MOIL_FIXTURES = $(MOIL_SOURCE)/bootstrap/fixtures
test-compiler: test

test-install: build/mois-lsp
	sh tests/build-server.sh
	sh tests/portable-install.sh
	@scripts/package
	sh tests/install.sh

check: test

benchmark: build/mois-lsp
	python3 tests/performance.py ./build/mois-lsp
