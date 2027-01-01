.PHONY: all stage0 stage1 stage2 stage3 bootstrap vm shim env unenv release test test-compat test-vm test-bifs test-emsutil test-otp test-fuzz test-emsbus test-emsbus-vm run-emsbus-vm fetch-emsbus fetch-otp-tests clean

VERSION := 1.0.5
KYLIX_ROOT := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
RUSTC := $(shell command -v rustc 2>/dev/null || echo $(HOME)/.cargo/bin/rustc)
SRCS = build/erl/kylix_front.erl build/erl/kylix_mid.erl build/erl/kylix_beam.erl
KS_SRCS = $(wildcard src/*.ks) lib/kylix_ks.ks
VM_SRCS = vm/kylix_vm.rs vm/kylix_bif.rs
ERTS = erts-17.1.4
ERTS_LIB = lib/$(ERTS)
OS_MON = os_mon-2.12.2
comma := ,
PROGRAMS = erl erlexec dyn_erl erlc escript epmd dialyzer typer kylix

# Each target says what it does after ##. It is sed, and not Kylix, because it has to work before Kylix exists.
.PHONY: help help-test
.DEFAULT_GOAL := all
HELP = sed -n 's/^\([a-z][a-z0-9-]*\):.*\#\# \(.*\)/  \1\t\2/p' $(MAKEFILE_LIST) | expand -t 24
help: ## Esta lista
	@echo "Uso: make ALVO"; $(HELP) | grep -v "^  test-\|^  stage"; echo "As suítes de teste, uma por uma: make help-test"
help-test: ## As suítes de teste
	@$(HELP) | grep "^  test"

all: bootstrap shim vm test ## Compila tudo e roda todos os testes

# These compile the compiler, in a third of the time that 8 MB take. The tests keep the 8 MB that any program has.
stage0 stage1 stage2 stage3 bootstrap shim build/erl/.ready: export KYLIX_TARGET ?= 128MB

# The compiler is written in .ks. boot/ has a translator in plain Erlang that makes that of today (seed), which makes
# the Erlang of everything, its own too (build/erl). Compiled from there (self), it has to give the same once more.
translate = erl -noshell -pa $(1) -eval '[case kylix_ks:file(F) of {ok, T} -> ok = file:write_file(filename:join("$(2)", filename:basename(F, ".ks") ++ ".erl"), T); {error, {L, _, W}} -> io:format("~ts:~p: ~ts~n", [F, L, W]), halt(1) end || F <- init:get_plain_arguments()], halt().' -extra $(3)
build/erl/.ready: boot/kylix_ks.erl $(KS_SRCS)
	@mkdir -p build/seed/old build/seed/self build/erl
	erlc +nowarn_types -o build/seed/old boot/kylix_ks.erl
	@$(call translate,build/seed/old,build/seed,lib/kylix_ks.ks)
	erlc +nowarn_types -o build/seed build/seed/kylix_ks.erl
	@$(call translate,build/seed,build/erl,$(KS_SRCS))
	erlc +nowarn_types -o build/seed/self build/erl/kylix_ks.erl
	@$(call translate,build/seed/self,build/seed/self,lib/kylix_ks.ks)
	@diff build/erl/kylix_ks.erl build/seed/self/kylix_ks.erl
	@touch $@

stage0: build/erl/.ready ## O compilador, compilado pelo Erlang que houver
	@mkdir -p build/stage0
	erlc +nowarn_types -o build/stage0 $(SRCS)

stage1: stage0 ## O compilador, compilado por ele mesmo
	@mkdir -p build/stage1
	erl -pa build/stage0 -noshell -eval 'kylix_beam:main(["-o", "build/stage1" | string:split("$(SRCS)", " ", all)]), halt(0).'

stage2: stage1 ## O mesmo, mais uma vez
	@mkdir -p build/stage2
	erl -pa build/stage1 -noshell -eval 'kylix_beam:main(["-o", "build/stage2" | string:split("$(SRCS)", " ", all)]), halt(0).'

bootstrap: stage2 ## Confere que o compilador se compila igual, byte a byte
	@diff -rq build/stage1 build/stage2
	@erl -noshell -eval 'Fs = ["build/stage2/kylix_front.beam", "build/stage2/kylix_mid.beam", "build/stage2/kylix_beam.beam"], lists:foreach(fun(F) -> {ok, {_, [{compile_info, Info}]}} = beam_lib:chunks(F, [compile_info]), "kylix-$(VERSION)" = proplists:get_value(version, Info) end, Fs), io:format("SELF-HOSTING STAMP OK: all Stage-2 beams stamped \"kylix-$(VERSION)\"~n"), halt(0).'
	@sha256sum build/stage1/*.beam build/stage2/*.beam
	@echo "BOOTSTRAP FIXPOINT OK: Stage 1 and Stage 2 are byte-for-byte identical!"

.PHONY: otp
otp: build/otp/.ready ## As bibliotecas do Erlang/OTP, compiladas pelo Kylix

build/otp/.ready: Dockerfile boot/kylix_ks.erl $(KS_SRCS) shim/compile.erl test/kylix_otp_lib.erl $(wildcard lib/* lib/include/*)
	rm -rf build/otp.new
	docker build --target otp-runtime --output type=local,dest=build/otp.new .
	@test -s build/otp.new/lib/$(ERTS)/ebin/init.beam && test -s build/otp.new/bin/start.boot
	rm -rf build/otp && mv build/otp.new build/otp
	@touch $@

vm: otp build/kylix_vm programs ## O Kylix pronto para usar, em build/otp. Comece por aqui
	@./build/kylix_vm --version

# FAST=1 compiles with the rustc of this computer and without the profile: half of the time, for trying a change.
build/kylix_vm: build/otp/.ready $(VM_SRCS) boot/kylix_stencils.erl
ifdef FAST
	RUSTC_BOOTSTRAP=1 $(RUSTC) --edition 2021 -O -C codegen-units=1 -C panic=abort -C relocation-model=static -C no-redzone=yes --cfg stencils --crate-type=lib --emit=obj vm/kylix_vm.rs -o build/stencils.o
	erlc -o build boot/kylix_stencils.erl && erl -noinput -pa build -eval 'kylix_stencils:main(["build/stencils.o", "build/stencils.bin"]), halt().'
	$(RUSTC) --edition 2021 -O -C codegen-units=1 -C panic=abort -C lto=fat vm/kylix_vm.rs -o $@
else
	docker build --target vm-program --output type=local,dest=build/vm .
	@cp --remove-destination build/vm/kylix_vm $@ && touch $@
endif

# One executable with the names of the programs of ERTS, as busybox does.
.PHONY: programs
programs: build/kylix_vm ## Os nomes dos programas (erl, erlc, kylix...) em build/otp/bin
	@mkdir -p build/otp/$(ERTS)/bin
	@[ build/kylix_vm -ef build/otp/$(ERTS)/bin/beam.smp ] || ln -f build/kylix_vm build/otp/$(ERTS)/bin/beam.smp 2>/dev/null || cp build/kylix_vm build/otp/$(ERTS)/bin/beam.smp
	@# The ones that are there already stay: two make at the same time would fail.
	@for p in $(PROGRAMS); do [ -e build/otp/$(ERTS)/bin/$$p ] || ln -sfn beam.smp build/otp/$(ERTS)/bin/$$p; [ -e build/otp/bin/$$p ] || ln -sfn ../$(ERTS)/bin/$$p build/otp/bin/$$p; done
	@mkdir -p build/otp/lib/$(OS_MON)/priv/bin
	@for p in memsup cpu_sup; do [ -e build/otp/lib/$(OS_MON)/priv/bin/$$p ] || ln -sfn ../../../../$(ERTS)/bin/beam.smp build/otp/lib/$(OS_MON)/priv/bin/$$p; done

stage3: bootstrap vm ## O mesmo, na VM do Kylix
	@rm -rf build/stage3 && mkdir -p build/stage3
	./build/kylix_vm -pa build/stage2 -main kylix_beam -o build/stage3 $(SRCS)
	@diff -rq build/stage2 build/stage3
	@sha256sum build/stage2/*.beam build/stage3/*.beam
	@echo "STAGE-3 VM SELF-HOSTING OK: Kylix VM compiled Kylix identically to OTP 29 (zero erl/beam.smp)!"

test-vm: stage3 shim ## A VM
	@mkdir -p build/vm_test build/stage3_shim
	./build/kylix_vm -pa build/stage3 -main kylix_beam -o build/vm_test test/kylix_vm_test.erl
	@# The case of the huge terms takes as long as all the others together.
	./build/kylix_vm -pa build/vm_test -pa build/stage3 -main kylix_vm_test huge_terms & slow=$$!; \
	./build/kylix_vm -pa build/vm_test -pa build/stage3 -main kylix_vm_test except huge_terms && wait $$slow
	./build/kylix_vm -pa build/stage3 -main kylix_beam -o build/stage3_shim shim/compile.erl
	@diff -q build/shim/compile.beam build/stage3_shim/compile.beam
	@echo "KYLIX VM TEST OK: all runtime suites + Stage-3 compiler & shim fixpoint verified!"

# All of Kylix in one file. otp/bin has erl, erlc and kylix, and needs nothing else.
release: shim vm ## O Kylix em um arquivo para distribuir
	@mkdir -p build/release/kylix-$(VERSION)/ebin build/release/kylix-$(VERSION)/shim build/release/kylix-$(VERSION)/bin build/release/kylix-$(VERSION)/src build/release/kylix-$(VERSION)/vm
	@cp build/stage2/*.beam build/release/kylix-$(VERSION)/ebin/
	@cp build/shim/compile.beam build/release/kylix-$(VERSION)/shim/
	@cp build/kylix_vm build/release/kylix-$(VERSION)/bin/
	@cp -R build/otp build/release/kylix-$(VERSION)/
	@cp src/*.ks build/erl/*.erl build/release/kylix-$(VERSION)/src/
	@cp vm/*.rs build/release/kylix-$(VERSION)/vm/
	@cp Makefile README.md build/release/kylix-$(VERSION)/
	@(cd build/release/kylix-$(VERSION) && sha256sum ebin/*.beam shim/*.beam bin/kylix_vm $$(find otp -type f) > SHA256SUMS)
	@tar -czf build/release/kylix-$(VERSION).tar.gz -C build/release kylix-$(VERSION)
	@echo "RELEASE OK: build/release/kylix-$(VERSION).tar.gz"

shim: bootstrap ## O módulo compile, para os programas que chamam o compilador
	@mkdir -p build/shim
	erl -pa build/stage2 -noshell -eval 'kylix_beam:main(["-o", "build/shim", "shim/compile.erl"]), halt(0).'
	@echo "SHIM OK: build/shim/compile.beam compiled by Stage-2 Kylix"

env: ## Mostra como usar este Kylix no terminal: eval "$(make env)"
	@if [ ! -x "$(KYLIX_ROOT)/build/otp/bin/erl" ]; then \
		$(MAKE) --no-print-directory vm >&2; \
	fi
	@echo 'export KYLIX_ROOT="$(KYLIX_ROOT)"'
	@echo 'export PATH="$(KYLIX_ROOT)/build/otp/bin:$$PATH"'
	@echo '# Para ativar neste terminal: eval "$$(make env)"'

unenv: ## Desfaz o env: eval "$(make unenv)"
	@echo 'unset KYLIX_ROOT'
	@echo 'export PATH="$$(echo "$$PATH" | tr ":" "\n" | grep -vx "$(KYLIX_ROOT)/build/otp/bin" | paste -sd: -)"'
	@echo '# Para desativar neste terminal: eval "$$(make unenv)"'

# kubectl on the k3s-replica of this computer. The address of the container changes when it is created again, and so the
# file is made from it each time, in the same place: the terminals that use it need nothing else. The file that was there
# the first time is kept as .bak. NS is the namespace that kubectl uses without -n.
.PHONY: kubeconfig
K3S ?= k3s-replica
NS ?= d-unb-servicos
KUBECONFIG_FILE = $(HOME)/.kube/$(K3S).yaml
kubeconfig: ## O kubectl no k3s-replica deste computador
	@mkdir -p "$(dir $(KUBECONFIG_FILE))"
	@ip="$$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' $(K3S) 2>/dev/null | cut -d' ' -f1)"; \
	test -n "$$ip" || { echo "the container $(K3S) is not running: docker start $(K3S)" >&2; exit 1; }; \
	config="$$(docker exec $(K3S) cat /etc/rancher/k3s/k3s.yaml)" || exit 1; \
	f="$(KUBECONFIG_FILE)"; if [ -e "$$f" ] && [ ! -e "$$f.bak" ]; then cp -p "$$f" "$$f.bak" || exit 1; fi; \
	umask 077; echo "$$config" | sed -e "s|https://127.0.0.1:6443|https://$$ip:6443|" -e 's/: default$$/: $(K3S)/' \
		-e 's/^    user: $(K3S)$$/&\n    namespace: $(NS)/' > "$$f"
	@echo 'export KUBECONFIG="$(KUBECONFIG_FILE)"'
	@if [ "$$KUBECONFIG" = "$(KUBECONFIG_FILE)" ]; then echo '# Este terminal já usa o arquivo: o kubectl está pronto'; \
	else echo '# Este terminal ainda não usa o arquivo. Para ativar: eval "$$(make kubeconfig)"'; fi

test-compat: bootstrap ## O compilador contra o erlc oficial
	@mkdir -p build/test
	erlc -o build/test test/kylix_compat_test.erl
	erl -pa build/stage2 -pa build/test -noshell -eval 'kylix_compat_test:run().'

fetch-emsbus: ## Baixa o ems-bus
	@if [ ! -d test/projects/erlangms/ems-bus ]; then \
		mkdir -p test/projects/erlangms && git clone --depth 1 https://github.com/erlangMS/ems-bus.git test/projects/erlangms/ems-bus; \
	fi

test-emsbus: vm fetch-emsbus ## O ems-bus compilado pelo Kylix
	@mkdir -p build/test
	./build/otp/bin/erlc -o build/test test/kylix_emsbus_test.erl
	./build/otp/bin/erl -pa build/test -noshell -eval 'kylix_emsbus_test:run().'

run-emsbus-vm: vm fetch-emsbus ## Inicia o ems-bus na VM do Kylix
	@if [ ! -d $(KYLIX_ROOT)/test/projects/erlangms/ems-bus/_build/default/lib/ems_bus/ebin ]; then \
		(cd test/projects/erlangms/ems-bus && PATH="$(KYLIX_ROOT)/build/otp/bin:$$PATH" ./build.sh); \
	fi
	@cd test/projects/erlangms/ems-bus && "$(KYLIX_ROOT)/build/kylix_vm" -sname emsbus -setcookie erlangms \
		$$(for d in $(KYLIX_ROOT)/test/projects/erlangms/ems-bus/_build/default/lib/*/ebin; do printf -- "-pa %s " "$$d"; done) \
		-noinput -eval 'application:ensure_all_started(os_mon), ems_bus:start()'

test-emsbus-vm: vm fetch-emsbus ## O ems-bus na VM do Kylix
	@if [ ! -d $(KYLIX_ROOT)/test/projects/erlangms/ems-bus/_build/default/lib/ems_bus/ebin ]; then \
		(cd test/projects/erlangms/ems-bus && PATH="$(KYLIX_ROOT)/build/otp/bin:$$PATH" ./build.sh); \
	fi
	@mkdir -p build/test
	./build/otp/bin/kylix erl -o build/test test/kylix_emsbus_vm_test.ks >/dev/null
	./build/otp/bin/erlc -o build/test build/test/kylix_emsbus_vm_test.erl
	./build/otp/bin/erl -pa build/test -noinput -eval 'kylix_emsbus_vm_test:run(["$(KYLIX_ROOT)"]).'

fetch-otp-tests: ## Baixa os testes do compilador do OTP
	@if [ ! -f test/projects/otp_compiler_test/test_lib.erl ]; then \
		mkdir -p test/projects/otp_compiler_test; \
		BASE="https://raw.githubusercontent.com/erlang/otp/OTP-28.0/lib/compiler/test"; \
		for f in test_lib.erl andor_SUITE.erl apply_SUITE.erl bif_SUITE.erl bs_construct_SUITE.erl \
		         bs_match_SUITE.erl float_SUITE.erl fun_SUITE.erl lc_SUITE.erl map_SUITE.erl \
		         match_SUITE.erl maybe_SUITE.erl mc_SUITE.erl receive_SUITE.erl record_SUITE.erl \
		         trycatch_SUITE.erl; do \
			curl -fsSL "$$BASE/$$f" -o "test/projects/otp_compiler_test/$$f"; \
		done; \
	fi

test-otp: bootstrap vm fetch-otp-tests ## Os testes do compilador do OTP
	@mkdir -p build/test build/otp_test
	erlc -o build/test test/kylix_otp_test.erl
	erl -pa build/stage2 -pa build/test -noshell -eval 'kylix_otp_test:run().'

test-fuzz: bootstrap vm ## Programas sorteados, contra o erlc oficial
	@mkdir -p build/test build/fuzz
	erlc -o build/test test/kylix_fuzz_test.erl
	erl -pa build/stage2 -pa build/test -noshell -eval 'kylix_fuzz_test:run().'

# The code generated for the libraries of OTP, checked by its beam_validator.
.PHONY: test-valid
test-valid: bootstrap ## Os módulos do OTP passam no validador
	@mkdir -p build/test
	erlc -o build/test test/kylix_valid_test.erl
	KYLIX_TARGET=256MB erl -pa build/stage2 -pa build/test -noshell -eval 'kylix_valid_test:run([stdlib, kernel, compiler, ssl, public_key, crypto, inets, mnesia, sasl, asn1, xmerl, ssh, parsetools, tools, syntax_tools]).'

test-bifs: bootstrap vm ## As funções internas, contra o Erlang oficial
	@mkdir -p build/test build/bif_test
	erlc -o build/test test/kylix_bif_test.erl
	erl -pa build/stage2 -pa build/test -noshell -eval 'kylix_bif_test:run().'

test-emsutil: bootstrap vm fetch-emsbus ## Quinze módulos do ems-bus, contra o Erlang oficial
	@mkdir -p build/test build/emsutil_test
	erlc -o build/test test/kylix_emsutil_test.erl
	erl -pa build/stage2 -pa build/test -noshell -eval 'kylix_emsutil_test:run().'

# A epmd of its own, so as not to depend on the one of the computer. OTHER may be the erl of an
# official installation: the two have to understand each other.
.PHONY: test-dist
OTHER ?= $(KYLIX_ROOT)/build/otp/bin/erl
test-dist: vm ## Nós que conversam: Kylix e Erlang oficial
	@mkdir -p build/test
	./build/otp/bin/erlc -o build/test test/kylix_dist_test.erl
	@cd build/test && export ERL_EPMD_PORT=4398 && \
		{ timeout 60 $(OTHER) -noinput -name b@127.0.0.1 -setcookie kylix & } && sleep 1 && \
		timeout 60 ../otp/bin/erl -noinput -name a@127.0.0.1 -setcookie kylix -eval "kylix_dist_test:run('b@127.0.0.1')"

# Helpers: replacing and adding functions of modules already compiled.
.PHONY: test-helper
test-helper: vm ## Os helpers
	@mkdir -p build/test
	./build/otp/bin/erlc -o build/test test/kylix_helper_test.erl
	@cd build/test && timeout 100 ../otp/bin/erl -noinput -eval "kylix_helper_test:run()."

# The libraries of lib/, on Kylix and on the official Erlang (OTHER).
.PHONY: test-grammar
test-grammar: vm ## kylix_grammar
	@mkdir -p build/test build/test/other
	./build/otp/bin/erlc -o build/test test/kylix_grammar_test.erl
	@cd build/test && timeout 100 ../otp/bin/erl -noinput -eval "kylix_grammar_test:run()."
	@cd build/test && $(OTHER) -noinput -eval "[{ok,_} = compile:file(F, [{outdir,\"other\"}, nowarn_types]) || F <- [\"../otp/lib/kylix-$(VERSION)/src/kylix_grammar.erl\"]], code:add_patha(\"other\"), [{ok,_} = compile:file(F, [{outdir,\"other\"}, nowarn_types]) || F <- [\"../otp/lib/kylix-$(VERSION)/src/kylix_template.erl\", \"../../test/kylix_grammar_test.erl\"]], halt()."
	@cd build/test/other && timeout 100 $(OTHER) -noinput -eval "kylix_grammar_test:run()."

# The sources of Kylix, .ks, on Kylix and on OTHER. All the .erl of the compiler, the libraries and OTP stay as they are.
.PHONY: test-ks
test-ks: vm build/erl/.ready ## A linguagem .ks
	@mkdir -p build/test build/test/other
	./build/otp/bin/erlc -o build/test test/kylix_ks_test.erl
	@cd build/test && KYLIX_TARGET=64MB timeout 100 ../otp/bin/erl -noinput -eval 'kylix_ks_test:run("$(KYLIX_ROOT)").'
	@cd build/test && $(OTHER) -noinput -eval '[{ok,_} = compile:file(F, [{outdir,"other"}, nowarn_types]) || F <- ["../erl/kylix_ks.erl", "../otp/lib/kylix-$(VERSION)/src/kylix_string.erl", "../otp/lib/kylix-$(VERSION)/src/kylix_grammar.erl", "../otp/lib/kylix-$(VERSION)/src/kylix_stream.erl", "../../test/kylix_ks_test.erl"]], halt().'
	@cd build/test/other && KYLIX_TARGET=64MB timeout 100 $(OTHER) -noinput -eval 'kylix_ks_test:run("$(KYLIX_ROOT)").'

# Language specification structural checks and compiler conformance (#205).
.PHONY: test-spec
test-spec: vm build/erl/.ready ## Gramática EBNF e casos de conformidade da linguagem
	@mkdir -p build/test build/test/other
	./build/otp/bin/erlc -o build/test test/kylix_spec_test.erl
	@cd build/test && timeout 100 ../otp/bin/erl -noinput -eval 'kylix_spec_test:run("$(KYLIX_ROOT)").'
	@cd build/test && $(OTHER) -noinput -eval '[{ok,_} = compile:file(F, [{outdir,"other"}, nowarn_types]) || F <- ["../erl/kylix_ks.erl", "../otp/lib/kylix-$(VERSION)/src/kylix_string.erl", "../otp/lib/kylix-$(VERSION)/src/kylix_grammar.erl", "../otp/lib/kylix-$(VERSION)/src/kylix_stream.erl", "../otp/lib/kylix-$(VERSION)/src/kylix_request.erl", "../otp/lib/kylix-$(VERSION)/src/kylix_context.erl", "../otp/lib/kylix-$(VERSION)/src/kylix_response.erl", "../../test/kylix_spec_test.erl"]], halt().'
	@cd build/test/other && timeout 100 $(OTHER) -noinput -eval 'kylix_spec_test:run("$(KYLIX_ROOT)").'

.PHONY: test-security
test-security: vm build/erl/.ready build/deps/.web ## Kylix Security core contracts, DSL e providers oauth2/local (#199-#203)
	@mkdir -p build/test/security build/test/other/security
	./build/otp/bin/kylix erl -o build/test/security lib/kylix_security.ks lib/kylix_authenticator.ks lib/kylix_authorizer.ks lib/kylix_identity_manager.ks lib/kylix_keycloak.ks lib/kylix_kauth.ks lib/kylix_jwt.ks lib/kylix_issuer.ks lib/kylix_oauth2.ks lib/kylix_password.ks lib/kylix_db_port.ks lib/kylix_db.ks lib/kylix_db_migration.ks lib/kylix_db_owner.ks lib/kylix_oauth2_server.ks lib/kylix_local_store.ks lib/kylix_local_auth.ks lib/kylix_auth.ks lib/kylix_session.ks lib/kylix_oidc.ks lib/kylix_login.ks lib/kylix_cli_login.ks lib/kylix_request.ks lib/kylix_response.ks lib/kylix_flash.ks test/kylix_security_test.ks test/kylix_security_dsl_test.ks test/kylix_local_auth_test.ks test/kylix_oauth2_test.ks test/kylix_oauth2_server_test.ks test/kylix_login_test.ks
	./build/otp/bin/erlc -I lib/include -o build/test/security build/test/security/kylix_security.erl build/test/security/kylix_authenticator.erl build/test/security/kylix_authorizer.erl build/test/security/kylix_identity_manager.erl build/test/security/kylix_keycloak.erl build/test/security/kylix_kauth.erl build/test/security/kylix_jwt.erl build/test/security/kylix_issuer.erl build/test/security/kylix_oauth2.erl build/test/security/kylix_password.erl build/test/security/kylix_db_port.erl build/test/security/kylix_db.erl build/test/security/kylix_db_migration.erl build/test/security/kylix_db_owner.erl build/test/security/kylix_oauth2_server.erl build/test/security/kylix_local_store.erl build/test/security/kylix_local_auth.erl build/test/security/kylix_auth.erl build/test/security/kylix_session.erl build/test/security/kylix_oidc.erl build/test/security/kylix_login.erl build/test/security/kylix_cli_login.erl build/test/security/kylix_request.erl build/test/security/kylix_response.erl build/test/security/kylix_flash.erl build/test/security/kylix_security_test.erl build/test/security/kylix_security_dsl_test.erl build/test/security/kylix_local_auth_test.erl build/test/security/kylix_oauth2_test.erl build/test/security/kylix_oauth2_server_test.erl build/test/security/kylix_login_test.erl
	@cd build/test/security && timeout 60 ../../otp/bin/erl -pa . -noinput -eval "kylix_security_test:run()."
	@cd build/test/security && timeout 60 ../../otp/bin/erl -pa . ../../deps/*/ebin -noinput -eval "kylix_security_dsl_test:run()."
	@cd build/test/security && timeout 60 ../../otp/bin/erl -pa . -noinput -eval "kylix_local_auth_test:run()."
	@cd build/test/security && timeout 60 ../../otp/bin/erl -pa . -noinput -eval "kylix_oauth2_test:run()."
	@cd build/test/security && timeout 60 ../../otp/bin/erl -pa . -noinput -eval "kylix_oauth2_server_test:run()."
	@cd build/test/security && KYLIX_TARGET=32MB timeout 100 ../../otp/bin/erl -pa . -noinput -eval "kylix_login_test:run()."
	@cd build/test/security && $(OTHER) -noinput -eval 'code:add_patha("../other/security"), [{ok,_} = compile:file(F, [{outdir,"../other/security"}, {i,"../../../lib/include"}, nowarn_types]) || F <- ["../../erl/kylix_ks.erl", "../../otp/lib/kylix-$(VERSION)/src/kylix_string.erl", "../../otp/lib/kylix-$(VERSION)/src/kylix_grammar.erl", "../../otp/lib/kylix-$(VERSION)/src/kylix_template.erl", "../../otp/lib/kylix-$(VERSION)/src/kylix_jinja.erl", "../../otp/lib/kylix-$(VERSION)/src/kylix_jinja_run.erl", "../../otp/lib/kylix-$(VERSION)/src/kylix_jinja_filters.erl", "../../otp/lib/kylix-$(VERSION)/src/kylix_stream.erl", "../../otp/lib/kylix-$(VERSION)/src/kylix_flow.erl", "../../otp/lib/kylix-$(VERSION)/src/kylix_native_deps.erl", "../../otp/lib/kylix-$(VERSION)/src/kylix_yaml.erl", "../../otp/lib/kylix-$(VERSION)/src/kylix_context.erl", "../../otp/lib/kylix-$(VERSION)/src/kylix_duration.erl", "../../otp/lib/kylix-$(VERSION)/src/kylix_env.erl", "../../otp/lib/kylix-$(VERSION)/src/kylix_config.erl", "../../otp/lib/kylix-$(VERSION)/src/kylix_kv.erl", "../../otp/lib/kylix-$(VERSION)/src/kylix_kv_provider.erl", "../../otp/lib/kylix-$(VERSION)/src/kylix_kv_memory.erl", "../../otp/lib/kylix-$(VERSION)/src/kylix_kv_sqlite.erl", "../../otp/lib/kylix-$(VERSION)/src/kylix_cert.erl", "kylix_security.erl", "kylix_authenticator.erl", "kylix_authorizer.erl", "kylix_identity_manager.erl", "kylix_keycloak.erl", "kylix_kauth.erl", "kylix_jwt.erl", "kylix_issuer.erl", "kylix_oauth2.erl", "kylix_password.erl", "kylix_db_port.erl", "kylix_db.erl", "kylix_db_migration.erl", "kylix_db_owner.erl", "kylix_oauth2_server.erl", "kylix_local_store.erl", "kylix_local_auth.erl", "kylix_auth.erl", "kylix_session.erl", "kylix_oidc.erl", "kylix_login.erl", "kylix_cli_login.erl", "kylix_request.erl", "kylix_response.erl", "kylix_flash.erl", "kylix_security_test.erl", "kylix_security_dsl_test.erl", "kylix_local_auth_test.erl", "kylix_oauth2_test.erl", "kylix_oauth2_server_test.erl", "kylix_login_test.erl"]], halt().'
	@cd build/test/security && timeout 60 $(OTHER) -noinput -pa ../other/security -eval "kylix_security_test:run()."
	@cd build/test/security && timeout 60 $(OTHER) -noinput -pa ../other/security ../../deps/*/ebin -eval "kylix_security_dsl_test:run()."
	@cd build/test/security && KYLIX_DB_HELPER="$(CURDIR)/build/otp/lib/kylix-$(VERSION)/priv/bin/kylix-db-helper" timeout 60 $(OTHER) -noinput -pa ../other/security -eval "kylix_local_auth_test:run()."
	@cd build/test/security && timeout 60 $(OTHER) -noinput -pa ../other/security -eval "kylix_oauth2_test:run()."
	@cd build/test/security && KYLIX_DB_HELPER="$(CURDIR)/build/otp/lib/kylix-$(VERSION)/priv/bin/kylix-db-helper" KYLIX_TARGET=32MB timeout 100 $(OTHER) -noinput -pa ../other/security -eval "kylix_login_test:run()."
	@cd build/test/security && timeout 60 $(OTHER) -noinput -pa ../other/security -eval "kylix_oauth2_server_test:run()."

.PHONY: test-ldap
test-ldap: vm ## kylix_ldap com um OpenLDAP de verdade, em um contêiner só deste teste
	@rm -rf build/test/ldap && mkdir -p build/test/ldap/tls
	./build/otp/bin/kylix erl -o build/test/ldap test/kylix_ldap_test.ks
	./build/otp/bin/erlc -o build/test/ldap build/test/ldap/kylix_ldap_test.erl
	@docker build -q -t kylix-ldap-test test/ldap >/dev/null
	@cd build/test/ldap && ../../otp/bin/erl -pa . -noinput -eval 'kylix_ldap_test:certificate("tls").' && chmod 644 tls/*
	@docker run -d --rm --name kylix-ldap-test -p 127.0.0.1:18389:389 -p 127.0.0.1:18636:636 -v $(CURDIR)/build/test/ldap/tls:/tls:ro kylix-ldap-test >/dev/null
	@cd build/test/ldap && timeout 100 ../../otp/bin/erl -pa . -noinput -eval 'kylix_ldap_test:run(18389, 18636, <<"tls/ca.crt">>).'; Status=$$?; docker stop kylix-ldap-test >/dev/null; exit $$Status

KEYCLOAK ?= quay.io/keycloak/keycloak:26.4
.PHONY: test-keycloak
test-keycloak: vm ## O provider oauth2 com um Keycloak de verdade, em um contêiner só deste teste
	@mkdir -p build/test/keycloak
	./build/otp/bin/kylix erl -o build/test/keycloak test/kylix_keycloak_test.ks
	./build/otp/bin/erlc -o build/test/keycloak build/test/keycloak/kylix_keycloak_test.erl
	@docker run -d --rm --name kylix-keycloak-test -p 127.0.0.1:18081:8080 -e KC_BOOTSTRAP_ADMIN_USERNAME=admin -e KC_BOOTSTRAP_ADMIN_PASSWORD=admin $(KEYCLOAK) start-dev >/dev/null
	@cd build/test/keycloak && timeout 200 ../../otp/bin/erl -pa . -noinput -eval 'kylix_keycloak_test:run(<<"http://127.0.0.1:18081">>).'; Status=$$?; docker stop kylix-keycloak-test >/dev/null; exit $$Status

test-semantic: vm build/erl/.ready ## Semantic Engine (#189-#196)
	@mkdir -p build/test/semantic
	./build/otp/bin/kylix erl -o build/test/semantic lib/kylix_semantic.ks lib/kylix_check.ks lib/kylix_diag.ks lib/kylix_semantic_provider.ks lib/kylix_semantic_cli.ks lib/kylix_semantic_mcp.ks lib/kylix_effects.ks lib/kylix_contracts.ks lib/kylix_mailbox.ks test/kylix_semantic_test.ks test/kylix_semantic_suite_test.ks
	./build/otp/bin/erlc -o build/test/semantic build/test/semantic/kylix_semantic.erl build/test/semantic/kylix_check.erl build/test/semantic/kylix_diag.erl build/test/semantic/kylix_semantic_provider.erl build/test/semantic/kylix_semantic_cli.erl build/test/semantic/kylix_semantic_mcp.erl build/test/semantic/kylix_effects.erl build/test/semantic/kylix_contracts.erl build/test/semantic/kylix_mailbox.erl build/test/semantic/kylix_semantic_test.erl build/test/semantic/kylix_semantic_suite_test.erl
	@cd build/test/semantic && KYLIX_TARGET=128MB timeout 100 ../../otp/bin/erl -pa . -noinput -eval 'kylix_semantic_test:run("$(KYLIX_ROOT)"), kylix_semantic_suite_test:run("$(KYLIX_ROOT)"), halt().'

# The web framework of lib/, with Cowboy in the versions that RabbitMQ 4.4.2 uses, and with Gun for the client of a WebSocket.
# Again after a change in the compiler: what it generated before may be wrong.
build/deps/.web: src/kylix_beam.ks src/kylix_mid.ks | vm
	@mkdir -p build/deps
	for d in ranch-2.5.0 cowlib-2.23.0 cowboy-2.22.0 gun-2.9.0; do n=$${d%-*}; \
		[ -d build/deps/$$n ] || git -c advice.detachedHead=false clone -q --depth 1 -b $${d#*-} https://github.com/ninenines/$$n build/deps/$$n || exit 1; \
		ERL_LIBS=build/deps ./build/otp/bin/erlc +nowarn_deprecated_catch -I build/deps/$$n/include -pa build/deps/$$n/ebin -o build/deps/$$n/ebin build/deps/$$n/src/*.erl || exit 1; done
	touch $@

.PHONY: test-flash
test-flash: vm build/deps/.web ## kylix_flash
	@mkdir -p build/test build/test/other
	./build/otp/bin/erlc -o build/test test/kylix_flash_test.erl
	@cd build/test && ERL_LIBS=../deps timeout 100 ../otp/bin/erl -noinput -eval "kylix_flash_test:run()."
	@cd build/test && $(OTHER) -noinput -eval "code:add_patha(\"other\"), [{ok,_} = compile:file(F, [{outdir,\"other\"}, nowarn_types]) || F <- [\"../otp/lib/kylix-$(VERSION)/src/kylix_string.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_grammar.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_template.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_jinja.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_jinja_run.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_jinja_filters.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_stream.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_flow.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_request.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_context.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_response.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_security.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_login.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_flash.erl\", \"../../test/kylix_flash_test.erl\"]], halt()."
	@cd build/test/other && ERL_LIBS=../../deps timeout 100 $(OTHER) -noinput -eval "kylix_flash_test:run()."

# The routes beside their functions, the methods of the request, the events, the limit of time, HTTPS, and both sides of a WebSocket
.PHONY: test-web
# The templates in the language of Jinja, on Kylix and on OTHER: each case of test/jinja, that says what the original gives.
.PHONY: test-template jinja-cases
test-template: vm ## Os templates, contra as respostas do Jinja
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_template_test.ks >/dev/null
	./build/otp/bin/erlc -o build/test build/test/kylix_template_test.erl
	@cd build/test && KYLIX_HOME=$(CURDIR) timeout 100 ../otp/bin/erl -noinput -eval "kylix_template_test:run()."
	@cd build/test && $(OTHER) -noinput -eval "code:add_patha(\"other\"), [{ok,_} = compile:file(F, [{outdir,\"other\"}, nowarn_types]) || F <- [\"../otp/lib/kylix-$(VERSION)/src/\" ++ M ++ \".erl\" || M <- [\"kylix_grammar\", \"kylix_template\", \"kylix_jinja\", \"kylix_jinja_run\", \"kylix_jinja_filters\"]] ++ [\"kylix_template_test.erl\"]], halt()."
	@cd build/test/other && KYLIX_HOME=$(CURDIR) timeout 100 $(OTHER) -noinput -eval "kylix_template_test:run()."

# What the original Jinja gives for the cases of test/jinja, the only place with Python: it is the judge, not a part of Kylix.
jinja-cases: ## Pergunta de novo ao Jinja original as respostas dos casos
	@docker build -q -t kylix-jinja:3.1.6 test/jinja >/dev/null
	@docker run --rm -u $(shell id -u) -v $(CURDIR)/test/jinja:/j kylix-jinja:3.1.6 python -I /j/oracle.py $(CHECK)

test-web: vm build/deps/.web ## Pedidos, respostas, sessões e WebSocket
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_web_test.ks
	KYLIX_TARGET=64MB ./build/otp/bin/erlc +type_errors -o build/test build/test/kylix_web_test.erl
	@cd build/test && ERL_LIBS=../deps timeout 100 ../otp/bin/erl -noinput -s kylix_web_test run
	@cd build/test && $(OTHER) -noinput -eval "code:add_patha(\"other\"), [{ok,_} = compile:file(F, [{outdir,\"other\"}, nowarn_types]) || F <- [\"../otp/lib/kylix-$(VERSION)/src/\" ++ M ++ \".erl\" || M <- [\"kylix_string\", \"kylix_grammar\", \"kylix_template\", \"kylix_jinja\", \"kylix_jinja_run\", \"kylix_jinja_filters\", \"kylix_request\", \"kylix_response\", \"kylix_stream\", \"kylix_flow\", \"kylix_security\", \"kylix_login\", \"kylix_flash\"]] ++ [\"kylix_web_test.erl\"]], halt()."
	@cd build/test/other && ERL_LIBS=../../deps timeout 100 $(OTHER) -noinput -s kylix_web_test run

# HTTP/2: the client, with the server of kylix_flash and with one that writes its frames by hand, on Kylix and on the official Erlang.
.PHONY: test-http2
test-http2: vm build/deps/.web ## kylix_http2
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_http2_test.ks
	./build/otp/bin/erlc +type_errors -o build/test build/test/kylix_http2_test.erl
	@cd build/test && ERL_LIBS=../deps timeout 60 ../otp/bin/erl -noinput -s kylix_http2_test run
	@cd build/test && $(OTHER) -noinput -eval "code:add_patha(\"other\"), [{ok,_} = compile:file(F, [{outdir,\"other\"}, nowarn_types]) || F <- [\"../otp/lib/kylix-$(VERSION)/src/\" ++ M ++ \".erl\" || M <- [\"kylix_string\", \"kylix_grammar\", \"kylix_template\", \"kylix_jinja\", \"kylix_jinja_run\", \"kylix_jinja_filters\", \"kylix_request\", \"kylix_response\", \"kylix_stream\", \"kylix_flow\", \"kylix_flash\", \"kylix_http2\"]] ++ [\"kylix_http2_test.erl\"]], halt()."
	@cd build/test/other && ERL_LIBS=../../deps timeout 60 $(OTHER) -noinput -s kylix_http2_test run

# Programs of other languages: JSON-RPC and topics.
.PHONY: test-rpc
test-rpc: vm build/deps/.web ## kylix_rpc
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_rpc_test.ks
	./build/otp/bin/erlc +type_errors -o build/test build/test/kylix_rpc_test.erl
	@cd build/test && ERL_LIBS=../deps timeout 60 ../otp/bin/erl -noinput -s kylix_rpc_test run
	@cd build/test && $(OTHER) -noinput -eval "code:add_patha(\"other\"), [{ok,_} = compile:file(F, [{outdir,\"other\"}, nowarn_types]) || F <- [\"../otp/lib/kylix-$(VERSION)/src/\" ++ M ++ \".erl\" || M <- [\"kylix_string\", \"kylix_grammar\", \"kylix_template\", \"kylix_jinja\", \"kylix_jinja_run\", \"kylix_jinja_filters\", \"kylix_request\", \"kylix_response\", \"kylix_stream\", \"kylix_flow\", \"kylix_flash\", \"kylix_rpc\"]] ++ [\"kylix_rpc_test.erl\"]], halt()."
	@cd build/test/other && ERL_LIBS=../../deps timeout 60 $(OTHER) -noinput -s kylix_rpc_test run

# With curl, and with websocat, by Docker.
.PHONY: test-rpc-others
test-rpc-others: vm build/deps/.web ## kylix_rpc com clientes de outras linguagens
	@mkdir -p build/test
	./build/otp/bin/kylix erl -o build/test test/kylix_rpc_test.ks test/kylix_rpc_others.ks
	./build/otp/bin/erlc +nowarn_deprecated_catch -o build/test build/test/kylix_rpc_test.erl build/test/kylix_rpc_others.erl
	@cd build/test && ERL_LIBS=../deps timeout 60 ../otp/bin/erl -noinput -s kylix_rpc_others run

.PHONY: test-grpc
test-grpc: vm build/deps/.web ## kylix_grpc
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_http2_test.ks test/kylix_grpc_test.ks
	./build/otp/bin/erlc +type_errors -o build/test build/test/kylix_http2_test.erl build/test/kylix_grpc_test.erl
	@cp test/shop.proto build/test/; cp test/shop.proto build/test/other/
	@cd build/test && ERL_LIBS=../deps timeout 60 ../otp/bin/erl -noinput -s kylix_grpc_test run
	@cd build/test && $(OTHER) -noinput -eval "code:add_patha(\"other\"), [{ok,_} = compile:file(F, [{outdir,\"other\"}, nowarn_types]) || F <- [\"../otp/lib/kylix-$(VERSION)/src/\" ++ M ++ \".erl\" || M <- [\"kylix_string\", \"kylix_grammar\", \"kylix_template\", \"kylix_jinja\", \"kylix_jinja_run\", \"kylix_jinja_filters\", \"kylix_flow\", \"kylix_flash\", \"kylix_stream\", \"kylix_http2\", \"kylix_protobuf\", \"kylix_grpc\"]] ++ [\"kylix_http2_test.erl\", \"kylix_grpc_test.erl\"]], halt()."
	@cd build/test/other && ERL_LIBS=../../deps timeout 60 $(OTHER) -noinput -s kylix_grpc_test run

# With the clients of Go and of C++, and the server grpcbin. With Docker.
.PHONY: test-grpc-others
test-grpc-others: vm build/deps/.web ## kylix_grpc com clientes de outras linguagens
	@mkdir -p build/test
	./build/otp/bin/kylix erl -o build/test test/kylix_grpc_test.ks test/kylix_grpc_others.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_grpc_test.erl build/test/kylix_grpc_others.erl
	@cp test/shop.proto build/test/
	@cd build/test && ERL_LIBS=../deps timeout 100 ../otp/bin/erl -noinput -s kylix_grpc_others run

# The conformance of WebSocket, by Autobahn, with Docker. Some fifteen minutes.
.PHONY: test-autobahn
test-autobahn: vm build/deps/.web ## WebSocket, com o Autobahn. Precisa do Docker
	@mkdir -p build/test
	./build/otp/bin/kylix erl -o build/test test/kylix_autobahn.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_autobahn.erl
	@cd build/test && KYLIX_TARGET=64MB ERL_LIBS=../deps ../otp/bin/erl -noinput -s kylix_autobahn run

# HTTP/1.1, HTTP/2, WebSocket and gRPC in numbers: docs/REDE.md
.PHONY: bench-net
bench-net: vm build/deps/.web ## Mede a rede
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_http2_test.ks test/kylix_netbench.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_http2_test.erl build/test/kylix_netbench.erl
	@cd build/test && echo "Kylix $(CURDIR)/build/otp/bin/erl" | ERL_LIBS=../deps KYLIX_TARGET=256MB ../otp/bin/erl -noshell -s kylix_netbench run

# The official conformance of HTTP/2, with Docker and the image summerwind/h2spec.
.PHONY: test-h2spec
test-h2spec: vm build/deps/.web ## HTTP/2, com o h2spec. Precisa do Docker
	@mkdir -p build/test
	./build/otp/bin/kylix erl -o build/test test/kylix_h2spec.ks test/kylix_http2_test.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_h2spec.erl build/test/kylix_http2_test.erl
	@cd build/test && ERL_LIBS=../deps timeout 100 ../otp/bin/erl -noinput -s kylix_h2spec run

.PHONY: test-reconcile
test-reconcile: vm ## kylix_reconcile
	@mkdir -p build/test build/test/other
	./build/otp/bin/erlc -o build/test test/kylix_reconcile_test.erl
	@cd build/test && timeout 100 ../otp/bin/erl -noinput -eval "kylix_reconcile_test:run()."
	@cd build/test && $(OTHER) -noinput -eval "code:add_patha(\"other\"), [{ok,_} = compile:file(F, [{outdir,\"other\"}, nowarn_types]) || F <- [\"../otp/lib/kylix-$(VERSION)/src/kylix_reconcile.erl\", \"../../test/kylix_reconcile_test.erl\"]], halt()."
	@cd build/test/other && timeout 100 $(OTHER) -noinput -eval "kylix_reconcile_test:run()."

# Streams, on Kylix and on the official Erlang.
.PHONY: test-stream test-json test-query-provider test-native-deps test-db test-sqlite test-sql test-properties test-config test-context test-layout
test-sqlite: vm build/erl/.ready ## SQLite real via SQLx helper (#166): :memory:, arquivo, tx, cursor e executável
	@mkdir -p build/test
	./build/otp/bin/kylix erl -o build/test test/kylix_sqlite_real_test.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_sqlite_real_test.erl
	@cd build/test && timeout 180 ../otp/bin/erl -noinput -eval "kylix_sqlite_real_test:run(), halt()."

test-sql: vm build/erl/.ready ## Kylix SQL (-sql) e tipos derivados contra SQLite real (#236)
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_sql_test.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_sql_test.erl
	@cd build/test && timeout 180 ../otp/bin/erl -noinput -eval "kylix_sql_test:run()."

test-layout: vm build/erl/.ready ## Standard Project Layout (#183) + kylix new (#184) + Config executável (#182)
	@mkdir -p build/test
	./build/otp/bin/kylix erl -o build/test test/kylix_layout_test.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_layout_test.erl
	@cd build/test && timeout 180 ../otp/bin/erl -noinput -eval "kylix_layout_test:run(), halt()."

test-config: vm build/erl/.ready ## Kylix Config (#182): application.yaml, envfile, placeholders e Typed Properties
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_config_test.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_config_test.erl
	@cd build/test && timeout 100 ../otp/bin/erl -noinput -eval "kylix_config_test:run(), halt()."
	@cd build/test && $(OTHER) -noinput -eval "code:add_patha(\"other\"), [{ok,_} = compile:file(F, [{outdir,\"other\"}, nowarn_types]) || F <- [\"../otp/lib/kylix-$(VERSION)/src/kylix_stream.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_query_provider.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_yaml.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_context.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_duration.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_env.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_config.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_kv.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_kv_provider.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_kv_memory.erl\", \"kylix_config_test.erl\"]], halt()."
	@cd build/test/other && timeout 100 $(OTHER) -noinput -eval "kylix_config_test:run(), halt()."

# The contexts and -configfile. The modules of kylix_flash too: it says who asks.
CONTEXT_MODULES = kylix_ks kylix_string kylix_grammar kylix_template kylix_jinja kylix_jinja_run kylix_jinja_filters kylix_stream kylix_flow kylix_query_provider kylix_yaml kylix_context kylix_duration kylix_env kylix_config kylix_kv kylix_kv_provider kylix_kv_memory kylix_request kylix_response kylix_security kylix_login kylix_native_deps kylix_db_port kylix_db kylix_flash
# The provider distributed and its group
CLUSTER_MODULES = kylix_cert kylix_consensus kylix_cluster_link kylix_cluster_data kylix_cluster_kubernetes kylix_cluster_join kylix_cluster kylix_kv_distributed
.PHONY: test-context bench-context test-kv test-kv-redis
test-context: vm build/erl/.ready ## Contextos e -configfile (#251, #252): leitura, inicialização, eventos, isolamento e principal
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_context_test.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_context_test.erl
	@cd build/test && KYLIX_TARGET=64MB timeout 100 ../otp/bin/erl -noinput -eval "kylix_context_test:run(), halt()."
	@cd build/test && $(OTHER) -noinput -eval 'code:add_patha("other"), [{ok,_} = compile:file(F, [{outdir,"other"}, debug_info, {i,"../../lib/include"}, nowarn_types]) || F <- [$(foreach M,$(CONTEXT_MODULES),"../otp/lib/kylix-$(VERSION)/src/$(M).erl"$(comma)) "kylix_context_test.erl"]], halt().'
	@cd build/test/other && timeout 100 $(OTHER) -noinput -eval "kylix_context_test:run(), halt()."

# The stores of -kv. The helper of SQLite is not there on the official Erlang.
KV_TEST = ./build/otp/bin/kylix erl -o build/test test/kylix_kv_test.ks && ./build/otp/bin/erlc -o build/test build/test/kylix_kv_test.erl
test-kv: vm build/erl/.ready ## Stores de chave e valor, -kv (#253): o contrato com memória e SQLite, configuração, tipos e erros
	@mkdir -p build/test
	$(KV_TEST)
	@cd build/test && KYLIX_TARGET=64MB timeout 200 ../otp/bin/erl -noinput -eval "kylix_kv_test:run(), halt()."
	@mkdir -p build/test/other/kv
	@cd build/test && $(OTHER) -noinput -eval 'code:add_patha("other/kv"), [{ok,_} = compile:file(F, [{outdir,"other/kv"}, debug_info, {i,"../../lib/include"}, nowarn_types]) || F <- [$(foreach M,$(CONTEXT_MODULES) kylix_redis kylix_kv_redis kylix_kv_sqlite $(CLUSTER_MODULES),"../otp/lib/kylix-$(VERSION)/src/$(M).erl"$(comma)) "kylix_kv_test.erl"]], halt().'
	@cd build/test/other/kv && timeout 100 $(OTHER) -noinput -eval "kylix_kv_test:official(), halt()."

test-kv-redis: vm build/erl/.ready ## O mesmo contrato com um Redis real, em um contêiner (Docker)
	@mkdir -p build/test
	$(KV_TEST)
	@cd build/test && KYLIX_TARGET=64MB timeout 200 ../otp/bin/erl -noinput -eval "kylix_kv_test:redis(), halt()."

# The sessions. The local accounts have the helper of SQLite, on the official Erlang too.
SESSION_TEST = ./build/otp/bin/kylix erl -o build/test test/kylix_session_test.ks && ./build/otp/bin/erlc -o build/test build/test/kylix_session_test.erl
SESSION_MODULES = kylix_redis kylix_kv_redis kylix_kv_sqlite kylix_session kylix_auth kylix_authenticator kylix_authorizer kylix_identity_manager kylix_keycloak kylix_kauth kylix_jwt kylix_issuer kylix_oauth2 kylix_oidc kylix_password kylix_db_migration kylix_db_owner kylix_local_store kylix_local_auth kylix_cert
.PHONY: test-session test-session-redis
test-session: vm build/erl/.ready ## Sessões, -session (#255): o serviço com memória e SQLite, e uma aplicação com contas locais
	@mkdir -p build/test
	$(SESSION_TEST)
	@cd build/test && KYLIX_TARGET=64MB timeout 200 ../otp/bin/erl -noinput -eval "kylix_session_test:run(), halt()."
	@mkdir -p build/test/other/session
	@cd build/test && $(OTHER) -noinput -eval 'code:add_patha("other/session"), [{ok,_} = compile:file(F, [{outdir,"other/session"}, debug_info, {i,"../../lib/include"}, nowarn_types]) || F <- [$(foreach M,$(CONTEXT_MODULES) $(SESSION_MODULES),"../otp/lib/kylix-$(VERSION)/src/$(M).erl"$(comma)) "kylix_session_test.erl"]], halt().'
	@cd build/test/other/session && KYLIX_DB_HELPER="$(CURDIR)/build/otp/lib/kylix-$(VERSION)/priv/bin/kylix-db-helper" timeout 200 $(OTHER) -noinput -eval "kylix_session_test:run(), halt()."

# The programs of the members are processes of the system, that end with kill -9, and between each two of them there is a proxy.
CLUSTER_TEST = ./build/otp/bin/kylix erl -o build/test test/kylix_consensus_test.ks test/kylix_cluster_test.ks && ./build/otp/bin/erlc -o build/test build/test/kylix_consensus_test.erl build/test/kylix_cluster_test.erl
.PHONY: test-cluster bench-cluster
test-cluster: vm build/erl/.ready ## Provider distributed (#254): consenso simulado, e membros reais com kill -9, partição e reinício
	@mkdir -p build/test
	$(CLUSTER_TEST)
	@cd build/test && KYLIX_TARGET=64MB timeout 200 ../otp/bin/erl -noinput -eval "kylix_consensus_test:run(), halt()."
	@cd build/test && KYLIX_TARGET=64MB timeout 400 ../otp/bin/erl -noinput -eval "kylix_cluster_test:run(), halt()."
	@mkdir -p build/test/other/cluster
	@cd build/test && $(OTHER) -noinput -eval 'code:add_patha("other/cluster"), [{ok,_} = compile:file(F, [{outdir,"other/cluster"}, debug_info, {i,"../../lib/include"}, nowarn_types]) || F <- [$(foreach M,$(CONTEXT_MODULES) kylix_kv_sqlite $(filter-out kylix_cert,$(CLUSTER_MODULES)) $(SESSION_MODULES),"../otp/lib/kylix-$(VERSION)/src/$(M).erl"$(comma)) "kylix_consensus_test.erl", "kylix_cluster_test.erl"]], halt().'
	@cd build/test/other/cluster && timeout 200 $(OTHER) -noinput -eval "kylix_consensus_test:run(), halt()."
	@cd build/test/other/cluster && timeout 400 $(OTHER) -noinput -eval "kylix_cluster_test:official(), halt()."

bench-cluster: vm build/erl/.ready ## Mede o provider distributed com três membros: vazão, p95, p99, bytes e memória
	@mkdir -p build/test
	$(CLUSTER_TEST)
	@cd build/test && KYLIX_TARGET=64MB timeout 400 ../otp/bin/erl -noinput -eval "kylix_cluster_test:bench(), halt()."

test-session-redis: vm build/erl/.ready ## As sessões com um Redis real, em um contêiner (Docker)
	@mkdir -p build/test
	$(SESSION_TEST)
	@cd build/test && KYLIX_TARGET=64MB timeout 200 ../otp/bin/erl -noinput -eval "kylix_session_test:redis(), halt()."

bench-context: vm ## Mede a leitura de um contexto, contra ETS e persistent_term
	@mkdir -p build/test
	./build/otp/bin/kylix erl -o build/test test/kylix_context_test.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_context_test.erl
	@cd build/test && KYLIX_TARGET=64MB timeout 300 ../otp/bin/erl -noinput -eval "kylix_context_test:bench(), halt()."

test-properties: vm build/erl/.ready ## Typed Properties (#185): getters, setters, computed properties em mapas e records
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_properties_mod.ks
	./build/otp/bin/kylix erl -o build/test test/kylix_properties_test.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_properties_mod.erl build/test/kylix_properties_test.erl
	@cd build/test && timeout 100 ../otp/bin/erl -noinput -eval "kylix_properties_test:run(), kylix_properties_test:bench(), halt()."
	@cd build/test && $(OTHER) -noinput -eval "code:add_patha(\"other\"), [{ok,_} = compile:file(F, [{outdir,\"other\"}, debug_info, nowarn_types]) || F <- [\"../otp/lib/kylix-$(VERSION)/src/kylix_ks.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_stream.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_query_provider.erl\", \"kylix_properties_mod.erl\", \"kylix_properties_test.erl\"]], halt()."
	@cd build/test/other && timeout 100 $(OTHER) -noinput -eval "kylix_properties_test:run(), halt()."

test-db: vm build/erl/.ready ## kylix_db (#166, #181 Stage D)
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_db_test.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_db_test.erl
	@cd build/test && timeout 100 ../otp/bin/erl -noinput -eval "kylix_db_test:run()."
	@cd build/test && $(OTHER) -noinput -eval "code:add_patha(\"other\"), code:add_pathz(\"../otp/lib/kylix-$(VERSION)/ebin\"), [{ok,_} = compile:file(F, [{outdir,\"other\"}, nowarn_types, {i,\"../otp/lib/kylix-$(VERSION)/include\"}]) || F <- [\"../otp/lib/kylix-$(VERSION)/src/kylix_stream.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_native_deps.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_query_provider.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_string.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_db.erl\", \"kylix_db_test.erl\"]], halt()."
	@cd build/test && timeout 100 $(OTHER) -noinput -pa other -eval "kylix_db_test:run()."

test-native-deps: vm build/erl/.ready ## kylix_native_deps (#166)
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_native_deps_test.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_native_deps_test.erl
	@cd build/test && timeout 100 ../otp/bin/erl -noinput -eval "kylix_native_deps_test:run()."
	@cd build/test && $(OTHER) -noinput -eval "code:add_patha(\"other\"), [{ok,_} = compile:file(F, [{outdir,\"other\"}, nowarn_types]) || F <- [\"../otp/lib/kylix-$(VERSION)/src/kylix_native_deps.erl\", \"kylix_native_deps_test.erl\"]], halt()."
	@cd build/test && timeout 100 $(OTHER) -noinput -pa other -eval "kylix_native_deps_test:run()."

test-query-provider: vm build/erl/.ready ## kylix_query_provider, yaml, json, csv, http_query e k8s_query
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_query_provider_test.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_query_provider_test.erl
	@cd build/test && timeout 100 ../otp/bin/erl -noinput -eval "kylix_query_provider_test:run()."
	@cd build/test && $(OTHER) -noinput -eval "code:add_patha(\"other\"), [{ok,_} = compile:file(F, [{outdir,\"other\"}, nowarn_types]) || F <- [\"../otp/lib/kylix-$(VERSION)/src/kylix_stream.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_grammar.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_string.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_native_deps.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_query_provider.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_yaml.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_json.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_csv.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_http_query.erl\", \"../otp/lib/kylix-$(VERSION)/src/kylix_k8s_query.erl\", \"kylix_query_provider_test.erl\"]], halt()."
	@cd build/test && timeout 100 $(OTHER) -noinput -pa other -eval "kylix_query_provider_test:run()."

test-stream: vm ## kylix_stream
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_stream_test.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_stream_test.erl
	@cd build/test && timeout 100 ../otp/bin/erl -noinput -s kylix_stream_test run
	@cd build/test && $(OTHER) -noinput -eval "code:add_patha(\"other\"), [{ok,_} = compile:file(F, [{outdir,\"other\"}, nowarn_types]) || F <- [\"../otp/lib/kylix-$(VERSION)/src/kylix_stream.erl\", \"kylix_stream_test.erl\"]], halt()."
	@cd build/test/other && timeout 100 $(OTHER) -noinput -s kylix_stream_test run

.PHONY: test-dns
test-dns: vm ## kylix_dns
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_dns_test.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_dns_test.erl
	@cd build/test && timeout 100 ../otp/bin/erl -noinput -s kylix_dns_test run
	@cd build/test && $(OTHER) -noinput -eval "code:add_patha(\"other\"), [{ok,_} = compile:file(F, [{outdir,\"other\"}, nowarn_types]) || F <- [\"../otp/lib/kylix-$(VERSION)/src/kylix_dns.erl\", \"kylix_dns_test.erl\"]], halt()."
	@cd build/test/other && timeout 100 $(OTHER) -noinput -s kylix_dns_test run

.PHONY: test-string
test-string: vm ## kylix_string
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_string_test.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_string_test.erl
	@cd build/test && timeout 100 ../otp/bin/erl -noinput -s kylix_string_test run
	@cd build/test && $(OTHER) -noinput -eval "code:add_patha(\"other\"), [{ok,_} = compile:file(F, [{outdir,\"other\"}, nowarn_types]) || F <- [\"../otp/lib/kylix-$(VERSION)/src/kylix_string.erl\", \"kylix_string_test.erl\"]], halt()."
	@cd build/test/other && timeout 100 $(OTHER) -noinput -s kylix_string_test run

.PHONY: bench-string
bench-string: vm ## Benchmark de kylix_string (Kylix VM Rust vs Erlang oficial)
	@mkdir -p build/bench/other
	./build/otp/bin/kylix erl -o build/bench test/kylix_string_bench.ks
	./build/otp/bin/erlc -o build/bench build/bench/kylix_string_bench.erl
	@$(OTHER) -noinput -eval '[{ok,_} = compile:file(F, [{outdir, "build/bench/other"}]) || F <- ["build/otp/lib/kylix-$(VERSION)/src/kylix_string.erl", "build/bench/kylix_string_bench.erl"]], halt().'
	@$(OTHER) -noinput -pa build/bench/other -eval 'kylix_string_bench:run("build/bench/otp29.bench"), halt().'
	@./build/otp/bin/erl -noinput -pa build/bench -eval 'kylix_string_bench:run("build/bench/kylix_rust.bench"), halt().'
	@$(OTHER) -noinput -pa build/bench/other -eval 'kylix_string_bench:table(["build/bench/otp29.bench", "build/bench/kylix_rust.bench"]), halt().'

.PHONY: test-service
test-service: vm ## kylix_service
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_service_test.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_service_test.erl
	@cd build/test && timeout 100 ../otp/bin/erl -noinput -s kylix_service_test run
	@cd build/test && $(OTHER) -noinput -eval "code:add_patha(\"other\"), [{ok,_} = compile:file(F, [{outdir,\"other\"}, nowarn_types]) || F <- [\"../otp/lib/kylix-$(VERSION)/src/kylix_service.erl\", \"kylix_service_test.erl\"]], halt()."
	@cd build/test/other && timeout 100 $(OTHER) -noinput -s kylix_service_test run

.PHONY: test-hosts
test-hosts: vm ## kylix_hosts
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_hosts_test.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_hosts_test.erl
	@cd build/test && timeout 100 ../otp/bin/erl -noinput -s kylix_hosts_test run
	@cd build/test && $(OTHER) -noinput -eval "code:add_patha(\"other\"), [{ok,_} = compile:file(F, [{outdir,\"other\"}, nowarn_types]) || F <- [\"../otp/lib/kylix-$(VERSION)/src/kylix_hosts.erl\", \"kylix_hosts_test.erl\"]], halt()."
	@cd build/test/other && timeout 100 $(OTHER) -noinput -s kylix_hosts_test run

.PHONY: test-cert
test-cert: vm ## kylix_cert
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_cert_test.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_cert_test.erl
	@cd build/test && timeout 100 ../otp/bin/erl -noinput -s kylix_cert_test run
	@cd build/test && $(OTHER) -noinput -eval "code:add_patha(\"other\"), [{ok,_} = compile:file(F, [{outdir,\"other\"}, nowarn_types]) || F <- [\"../otp/lib/kylix-$(VERSION)/src/kylix_cert.erl\", \"kylix_cert_test.erl\"]], halt()."
	@cd build/test/other && timeout 100 $(OTHER) -noinput -s kylix_cert_test run

test-json: vm ## json
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_json_test.ks
	./build/otp/bin/erlc -o build/test build/test/kylix_json_test.erl
	@cd build/test && $(OTHER) -noinput -eval "{ok,_} = compile:file(\"kylix_json_test.erl\", [{outdir,\"other\"}]), halt()."
	@cd build/test && run() { timeout 120 $$1 -noinput -eval "kylix_json_test:$$2."; } && \
		run "$(OTHER) -pa other" 'main([run,"json.other"])' && \
		run $(KYLIX_ERL) 'main([run,"json.kylix"])' && \
		run "$(OTHER) -pa other" 'compare(["json.other","json.kylix"])' && \
		run "$(OTHER) -pa other" 'large(["json10m.other"])' && \
		KYLIX_TARGET=8MB run $(KYLIX_ERL) 'large(["json10m.kylix"])' && \
		$(OTHER) -noinput -eval '{ok,A}=file:read_file("json10m.other"),{ok,B}=file:read_file("json10m.kylix"),A=:=B orelse halt(1),halt().'

# Records with a layout in bits, on Kylix and on the official Erlang.
# It compiles a module with 300 of them: in 8 MB, that is 25 times slower.
.PHONY: test-proto
test-proto: vm build/erl/.ready ## Cabeçalhos binários com -proto
	@mkdir -p build/test build/test/other
	./build/otp/bin/kylix erl -o build/test test/kylix_proto_test.ks
	./build/otp/bin/erlc +type_errors -o build/test build/test/kylix_proto_test.erl
	@cd build/test && KYLIX_TARGET=128MB timeout 100 ../otp/bin/erl -noinput -s kylix_proto_test run
	@cd build/test && $(OTHER) -noinput -eval "code:add_patha(\"other\"), [{ok,_} = compile:file(F, [{outdir,\"other\"}, nowarn_types]) || F <- [\"../erl/kylix_ks.erl\", \"kylix_proto_test.erl\"]], halt()."
	@cd build/test/other && timeout 100 $(OTHER) -noinput -s kylix_proto_test run

# The types with where of a .ks, on Kylix and on OTHER. Most of its values are wrong on purpose, and so are its warnings.
# The second time, the other module is only a .beam.
.PHONY: test-named
test-named: vm build/erl/.ready ## Argumentos pelo nome
	@mkdir -p build/test/named/beam build/test/other/named
	./build/otp/bin/kylix erl -o build/test/named test/kylix_named_calls.ks test/kylix_named_test.ks
	./build/otp/bin/erlc +debug_info +type_errors -o build/test/named build/test/named/kylix_named_calls.erl build/test/named/kylix_named_test.erl
	@cd build/test/named && KYLIX_TARGET=128MB timeout 100 ../../otp/bin/erl -noinput -s kylix_named_test run
	@cp test/kylix_named_test.ks build/test/named/kylix_named_calls.beam build/test/named/beam/
	@cd build/test/named/beam && KYLIX_TARGET=128MB ../../../otp/bin/erl -noinput -eval '{ok, T} = kylix_ks:file("kylix_named_test.ks"), ok = file:write_file("kylix_named_test.erl", T), {ok, _} = compile:file("kylix_named_test", [report_errors, nowarn_types]), kylix_named_test:run().'
	@cd build/test/named && $(OTHER) -noinput -eval "[{ok,_} = compile:file(F, [{outdir,\"../other/named\"}, debug_info, nowarn_types]) || F <- [\"../../erl/kylix_ks.erl\", \"kylix_named_calls.erl\", \"kylix_named_test.erl\"]], halt()."
	@cd build/test/other/named && timeout 100 $(OTHER) -noinput -s kylix_named_test run

.PHONY: test-refine test-refine-fuzz
test-refine: vm build/erl/.ready ## Tipos com condição
	@mkdir -p build/test/refine build/test/other/refine
	./build/otp/bin/kylix erl -o build/test/refine test/kylix_refine_money.ks test/kylix_refine_types.ks test/kylix_refine_test.ks test/kylix_refine_ext_test.ks
	./build/otp/bin/erlc +nowarn_types -I test -o build/test/refine build/test/refine/kylix_refine_money.erl build/test/refine/kylix_refine_types.erl build/test/refine/kylix_refine_test.erl
	./build/otp/bin/erlc -o build/test/refine build/test/refine/kylix_refine_ext_test.erl
	@cd build/test/refine && KYLIX_TARGET=128MB timeout 100 ../../otp/bin/erl -noinput -s kylix_refine_test run
	@cd build/test/refine && KYLIX_TARGET=128MB timeout 100 ../../otp/bin/erl -noinput -eval "kylix_refine_ext_test:run(), halt()."
	@cd build/test/refine && $(OTHER) -noinput -eval "code:add_patha(\"../other/refine\"), [{ok,_} = compile:file(F, [{outdir,\"../other/refine\"}, {i,\"../../../test\"}, debug_info, nowarn_types]) || F <- [\"../../erl/kylix_ks.erl\", \"../../otp/lib/kylix-$(VERSION)/src/kylix_string.erl\", \"../../otp/lib/kylix-$(VERSION)/src/kylix_grammar.erl\", \"kylix_refine_money.erl\", \"kylix_refine_types.erl\", \"kylix_refine_test.erl\", \"kylix_refine_ext_test.erl\"]], halt()."
	@cd build/test/other/refine && timeout 100 $(OTHER) -noinput -s kylix_refine_test run
	@cd build/test/other/refine && timeout 100 $(OTHER) -noinput -eval "kylix_refine_ext_test:run(), halt()."

test-refine-fuzz: vm build/erl/.ready ## Tipos com condição, sorteados
	@mkdir -p build/test/refine build/test/other/refine
	./build/otp/bin/kylix erl -o build/test/refine test/kylix_refine_fuzz.ks
	./build/otp/bin/erlc +nowarn_types -o build/test/refine build/test/refine/kylix_refine_fuzz.erl
	@cd build/test/refine && KYLIX_TARGET=128MB timeout 30 ../../otp/bin/erl -noinput -s kylix_refine_fuzz run
	@cd build/test/refine && $(OTHER) -noinput -eval "[{ok,_} = compile:file(F, [{outdir,\"../other/refine\"}, nowarn_types]) || F <- [\"../../erl/kylix_ks.erl\", \"kylix_refine_fuzz.erl\"]], halt()."
	@cd build/test/other/refine && timeout 30 $(OTHER) -noinput -s kylix_refine_fuzz run

# Files that change, and the streams of a plan. Only of Kylix.
.PHONY: test-events
test-events: vm ## kylix_events
	@mkdir -p build/test
	./build/otp/bin/erlc -o build/test test/kylix_events_test.erl
	@cd build/test && timeout 100 ../otp/bin/erl -noinput -eval "kylix_events_test:run()."

# How fast it is, against OTHER and, if there is one, the Kylix of another folder (BEFORE). Nothing else should be running.
.PHONY: bench
bench: vm ## Mede a VM
	@mkdir -p build/bench/other
	./build/otp/bin/erlc -o build/bench test/kylix_bench.erl
	@cd build/bench && $(OTHER) -noinput -eval '{ok,_} = compile:file("../../test/kylix_bench", [{outdir,"other"}]), code:add_patha("other"), kylix_bench:run("other.bench"), halt().'
	@$(if $(BEFORE),cd build/bench && KYLIX_TARGET=64MB $(abspath $(BEFORE))/bin/erl -noinput -eval 'kylix_bench:run("before.bench")$(comma) halt().')
	@cd build/bench && KYLIX_TARGET=64MB ../otp/bin/erl -noinput -eval 'kylix_bench:run("kylix.bench"), kylix_bench:table(["other.bench"$(if $(BEFORE),$(comma) "before.bench")$(comma) "kylix.bench"]), halt().'

# Errors found when compiling. With OTHER=<official erl>, warnings and Dialyzer are compared with it.
.PHONY: test-types
test-types: vm build/erl/.ready ## Os erros de tipo
	@mkdir -p build/test
	./build/otp/bin/erlc -o build/test test/kylix_types_test.erl
	@cd build/test && timeout 100 ../otp/bin/erl -noinput -eval 'kylix_types_test:main(["$(OTHER)"]).'

# The build of lib/ does not look at the types, for OTHER may compile it. Here a wrong -spec of a library is an error.
.PHONY: test-lib-types
test-lib-types: vm build/deps/.web ## Os contratos das bibliotecas de lib/
	@mkdir -p build/test/lib_types
	@./build/otp/bin/kylix erl -o build/test/lib_types lib/*.ks >/dev/null 2>&1
	@ERL_LIBS=build/deps ./build/otp/bin/erlc +type_errors -I lib/include -o build/test/lib_types $(patsubst lib/%.ks,build/test/lib_types/%.erl,$(wildcard lib/*.ks))
	@echo "lib types: $(words $(wildcard lib/*.ks)) modules, all right"

# The sources of the compiler and of lib/ checked by the official Dialyzer. The first time it reads all of the OTP, in a minute or two.
.PHONY: dialyzer
dialyzer: build/erl/.ready ## O Dialyzer no próprio Kylix
	docker build -q --target test-env -t kylix-test:$(VERSION) .
	docker run --rm --user "$$(id -u):$$(id -g)" -e HOME=/tmp -v "$(KYLIX_ROOT):/kylix" -w /kylix --entrypoint sh kylix-test:$(VERSION) -c \
		'test -s build/otp.plt || dialyzer --build_plt --output_plt build/otp.plt --apps erts kernel stdlib crypto compiler dialyzer syntax_tools; \
		dialyzer --plt build/otp.plt -Wmissing_return --src build/erl/*.erl && \
		dialyzer --plt build/otp.plt -Wno_unknown -pa build/otp/lib/kylix-$(VERSION)/ebin --src build/otp/lib/kylix-$(VERSION)/src/*.erl'

# Executables that run without Kylix, made by kylix build.
.PHONY: test-build
test-build: vm build/deps/.web ## Os executáveis do kylix build
	@mkdir -p build/test
	./build/otp/bin/erlc -o build/test test/kylix_build_test.erl
	@cd build/test && timeout 100 ../otp/bin/erl -noinput -eval "kylix_build_test:run()."

# The reverse proxy, a repository of its own: its tests on Kylix and on OTHER.
.PHONY: test-kproxy
test-kproxy: vm ## O projeto kproxy
	$(MAKE) -C test/projects/kproxy test
	$(MAKE) -C test/projects/kproxy test BUILD=build/other ERL_BIN=$(dir $(OTHER))

# Commands like cat, sort and jq, a repository of its own: the same.
.PHONY: test-kutils
test-kutils: vm ## O projeto kutils
	$(MAKE) -C test/projects/kutils test
	$(MAKE) -C test/projects/kutils test BUILD=build/other ERL_BIN=$(dir $(OTHER))

# Showcase: real standalone applications. Build serially (kylix build shares its dependency cache).
SHOWCASE_SOURCES := $(wildcard examples/showcase/showcase_*.ks)
SHOWCASE_BINS := $(patsubst examples/showcase/%.ks,build/showcase/%,$(SHOWCASE_SOURCES))
.PHONY: showcase test-showcase
showcase: $(SHOWCASE_BINS) ## Compila os 25 exemplos como executáveis independentes
build/showcase/%: examples/showcase/%.ks vm build/deps/.web
	@mkdir -p build/showcase
	ERL_LIBS=$(KYLIX_ROOT)/build/deps ./build/otp/bin/kylix build -o $@ $<

test-showcase: showcase ## Executa os exemplos não interativos; veja docs/EXEMPLOS.md (use -j1)
	timeout 30 ./build/showcase/showcase_01
	timeout 30 ./build/showcase/showcase_02
	timeout 30 ./build/showcase/showcase_04
	timeout 30 ./build/showcase/showcase_05
	timeout 30 ./build/showcase/showcase_06
	timeout 30 ./build/showcase/showcase_07
	timeout 30 ./build/showcase/showcase_08
	timeout 30 ./build/showcase/showcase_09
	timeout 30 ./build/showcase/showcase_10
	timeout 30 ./build/showcase/showcase_11
	timeout 30 ./build/showcase/showcase_12
	timeout 30 ./build/showcase/showcase_14
	timeout 30 ./build/showcase/showcase_16
	timeout 30 ./build/showcase/showcase_17
	timeout 30 ./build/showcase/showcase_18
	timeout 30 ./build/showcase/showcase_19
	timeout 30 ./build/showcase/showcase_23
	timeout 30 ./build/showcase/showcase_24

# Each project is built in a copy, and its README.md has to be true: the links, the targets of make, the options and the examples.
# make test-projects PROJECT="kaptain klink"
.PHONY: test-projects
test-projects: vm build/deps/.web ## Monta cada projeto e confere o README.md dele. PROJECT="kaptain klink" escolhe
	@mkdir -p build/test
	./build/otp/bin/kylix erl -o build/test test/kylix_projects.ks >/dev/null && ./build/otp/bin/erlc +type_errors -o build/test build/test/kylix_projects.erl
	cd build/test && ../otp/bin/erl -noinput -eval "kylix_projects:run(init:get_plain_arguments())." -extra $(CURDIR) $(PROJECT)

# The crypto, zstd, socket and TLS modules against OTHER, each one in both roles.
.PHONY: test-crypto test-zstd test-socket test-relay test-aside test-tls
KYLIX_ERL = $(KYLIX_ROOT)/build/otp/bin/erl
test-crypto: vm ## crypto
	@mkdir -p build/test
	./build/otp/bin/erlc -o build/test test/kylix_crypto_test.erl
	@cd build/test && run() { timeout 100 $$1 -noinput -eval "kylix_crypto_test:$$2."; } && \
		run $(OTHER) 'main([first,"crypto.other"])' && \
		run $(KYLIX_ERL) 'main([second,"crypto.other","crypto.kylix"])' && \
		run $(OTHER) 'main([second,"crypto.kylix","crypto.again"])' && \
		run $(OTHER) 'compare(["crypto.other","crypto.kylix"])'

test-zstd: vm ## zstd
	@mkdir -p build/test
	./build/otp/bin/erlc -o build/test test/kylix_zstd_test.erl
	@cd build/test && run() { timeout 100 $$1 -noinput -eval "kylix_zstd_test:$$2."; } && \
		run $(OTHER) 'main([first,"zstd.other"])' && \
		run $(KYLIX_ERL) 'main([second,"zstd.other","zstd.kylix"])' && \
		run $(OTHER) 'main([second,"zstd.kylix","zstd.again"])' && \
		run $(OTHER) 'compare(["zstd.other","zstd.kylix"])' && \
		run $(KYLIX_ERL) 'leak()'

# What is slow stops only the process that asked for it: with little memory too.
test-aside: vm ## O que a VM faz fora do seu núcleo
	@mkdir -p build/test
	./build/otp/bin/erlc -o build/test test/kylix_aside_test.erl
	@cd build/test && run() { timeout 100 $$1 -noinput -s kylix_aside_test run; } && \
		KYLIX_TARGET=256MB run $(OTHER) && KYLIX_TARGET=256MB run $(KYLIX_ERL) && KYLIX_TARGET=8MB run $(KYLIX_ERL)

test-socket: vm ## socket
	@mkdir -p build/test
	./build/otp/bin/erlc -o build/test test/kylix_socket_test.erl
	@cd build/test && run() { timeout 100 $$1 -noinput -eval "kylix_socket_test:$$2."; } && \
		run $(OTHER) 'main([run,"socket.other"])' && \
		run $(KYLIX_ERL) 'main([run,"socket.kylix"])' && \
		run $(OTHER) 'compare(["socket.other","socket.kylix"])' && \
		run $(KYLIX_ERL) 'leak()'

test-relay: vm ## Os túneis de bytes
	@mkdir -p build/test
	./build/otp/bin/erlc -o build/test test/kylix_relay_test.erl
	timeout 120 ./build/otp/bin/erl -noinput -pa build/test -eval 'kylix_relay_test:main().'

test-tls: vm ## TLS
	@mkdir -p build/test
	./build/otp/bin/erlc -o build/test test/kylix_tls_test.erl
	@cd build/test && run() { d=$$(mktemp -d) && \
		{ timeout 100 $$1 -noinput -eval "kylix_tls_test:main([server,\"$$d\"])" & } && \
		timeout 90 $$2 -noinput -eval "kylix_tls_test:main([client,\"$$d\"])"; } && \
		run $(KYLIX_ERL) $(OTHER) && run $(OTHER) $(KYLIX_ERL)

.PHONY: test-jit
# The same suites with machine code for all that runs, instead of only what runs a lot, and with short turns.
JIT_SUITES ?= test-compat test-bifs test-otp test-fuzz test-dist test-crypto test-zstd test-socket test-relay test-json test-aside test-tls test-emsbus test-kproxy test-kutils
test-jit: vm ## As mesmas suítes, com código de máquina para tudo
	KYLIX_JIT=all $(MAKE) $(JIT_SUITES)

test: test-spec test-security test-compat test-vm test-bifs test-emsutil test-otp test-fuzz test-emsbus test-emsbus-vm test-dist test-crypto test-zstd test-socket test-relay test-json test-aside test-tls test-helper test-grammar test-template test-ks test-flash test-web test-http2 test-grpc test-rpc test-reconcile test-events test-stream test-query-provider test-native-deps test-db test-properties test-config test-context test-kv test-session test-cluster test-layout test-dns test-service test-hosts test-cert test-proto test-refine test-refine-fuzz test-named test-types test-valid test-build test-kproxy test-kutils ## Todos os testes

clean: ## Apaga o que foi compilado
	rm -rf build erl_crash.dump test/projects/erlangms/ems-bus/priv/db

.PHONY: docker-image docker-emsbus docker-up docker-down

docker-image: ## A imagem evertonagilar/kylix, neste computador
	docker build --target runtime -t evertonagilar/kylix:$(VERSION) .

docker-emsbus: fetch-emsbus ## A imagem do ems-bus
	docker build --target ems-artifacts --output type=local,dest=build/docker .
	chmod 755 build/docker/ebin

docker-up: docker-image docker-emsbus ## Inicia o ems-bus no Docker
	docker compose up -d --no-build --pull never --wait --wait-timeout 90

docker-down: ## Para o ems-bus do Docker
	docker compose down

# The Erlang of this computer: links in PREFIX to the tree of Kylix, with the layout and the
# names of an official installation. Projects build without knowing about it.
.PHONY: wrapper unb-servicos
PREFIX ?= $(HOME)/.local
WRAPPED = erl erlc escript epmd kylix
wrapper: vm ## Os comandos erl, erlc e kylix em ~/.local/bin
	@mkdir -p "$(PREFIX)/bin" "$(PREFIX)/lib"
	@for f in lib/erlang $(WRAPPED:%=bin/%); do \
		l="$(PREFIX)/$$f"; \
		if [ -e "$$l" ] || [ -L "$$l" ]; then case "$$(readlink -m "$$l")" in \
			"$(KYLIX_ROOT)"/build/otp*) ;; \
			*) echo "$$l exists and is not from Kylix: remove it or choose another PREFIX"; exit 1;; \
		esac; fi; \
	done
	@ln -sfn "$(KYLIX_ROOT)/build/otp" "$(PREFIX)/lib/erlang"
	@for p in $(WRAPPED); do ln -sfn ../lib/erlang/bin/$$p "$(PREFIX)/bin/$$p"; done
	@for p in $(WRAPPED); do \
		w="$$(command -v $$p)"; \
		case "$$(readlink -f "$$w")" in \
			"$(KYLIX_ROOT)"/build/otp/*) ;; \
			*) echo "$$p in the PATH is '$$w', not Kylix: put $(PREFIX)/bin first"; exit 1;; \
		esac; \
	done
	@erl -noshell -eval 'io:format("WRAPPER OK: Erlang/OTP ~s (ERTS ~s) in ~s is Kylix~n", [erlang:system_info(otp_release), erlang:system_info(version), code:root_dir()]), halt().'

# The Dockerfile of ems-bus installs an Erlang in the image, out of reach of the links above.
# Compose reads docker-compose.override.yml by itself: a link there, which git ignores, changes
# that stage and no file of the project. From then on its own `make up` uses Kylix.
UNB ?= $(HOME)/desenvolvimento/unb/barramento/unb_servicos
EMS_BUS ?= $(UNB)/../erlangms/ems-bus
OVERRIDE = $(EMS_BUS)/docker-compose.override.yml
.PHONY: wrapper-ems-bus
wrapper-ems-bus: wrapper ## O ems-bus passa a ser montado com o Kylix
	@test -f "$(EMS_BUS)/docker-compose.yml" || { echo "ems-bus not found in $(EMS_BUS): use EMS_BUS="; exit 1; }
	@if [ -e "$(OVERRIDE)" ] && [ "$$(readlink -f "$(OVERRIDE)")" != "$(KYLIX_ROOT)/wrapper/ems-bus.compose.yml" ]; then \
		echo "$(OVERRIDE) exists and is not from Kylix"; exit 1; fi
	@ln -sfn "$(KYLIX_ROOT)/wrapper/ems-bus.compose.yml" "$(OVERRIDE)"
	@e="$$(cd "$(EMS_BUS)" && realpath "$$(git rev-parse --git-path info/exclude)")" && \
		{ grep -qx docker-compose.override.yml "$$e" || echo docker-compose.override.yml >> "$$e"; }
	@echo "WRAPPER OK: the image of $$(realpath "$(EMS_BUS)") is built with Kylix"

unb-servicos: wrapper-ems-bus ## Monta o unb-servicos com o Kylix
	$(MAKE) -C "$(UNB)" build-barramento
	@$(MAKE) --no-print-directory kylix-alias-image
	$(MAKE) -C "$(UNB)" build-image
	@$(MAKE) --no-print-directory check-image IMAGE="$$(cd "$(UNB)" && docker compose config --images | grep unb-servicos)"

# Makes the name that the Dockerfile of unb-servicos uses in FROM be the image of Kylix, in this
# computer only: it never pushes. A `docker pull` of that name brings the official one, which is
# kept as erlangms-oficial when this undoes it.
.PHONY: kylix-alias-image
kylix-alias-image: ## A imagem do Kylix com o nome da oficial, neste computador
	@name="$$(cd "$(EMS_BUS)" && docker compose config --images | grep /erlangms:)" && test -n "$$name" || exit 1; \
	version="$${name##*:}"; ours="kylix-erlangms:$$version"; \
	check() { $(MAKE) -s --no-print-directory check-image IMAGE="$$1" >/dev/null 2>&1; }; \
	if check "$$name"; then docker tag "$$name" "$$ours"; \
	elif check "$$ours"; then \
		if docker image inspect "$$name" >/dev/null 2>&1; then docker tag "$$name" "erlangms-oficial:$$version"; fi; \
		docker tag "$$ours" "$$name"; \
	else echo "there is no image of Kylix for $$name yet: run make unb-servicos"; exit 1; fi; \
	$(MAKE) -s --no-print-directory check-image IMAGE="$$name" && echo "ALIAS OK: $$name is $$ours"

# Whether the Erlang and the modules of ems-bus in an image are of Kylix.
.PHONY: check-image
IMAGE ?= hub.sti.unb.br/sas/unb-servicos:1.36.14
check-image: ## Diz se o Erlang de uma imagem é o Kylix. IMAGE=nome
	@docker run --rm --network none --entrypoint sh "$(IMAGE)" -c ' \
		v="$$(/app/erts-*/bin/erl -version 2>&1)"; cd /app/lib; \
		all=$$(ls */ebin/*.beam | wc -l); ours=$$(grep -la "kylix-$(VERSION)" */ebin/*.beam | wc -l); \
		echo "$(IMAGE): $$v; $$ours of $$all modules compiled by Kylix"; \
		case "$$v" in *Kylix*) [ $$all -gt 0 ] && [ $$ours = $$all ];; *) false;; esac' \
		&& echo "IMAGE OK: Kylix" || { echo "IMAGE NOT OK: it has modules or a VM that are not of Kylix"; exit 1; }

# The domain of the bus in /etc/hosts; sudo asks for the password. hosts-off brings back what was there.
.PHONY: hosts hosts-off hosts-show portal portal-off
DOMAIN ?= servicos.desenv.unb.br
IP ?= 127.0.0.1
HOSTS ?= /etc/hosts
HOSTS_SCRIPT = build/otp/bin/escript wrapper/hosts.escript $(HOSTS)
HOSTS_SUDO = $(shell [ -w $(HOSTS) ] || echo sudo)
hosts: ## Põe o domínio do barramento em /etc/hosts
	@$(HOSTS_SUDO) $(HOSTS_SCRIPT) on $(DOMAIN) $(IP)

hosts-off: ## Retira o domínio de /etc/hosts
	@$(HOSTS_SUDO) $(HOSTS_SCRIPT) off

hosts-show: ## Mostra o que há em /etc/hosts
	@$(HOSTS_SCRIPT) show
	@echo "$(DOMAIN) -> $$(getent hosts $(DOMAIN) | cut -d' ' -f1)"

# The portals live in the real server, under the domain of the bus. This gateway, with an address of
# its own, takes the pages of PORTALS from the real server and all the rest from the bus of `make up`.
PORTALS ?= sipesweb
REAL_SERVER ?= 10.223.16.1
BUS ?= unb-servicos:2344
PORTAL_IP = 172.31.254.2
# With 1280 bytes a packet also goes through a VPN on the way to the real server.
portal: ## Um endereço local com as páginas dos portais
	@docker network inspect barramento >/dev/null 2>&1 || { echo "start the bus first: make up in $(UNB)"; exit 1; }
	@docker network inspect kylix-portal >/dev/null 2>&1 || docker network create --subnet 172.31.254.0/24 \
		--opt com.docker.network.driver.mtu=1280 kylix-portal >/dev/null
	@if docker container inspect kylix-portal >/dev/null 2>&1; then echo "the gateway is already running: make portal-off first"; exit 1; fi
	@docker run -d --rm --name kylix-portal --network name=kylix-portal,ip=$(PORTAL_IP),gw-priority=1 \
		-e PORTALS="$$(echo $(PORTALS) | tr ' ' '|')" -e REAL_SERVER=$(REAL_SERVER) -e BUS=$(BUS) \
		-v "$(KYLIX_ROOT)/wrapper/portal.conf.template:/etc/nginx/templates/default.conf.template:ro" \
		-v "$(UNB)/barramento/cert:/cert:ro" nginx:1-alpine >/dev/null
	@docker network connect barramento kylix-portal
	@$(MAKE) --no-print-directory hosts IP=$(PORTAL_IP)
	@for p in $(PORTALS); do echo "https://$(DOMAIN)/$$p"; done

portal-off: ## Desfaz o portal
	-@docker stop kylix-portal
	@$(MAKE) --no-print-directory hosts-off

.PHONY: test-otp-libs
test-otp-libs: ## As suítes das bibliotecas do OTP
	docker build --target otp-report --output type=local,dest=build/otp-libs .
	@test "$$(cat build/otp-libs/failures)" = 0

.PHONY: test-otp-full
# LIBS=official: with the modules of OTP compiled by the official compiler.
test-otp-full: export OTP_MODULE := $(MODULE)
test-otp-full: REPORT := build/otp-libs/$(if $(MODULE),module,full)$(addprefix -,$(LIBS)).tsv
test-otp-full: ## As suítes completas do OTP. MODULE=nome escolhe
	@mkdir -p build/otp-libs
	docker build --target otp-suite$(addprefix -,$(LIBS)) --quiet -t kylix-otp-suite$(addprefix -,$(LIBS)):$(VERSION) .
	docker run --rm --init --env OTP_MODULE --network none --read-only --tmpfs /tmp:rw,noexec,nosuid,size=1g,mode=1777 \
		--cap-drop ALL --security-opt no-new-privileges --pids-limit 512 --memory 4g --ulimit core=0 \
		kylix-otp-suite$(addprefix -,$(LIBS)):$(VERSION) > $(REPORT).tmp
	@mv $(REPORT).tmp $(REPORT)
	@awk -F '\t' 'NR>1 {n[$$6]++} END {for (s in n) print s, n[s]; exit (NR<2 || n["pass"] + n["same_error"] + n["same_exception"] != NR-1)}' $(REPORT)

# Needs a JDK. The jar is the one of the SDK of ErlangMS.
.PHONY: fetch-ems-sdk test-java
SDK_JAR = $(KYLIX_ROOT)/test/projects/erlangms/sdk/java/ems_java/lib/OtpErlang-1.13.2.jar
fetch-ems-sdk: ## Baixa o SDK do ErlangMS
	@if [ ! -d test/projects/erlangms/sdk ]; then \
		mkdir -p test/projects/erlangms && git clone --depth 1 --branch v2026v13 https://github.com/erlangMS/sdk.git test/projects/erlangms/sdk; \
	fi

test-java: vm fetch-ems-sdk ## Um nó Java. Precisa de um JDK
	@mkdir -p build/test
	javac -cp "$(SDK_JAR)" -d build/test test/java/Echo.java
	./build/otp/bin/erlc -o build/test test/kylix_java_test.erl
	@cd build/test && export ERL_EPMD_PORT=4398 && ../otp/bin/epmd -daemon && \
		{ timeout 20 java -cp "$(SDK_JAR):." Echo & } && sleep 2 && \
		timeout 15 ../otp/bin/erl -noinput -name a@127.0.0.1 -setcookie kylix -s kylix_java_test run

# The suites compare Kylix with the official Erlang, which this computer may not have (the
# wrapper would compare Kylix with itself): this runs them with the one of a container.
.PHONY: test-docker
TESTS ?= test
test-docker: vm fetch-emsbus fetch-otp-tests ## Os testes, com o Erlang oficial de um contêiner. TESTS="test-ks" escolhe
	docker build -q --target test-env -t kylix-test:$(VERSION) .
	docker run --rm --user "$$(id -u):$$(id -g)" -e HOME=/tmp -v "$(KYLIX_ROOT):/kylix" -w /kylix kylix-test:$(VERSION) \
		make -o otp -o vm -o fetch-emsbus -o fetch-otp-tests OTHER=/usr/local/bin/erl $(TESTS)
