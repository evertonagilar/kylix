.PHONY: all stage0 stage1 stage2 stage3 bootstrap vm shim env unenv release test test-compat test-vm test-emsbus fetch-emsbus clean

VERSION := 1.0.0
KYLIX_ROOT := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
SRCS = src/kylix_front.erl src/kylix_mid.erl src/kylix_beam.erl
VM_SRCS = vm/kylix_vm.rs vm/kylix_bif.rs

all: bootstrap shim vm test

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
	@erl -noshell -eval 'Fs = ["build/stage2/kylix_front.beam", "build/stage2/kylix_mid.beam", "build/stage2/kylix_beam.beam"], lists:foreach(fun(F) -> {ok, {_, [{compile_info, Info}]}} = beam_lib:chunks(F, [compile_info]), "kylix-$(VERSION)" = proplists:get_value(version, Info) end, Fs), io:format("SELF-HOSTING STAMP OK: all Stage-2 beams stamped \"kylix-$(VERSION)\"~n"), halt(0).'
	@sha256sum build/stage1/*.beam build/stage2/*.beam
	@echo "BOOTSTRAP FIXPOINT OK: Stage 1 and Stage 2 are byte-for-byte identical!"

vm: $(VM_SRCS)
	@mkdir -p build
	rustc --edition 2021 -O vm/kylix_vm.rs -o build/kylix_vm
	@./build/kylix_vm --version

stage3: bootstrap vm
	@rm -rf build/stage3 && mkdir -p build/stage3
	./build/kylix_vm -pa build/stage2 -main kylix_beam -o build/stage3 $(SRCS)
	@diff -rq build/stage2 build/stage3
	@sha256sum build/stage2/*.beam build/stage3/*.beam
	@echo "STAGE-3 VM SELF-HOSTING OK: Kylix VM compiled Kylix identically to OTP 29 (zero erl/beam.smp)!"

test-vm: stage3 shim
	@mkdir -p build/vm_test build/stage3_shim
	./build/kylix_vm -pa build/stage3 -main kylix_beam -o build/vm_test test/kylix_vm_test.erl
	./build/kylix_vm -pa build/vm_test -main kylix_vm_test
	./build/kylix_vm -pa build/stage3 -main kylix_beam -o build/stage3_shim shim/compile.erl
	@diff -q build/shim/compile.beam build/stage3_shim/compile.beam
	@echo "KYLIX VM TEST OK: 13/13 runtime suites + Stage-3 compiler & shim fixpoint verified!"

release: shim vm
	@mkdir -p build/release/kylix-$(VERSION)/ebin build/release/kylix-$(VERSION)/shim build/release/kylix-$(VERSION)/bin build/release/kylix-$(VERSION)/src build/release/kylix-$(VERSION)/vm
	@cp build/stage2/*.beam build/release/kylix-$(VERSION)/ebin/
	@cp build/shim/compile.beam build/release/kylix-$(VERSION)/shim/
	@cp build/kylix_vm bin/kylix-run bin/erlc build/release/kylix-$(VERSION)/bin/
	@cp src/*.erl build/release/kylix-$(VERSION)/src/
	@cp vm/*.rs build/release/kylix-$(VERSION)/vm/
	@cp Makefile README.md build/release/kylix-$(VERSION)/
	@(cd build/release/kylix-$(VERSION) && sha256sum ebin/*.beam shim/*.beam bin/kylix_vm > SHA256SUMS)
	@tar -czf build/release/kylix-$(VERSION).tar.gz -C build/release kylix-$(VERSION)
	@echo "RELEASE OK: build/release/kylix-$(VERSION).tar.gz"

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

test: test-compat test-vm test-emsbus

clean:
	rm -rf build erl_crash.dump test/projects/ems-bus/priv/db
