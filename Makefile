.PHONY: all stage0 stage1 stage2 bootstrap test test-compat test-emsbus fetch-emsbus clean

SRCS = src/kylix_front.erl src/kylix_mid.erl src/kylix_beam.erl

all: bootstrap test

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

test-compat: bootstrap
	@mkdir -p build/test
	erlc -o build/test test/kylix_compat_test.erl
	erl -pa build/stage2 -pa build/test -noshell -eval 'kylix_compat_test:run().'

fetch-emsbus:
	@if [ ! -d test/projects/ems-bus ]; then \
		mkdir -p test/projects && git clone --depth 1 https://github.com/erlangMS/ems-bus.git test/projects/ems-bus; \
	fi
	@mkdir -p test/projects/ems-bus/_deps
	@clone_ref() { \
		if [ ! -d "test/projects/ems-bus/_deps/$$1" ]; then \
			git clone -q "$$2" "test/projects/ems-bus/_deps/$$1" && git -C "test/projects/ems-bus/_deps/$$1" checkout -q "$$3"; \
		fi; \
	}; \
	clone_ref cowboy https://github.com/ninenines/cowboy 3ea8395eb8f53a57acb5d3c00b99c70296e7cdbd; \
	clone_ref cowlib https://github.com/ninenines/cowlib 1eb7f4293a652adcfe43b1835d22c58d8def839f; \
	clone_ref json_rec https://github.com/justinkirby/json_rec 8c72324e0f6fca8534ca733f8af03d4808f7e3be; \
	clone_ref jsx https://github.com/talentdeficit/jsx b1289a16ae3fed51b9f722cbfb6f412c3131f540; \
	clone_ref mochiweb https://github.com/mochi/mochiweb.git edea3841bf7492a6ec1e654ce086aa1dd6505f8a; \
	clone_ref parse_trans https://github.com/uwiger/parse_trans.git d99fb36755c813a5db23e6f93741aa58323ef911; \
	clone_ref poolboy https://github.com/devinus/poolboy.git 29be47db8c2be38b18c908e43a80ebb7b9b6116b; \
	clone_ref ranch https://github.com/ninenines/ranch ebf216e91ef2ae54d378234062db949d95f01c0d; \
	clone_ref rfc3339 https://github.com/andreineculau/rfc3339 dcc77d66430490620677de8140a3415dfbd3fa61

test-emsbus: bootstrap fetch-emsbus
	@mkdir -p build/test
	erlc -o build/test test/kylix_emsbus_test.erl
	erl -pa build/stage2 -pa build/test -noshell -eval 'kylix_emsbus_test:run().'

test: test-compat test-emsbus

clean:
	rm -rf build erl_crash.dump test/projects/ems-bus/priv/db
