.PHONY: all stage0 stage1 stage2 bootstrap shim env unenv test test-compat test-emsbus fetch-emsbus clean

KYLIX_ROOT := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
SRCS = src/kylix_front.erl src/kylix_mid.erl src/kylix_beam.erl

all: bootstrap shim test

stage0:
	@mkdir -p build/stage0
	erlc -o build/stage0 $(SRCS)

stage1: stage0
	@mkdir -p build/stage1
	erl -pa build/stage0 -noshell -eval 'kylix_beam:main(["-o", "build/stage1" | string:split("$(SRCS)", " ", all)]), halt(0).'

stage2: stage1
	@mkdir -p build/stage2
	erl -pa build/stage1 -noshell -eval 'kylix_beam:main(["-o", "build/stage2" | string:split("$(SRCS)", " ", all)]), halt(0).'

bootstrap: stage2
	@diff -rq build/stage1 build/stage2
	@sha256sum build/stage1/*.beam build/stage2/*.beam
	@echo "BOOTSTRAP FIXPOINT OK: Stage 1 and Stage 2 are byte-for-byte identical!"

shim: bootstrap
	@mkdir -p build/shim
	@chmod +x bin/kylix-run bin/erlc
	erl -pa build/stage2 -noshell -eval 'kylix_beam:main(["-o", "build/shim", "shim/compile.erl"]), halt(0).'
	@echo "SHIM OK: build/shim/compile.beam compiled by Stage-2 Kylix"

env:
	@if [ ! -f "$(KYLIX_ROOT)/build/shim/compile.beam" ] || [ ! -f "$(KYLIX_ROOT)/build/stage2/kylix_beam.beam" ]; then \
		$(MAKE) --no-print-directory shim >&2; \
	fi
	@echo 'export KYLIX_ROOT="$(KYLIX_ROOT)"'
	@echo 'export PATH="$(KYLIX_ROOT)/bin:$$PATH"'
	@echo 'export ERL_AFLAGS="-pa $(KYLIX_ROOT)/build/shim -pa $(KYLIX_ROOT)/build/stage2"'
	@echo '# Para ativar neste terminal: eval "$$(make env)"'

unenv:
	@echo 'unset ERL_AFLAGS KYLIX_ROOT'
	@echo 'export PATH="$$(echo "$$PATH" | tr ":" "\n" | grep -vx "$(KYLIX_ROOT)/bin" | paste -sd: -)"'
	@echo '# Para desativar neste terminal: eval "$$(make unenv)"'

test-compat: bootstrap
	@mkdir -p build/test
	erlc -o build/test test/kylix_compat_test.erl
	erl -pa build/stage2 -pa build/test -noshell -eval 'kylix_compat_test:run().'

fetch-emsbus:
	@if [ ! -d test/projects/ems-bus ]; then \
		mkdir -p test/projects && git clone --depth 1 https://github.com/erlangMS/ems-bus.git test/projects/ems-bus; \
	fi

test-emsbus: shim fetch-emsbus
	@mkdir -p build/test
	erlc -o build/test test/kylix_emsbus_test.erl
	erl -pa build/stage2 -pa build/test -noshell -eval 'kylix_emsbus_test:run().'

test: test-compat test-emsbus

clean:
	rm -rf build erl_crash.dump test/projects/ems-bus/priv/db
