.PHONY: all stage0 stage1 stage2 stage3 bootstrap vm shim env unenv release test test-compat test-vm test-bifs test-emsutil test-otp test-fuzz test-emsbus test-emsbus-vm run-emsbus-vm fetch-emsbus fetch-otp-tests clean

VERSION := 1.0.0
KYLIX_ROOT := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
RUSTC := $(shell command -v rustc 2>/dev/null || echo $(HOME)/.cargo/bin/rustc)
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

.PHONY: otp
otp: build/otp/.ready

build/otp/.ready: Dockerfile Makefile $(SRCS) src/kylix_boot.erl test/kylix_otp_lib.erl
	docker build --target otp-runtime --output type=local,dest=build/otp .
	@test -s build/otp/kylix_boot.beam && test -s build/otp/boot.etf
	@touch $@

vm: otp $(VM_SRCS)
	@mkdir -p build
	$(RUSTC) --edition 2021 -O vm/kylix_vm.rs -o build/kylix_vm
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
	@echo "KYLIX VM TEST OK: 20/20 runtime suites + Stage-3 compiler & shim fixpoint verified!"

release: shim vm
	@mkdir -p build/release/kylix-$(VERSION)/ebin build/release/kylix-$(VERSION)/shim build/release/kylix-$(VERSION)/bin build/release/kylix-$(VERSION)/src build/release/kylix-$(VERSION)/vm
	@cp build/stage2/*.beam build/release/kylix-$(VERSION)/ebin/
	@cp build/shim/compile.beam build/release/kylix-$(VERSION)/shim/
	@cp build/kylix_vm bin/kylix-run bin/erlc build/release/kylix-$(VERSION)/bin/
	@cp -R build/otp build/release/kylix-$(VERSION)/
	@cp src/*.erl build/release/kylix-$(VERSION)/src/
	@cp vm/*.rs vm/KylixNode.java build/release/kylix-$(VERSION)/vm/
	@cp Makefile README.md build/release/kylix-$(VERSION)/
	@(cd build/release/kylix-$(VERSION) && sha256sum ebin/*.beam shim/*.beam bin/kylix_vm otp/*.beam otp/*.etf otp/lib/*/ebin/* > SHA256SUMS)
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
	@if [ ! -d test/projects/erlangms/ems-bus ]; then \
		mkdir -p test/projects/erlangms && git clone --depth 1 https://github.com/erlangMS/ems-bus.git test/projects/erlangms/ems-bus; \
	fi

test-emsbus: shim fetch-emsbus
	@mkdir -p build/test
	erlc -o build/test test/kylix_emsbus_test.erl
	erl -pa build/stage2 -pa build/test -noshell -eval 'kylix_emsbus_test:run().'

run-emsbus-vm: vm fetch-emsbus
	@if [ ! -d $(KYLIX_ROOT)/test/projects/erlangms/ems-bus/_build/default/lib/ems_bus/ebin ]; then \
		$(MAKE) --no-print-directory shim && (cd test/projects/erlangms/ems-bus && "$(KYLIX_ROOT)/bin/kylix-run" ./build.sh); \
	fi
	@cd test/projects/erlangms/ems-bus && "$(KYLIX_ROOT)/build/kylix_vm" -sname emsbus -setcookie erlangms \
		$$(for d in $(KYLIX_ROOT)/test/projects/erlangms/ems-bus/_build/default/lib/*/ebin; do printf -- "-pa %s " "$$d"; done) \
		-eval 'application:ensure_all_started(os_mon), ems_bus:start()' -keepalive

test-emsbus-vm: vm fetch-emsbus
	@if [ ! -d $(KYLIX_ROOT)/test/projects/erlangms/ems-bus/_build/default/lib/ems_bus/ebin ]; then \
		$(MAKE) --no-print-directory shim && (cd test/projects/erlangms/ems-bus && "$(KYLIX_ROOT)/bin/kylix-run" ./build.sh); \
	fi
	@echo "=== Kylix VM Live Test: erlangMS/ems-bus HTTP + OAuth2 + LDAP (ZERO erl/beam.smp) ==="
	@cd test/projects/erlangms/ems-bus && ( \
		CONF_DIR="/tmp/emsbus_vm_test_conf"; \
		rm -rf "$$CONF_DIR" priv/db && mkdir -p "$$CONF_DIR"; \
		printf '[{"id":1,"name":"kylix_app","description":"Kylix Test Client","secret":"kylix_secret","redirect_uri":"http://127.0.0.1:2301/","active":true}]\n' > "$$CONF_DIR/clients.json"; \
		printf '[{"id":1,"name":"Kylix Test User","login":"kylix_user","password":"kylix_pass","passwd_crypto":"","active":true,"admin":true,"type":1,"email":"kylix@unb.br","type_email":1}]\n' > "$$CONF_DIR/users.json"; \
		printf '{"enable_services":["ems_ldap_server"],"disable_services":[],"client_path_search":"%s/clients.json","user_path_search":"%s/users.json","tcp_listen_address":["0.0.0.0"],"tcp_allowed_address":["*.*.*.*"],"ldap_admin":"uid=admin,dc=unb,dc=br","ldap_password_admin":"kylix_ldap_pass","authorization":"oauth2","oauth2_with_check_constraint":false,"oauth2_refresh_token":7200,"auth_default_scope":["user_fs"],"auth_default_scope_ldap":["user_fs"],"auth_password_check_between_scope":true,"sufixo_email_institucional":"@unb.br","force_https":false,"debug":false}\n' "$$CONF_DIR" "$$CONF_DIR" > "$$CONF_DIR/emsbus.conf"; \
		"$(KYLIX_ROOT)/build/kylix_vm" -sname emsbus_vm_test -setcookie erlangms \
			-conf "$$CONF_DIR/emsbus.conf" \
			$$(for d in $(KYLIX_ROOT)/test/projects/erlangms/ems-bus/_build/default/lib/*/ebin; do printf -- "-pa %s " "$$d"; done) \
			-eval 'application:ensure_all_started(os_mon), ems_bus:start()' -keepalive > /tmp/emsbus_kylix_vm_test.log 2>&1 & \
		VMPID=$$!; \
		trap 'kill $$VMPID 2>/dev/null || true; wait $$VMPID 2>/dev/null || true' EXIT; \
		for i in $$(seq 1 40); do \
			if curl -s -m 1 http://127.0.0.1:2301/ >/dev/null 2>&1; then sleep 0.5; break; fi; \
			sleep 0.5; \
		done; \
		R200=$$(curl -i -s -m 5 http://127.0.0.1:2301/); \
		echo "$$R200" | grep -q "200 OK" && echo "$$R200" | grep -q "It works" || { echo "FAIL /"; echo "$$R200"; exit 1; }; \
		echo "  [1/10] GET / -> HTTP 200 OK: $$(echo "$$R200" | tail -n 1)"; \
		R404=$$(curl -i -s -m 5 http://127.0.0.1:2301/unknown_route); \
		echo "$$R404" | grep -q "404 Not Found" && echo "$$R404" | grep -q "enoent_service_contract" || { echo "FAIL /unknown_route"; echo "$$R404"; exit 1; }; \
		echo "  [2/10] GET /unknown_route -> HTTP 404: $$(echo "$$R404" | tail -n 1)"; \
		ROA=$$(curl -i -s -m 5 http://127.0.0.1:2301/.well-known/oauth-authorization-server); \
		echo "$$ROA" | grep -q "200 OK" && echo "$$ROA" | grep -q "authorization_endpoint" || { echo "FAIL OAuth2 metadata"; echo "$$ROA"; exit 1; }; \
		echo "  [3/10] GET /.well-known/oauth-authorization-server -> HTTP 200 OK (OAuth2 metadata)"; \
		RROB=$$(curl -i -s -m 5 http://127.0.0.1:2301/robots.txt); \
		echo "$$RROB" | grep -q "200 OK" && echo "$$RROB" | grep -q "User-agent" || { echo "FAIL /robots.txt"; echo "$$RROB"; exit 1; }; \
		echo "  [4/10] GET /robots.txt -> HTTP 200 OK (static text file)"; \
		FAVC=$$(curl -s -o /tmp/ems_fav.ico -w "%{http_code}" -m 5 http://127.0.0.1:2301/favicon.ico); \
		FAVSZ=$$(wc -c < /tmp/ems_fav.ico); \
		[ "$$FAVC" = "200" ] && [ "$$FAVSZ" = "1406" ] || { echo "FAIL /favicon.ico (HTTP $$FAVC, $${FAVSZ}B)"; exit 1; }; \
		echo "  [5/10] GET /favicon.ico -> HTTP 200 OK ($${FAVSZ}B binary static file)"; \
		R401=$$(curl -i -s -m 5 http://127.0.0.1:2301/userinfo); \
		echo "$$R401" | grep -q "401 Unauthorized" && echo "$$R401" | grep -q "invalid_token" || { echo "FAIL /userinfo"; echo "$$R401"; exit 1; }; \
		echo "  [6/10] GET /userinfo -> HTTP 401 Unauthorized (OAuth2 guard)"; \
		ROPT=$$(curl -i -s -X OPTIONS -m 5 http://127.0.0.1:2301/); \
		echo "$$ROPT" | grep -q "200 OK" && echo "$$ROPT" | grep -qi "access-control-allow-methods" || { echo "FAIL OPTIONS /"; echo "$$ROPT"; exit 1; }; \
		echo "  [7/10] OPTIONS / -> HTTP 200 OK (CORS preflight)"; \
		OKC=$$( (for k in 1 2 3 4 5; do curl -s -o /dev/null -w "%{http_code}\n" -m 5 http://127.0.0.1:2301/ & done; wait) | grep -c "^200$$"); \
		[ "$$OKC" = "5" ] || { echo "FAIL concurrent GET / ($$OKC/5)"; exit 1; }; \
		echo "  [8/10] 5x concurrent GET / -> 5/5 HTTP 200 OK"; \
		OA_TOK=$$(curl -s -m 5 -X POST "http://127.0.0.1:2301/authorize?grant_type=password&username=kylix_user&password=kylix_pass&client_id=1&client_secret=kylix_secret"); \
		echo "$$OA_TOK" | grep -q '"access_token"' && echo "$$OA_TOK" | grep -q '"kylix_user"' || { echo "FAIL OAuth2 POST /authorize"; echo "$$OA_TOK"; exit 1; }; \
		echo "  [9/10] POST /authorize (OAuth2 password grant) -> HTTP 200 OK (access_token minted for kylix_user)"; \
		python3 -c 'import socket; bind=lambda dn,pw:(lambda s:(s.sendall((lambda m:bytes([0x30,len(m)])+m)(bytes([2,1,1])+(lambda b:bytes([0x60,len(b)])+b)(bytes([2,1,3,4,len(dn)])+dn+bytes([0x80,len(pw)])+pw))),r:=s.recv(4096),s.close(),r)[3])(socket.create_connection(("127.0.0.1",2389),timeout=5)); r1=bind(b"uid=admin,dc=unb,dc=br",b"kylix_ldap_pass"); r2=bind(b"uid=kylix_user,dc=unb,dc=br",b"kylix_pass"); r3=bind(b"uid=admin,dc=unb,dc=br",b"wrong_pass"); assert b"\x0a\x01\x00" in r1, r1.hex(); assert b"\x0a\x01\x00" in r2, r2.hex(); assert b"\x0a\x01\x32" in r3, r3.hex(); print("  [10/10] LDAPv3 TCP :2389 -> BindResponse admin+user success (0x00) + wrong_pass rejected (0x32)")' || exit 1; \
		echo "=== Kylix VM Live Test (ems-bus HTTP + OAuth2 + LDAP, 10/10 checks): PASSED ==="; \
	)

fetch-otp-tests:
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

test-otp: bootstrap vm fetch-otp-tests
	@mkdir -p build/test build/otp_test
	erlc -o build/test test/kylix_otp_test.erl
	erl -pa build/stage2 -pa build/test -noshell -eval 'kylix_otp_test:run().'

test-fuzz: bootstrap vm
	@mkdir -p build/test build/fuzz
	erlc -o build/test test/kylix_fuzz_test.erl
	erl -pa build/stage2 -pa build/test -noshell -eval 'kylix_fuzz_test:run().'

test-bifs: bootstrap vm
	@mkdir -p build/test build/bif_test
	erlc -o build/test test/kylix_bif_test.erl
	erl -pa build/stage2 -pa build/test -noshell -eval 'kylix_bif_test:run().'

test-emsutil: bootstrap vm fetch-emsbus
	@mkdir -p build/test build/emsutil_test
	erlc -o build/test test/kylix_emsutil_test.erl
	erl -pa build/stage2 -pa build/test -noshell -eval 'kylix_emsutil_test:run().'

test: test-compat test-vm test-bifs test-emsutil test-otp test-fuzz test-emsbus test-emsbus-vm

clean:
	rm -rf build erl_crash.dump test/projects/erlangms/ems-bus/priv/db

.PHONY: docker-image docker-emsbus docker-up docker-down

docker-image:
	docker build --target runtime -t evertonagilar/kylix:$(VERSION) .

docker-emsbus: fetch-emsbus
	docker build --target ems-artifacts --output type=local,dest=build/docker .
	chmod 755 build/docker/ebin

docker-up: docker-image docker-emsbus
	docker compose up -d --no-build --pull never --wait --wait-timeout 90

docker-down:
	docker compose down

.PHONY: test-otp-libs
test-otp-libs:
	docker build --target otp-report --output type=local,dest=build/otp-libs .
	@test "$$(cat build/otp-libs/failures)" = 0

.PHONY: test-otp-full
test-otp-full: export OTP_MODULE := $(MODULE)
test-otp-full: REPORT := build/otp-libs/$(if $(MODULE),module,full).tsv
test-otp-full:
	@mkdir -p build/otp-libs
	docker build --target otp-suite --quiet -t kylix-otp-suite:$(VERSION) .
	docker run --rm --env OTP_MODULE --network none --read-only --tmpfs /tmp:rw,noexec,nosuid,size=256m,mode=1777 \
		--cap-drop ALL --security-opt no-new-privileges --pids-limit 512 --memory 2g \
		kylix-otp-suite:$(VERSION) > $(REPORT).tmp
	@mv $(REPORT).tmp $(REPORT)
	@awk -F '\t' 'NR>1 {n[$$6]++} END {for (s in n) print s, n[s]; exit (NR<2 || n["pass"] + n["same_error"] + n["same_exception"] != NR-1)}' $(REPORT)

.PHONY: fetch-ems-sdk jinterface test-jinterface
SDK_JAR = test/projects/erlangms/sdk/java/ems_java/lib/OtpErlang-1.13.2.jar
fetch-ems-sdk:
	@if [ ! -d test/projects/erlangms/sdk ]; then \
		mkdir -p test/projects/erlangms && git clone --depth 1 --branch v2026v13 https://github.com/erlangMS/sdk.git test/projects/erlangms/sdk; \
	fi

jinterface: fetch-ems-sdk
	@mkdir -p build/jinterface
	javac --release 11 -cp "$(SDK_JAR)" -d build/jinterface vm/KylixNode.java

# Uses only the isolated local laboratory. Never consult the host kubeconfig.
test-jinterface: jinterface
	@mkdir -p build/test
	./build/kylix_vm -pa build/stage3 -main kylix_beam -o build/test test/kylix_jinterface_test.erl
	@test "$$(docker network inspect -f '{{.Internal}}' kylix-unb)" = true
	@test "$$(docker inspect -f '{{.HostConfig.NetworkMode}}' kylix-k3s)" = kylix-unb
	docker exec kylix-k3s kubectl -n d-unb-servicos rollout status deploy/unb-servicos --timeout=210s
	docker exec -i kylix-k3s kubectl -n d-unb-servicos exec -i deploy/unb-servicos -c unb-servicos -- \
		sh -ec 'cat >/tmp/kylix_jinterface_test.beam; KYLIX_JINTERFACE=/opt/jinterface:/opt/jinterface/otp.jar timeout 18 kylix_vm -name kylix_probe@127.0.0.1 -setcookie erlangms -pa /tmp -main kylix_jinterface_test' < build/test/kylix_jinterface_test.beam
