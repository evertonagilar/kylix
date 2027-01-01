FROM erlang:29-slim@sha256:750997bf21a2fd5d619fc739c7ef4655d6294754da862793b802715dbddc566d AS otp-base
RUN apt-get update && apt-get install -y --no-install-recommends make \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /kylix
COPY Makefile .
COPY boot/ boot/
COPY src/ src/
COPY lib/kylix_ks.ks lib/
COPY shim/ shim/
RUN make bootstrap shim
WORKDIR /kylix/build
# The slim distribution omits the private headers used by prim_zip and gen_{tcp,udp}_socket.
ADD --checksum=sha256:e0122ccd27cc1c826a658584187ee388e576315e9a3698c85f1f23ec2d845dbb https://raw.githubusercontent.com/erlang/otp/OTP-29.2.1/erts/preloaded/src/zip_internal.hrl /usr/local/lib/erlang/lib/erts-17.1.4/src/zip_internal.hrl
ADD --checksum=sha256:ce9f94f706f2a8b5e34e4af8267b35be55f09f13e141ece4971c98098fc27acf https://raw.githubusercontent.com/erlang/otp/OTP-29.2.1/lib/kernel/src/socket_int.hrl /usr/local/lib/erlang/lib/kernel-11.0.6/src/socket_int.hrl
ADD --checksum=sha256:809fa1ed21450f59827d1e9aec720bbc4b687434fa22283c6cb5dd82a47ab9c0 https://raw.githubusercontent.com/erlang/otp/OTP-29.2.1/LICENSE.txt otp/licenses/OTP/LICENSE.txt
ADD --checksum=sha256:2c7c46406b84c73c756d3024d23b175466c43eafc4354e1e8c485d97c4040ddb https://raw.githubusercontent.com/erlang/otp/OTP-29.2.1/LICENSES/Unicode-3.0.txt otp/licenses/OTP/Unicode-3.0.txt
COPY test/kylix_otp_lib.erl ./
RUN test "$(cat /usr/local/lib/erlang/releases/29/OTP_VERSION)" = 29.2.1 \
    && mkdir oracle && erlc -o oracle kylix_otp_lib.erl \
    && erl -pa stage2 -pa oracle -noshell -s kylix_otp_lib runtime -s init stop
RUN set -e; { \
      echo "Erlang/OTP 29.2.1 compiled from source by Kylix. https://github.com/erlang/otp/tree/OTP-29.2.1"; \
      echo "Unicode data copyright © 1991-2026 Unicode, Inc."; \
      for app in otp/lib/*; do \
        find /usr/local/lib/erlang/lib/"${app##*/}"/ -type f '(' -name '*.erl' -o -name '*.hrl' ')' \
          -exec sed -n '/%CopyrightBegin%/,/%CopyrightEnd%/p' {} +; \
      done; \
    } > otp/licenses/OTP/NOTICES && chmod 644 otp/licenses/OTP/*

FROM otp-base AS otp-tree
# What tools like relx also look for in an installation.
RUN set -e; cd /usr/local/lib/erlang; T=/kylix/build/otp; \
    for app in $T/lib/*; do \
      find "lib/${app##*/}/" -type f '(' -path '*/src/*.[eh]rl' -o -name '*.appup' ')' -exec cp --parents '{}' $T/ ';'; \
    done; \
    cp -r --parents erts-*/src $T/
# The libraries of Kylix. The one that reads .ks was made by the bootstrap, and makes the Erlang of the others.
# compile_file/2 only makes code: that they are right is checked by the official compiler.
COPY lib/ libs/
RUN set -e; L=otp/lib/kylix-1.0.5; mkdir -p $L/ebin $L/src $L/include; cp libs/*.ks erl/kylix_ks.erl $L/src; cp libs/include/*.hrl $L/include; cp libs/kylix.app $L/ebin; \
    for m in kylix_ks kylix_string kylix_grammar kylix_template kylix_jinja kylix_jinja_run kylix_jinja_filters kylix_security kylix_authenticator kylix_authorizer kylix_identity_manager kylix_jwt kylix_issuer kylix_keycloak kylix_kauth kylix_ldap kylix_oauth2 kylix_password kylix_db_owner kylix_oauth2_server kylix_local_store kylix_local_auth kylix_auth kylix_session kylix_oidc kylix_login kylix_cli_login kylix_request kylix_response kylix_flash kylix_reconcile kylix_plan kylix_events kylix_stream kylix_flow kylix_http2 kylix_protobuf kylix_grpc kylix_rpc kylix_dns kylix_service kylix_hosts kylix_cert kylix_vfs kylix_new kylix_build kylix_query_provider kylix_yaml kylix_json kylix_csv kylix_http_query kylix_k8s_query kylix_native_deps kylix_db_port kylix_db kylix_db_migration kylix_context kylix_kv kylix_kv_provider kylix_kv_memory kylix_kv_sqlite kylix_kv_redis kylix_consensus kylix_cluster_link kylix_cluster_data kylix_cluster_kubernetes kylix_cluster_join kylix_cluster kylix_kv_distributed kylix_redis kylix_duration kylix_env kylix_config kylix_diag kylix_check kylix_semantic kylix_semantic_provider kylix_semantic_cli kylix_semantic_mcp kylix_effects kylix_contracts kylix_mailbox; do erl -pa stage2 -pa $L/ebin -noshell -eval " \
      Ks = \"$L/src/$m.ks\", Erl = \"$L/src/$m.erl\", \
      filelib:is_regular(Erl) orelse case kylix_ks:file(Ks) of \
        {ok, Text} -> ok = file:write_file(Erl, Text); \
        {error, {Line, _, Why}} -> io:format(\"~ts:~p: ~ts~n\", [Ks, Line, Why]), halt(1) \
      end, \
      {ok,_} = compile:file(Erl, [strong_validation, report_errors, {i,\"$L/include\"}]), \
      {ok,_} = kylix_beam:compile_file(Erl, [{outdir,\"$L/ebin\"}, {i,\"$L/include\"}]), halt()."; done; \
    echo kylix-1.0.5 >> otp/releases/29/installed_application_versions

# The official Erlang, for the suites that compare with it.
FROM otp-base AS test-env
RUN apt-get update && apt-get install -y --no-install-recommends git curl procps ca-certificates

# The C program of the odbc application. Built on the oldest C library that has to run it.
FROM ubuntu:24.04 AS odbc
RUN apt-get update && apt-get install -y --no-install-recommends gcc libc6-dev unixodbc-dev
COPY --from=otp-base /usr/local/lib/erlang/usr/ /ei/
ADD --checksum=sha256:b60df15e8c61bb4f625d6cc03d366cd909c89aa18875f042589c48b88478ff52 https://raw.githubusercontent.com/erlang/otp/OTP-29.2.1/lib/odbc/c_src/odbcserver.c /src/
ADD --checksum=sha256:19850dec5188e6deeca4d9eb024485b4d363e4a46d60c2f61e1b6966e699c66d https://raw.githubusercontent.com/erlang/otp/OTP-29.2.1/lib/odbc/c_src/odbcserver.h /src/
RUN gcc -O2 -D_GNU_SOURCE -DUNIX -D_REENTRANT -DHAVE_STRUCT_SOCKADDR_IN6_SIN6_ADDR -I/ei/include \
    -o /odbcserver /src/odbcserver.c -L/ei/lib -lei -lodbc -lpthread

# External native SQLx SQLite helper (outside VM, bundled only for apps that import kylix_db, #166).
FROM rust:1-slim-bookworm AS db-helper
WORKDIR /helper
COPY native/kylix-db-helper/Cargo.toml ./
COPY native/kylix-db-helper/src/ src/
RUN cargo build --release && cp target/release/kylix-db-helper /kylix-db-helper

FROM scratch AS otp-runtime
COPY --from=otp-tree /kylix/build/otp/ /
COPY --from=odbc /odbcserver /lib/odbc-2.17.3/priv/bin/odbcserver
COPY --from=db-helper /kylix-db-helper /lib/kylix-1.0.5/priv/bin/kylix-db-helper

# The pieces of machine code of the JIT: a module of the VM that rustc compiles apart, for boot/kylix_stencils.erl to take
# them out of the object file. They use a calling convention that rustc has only with RUSTC_BOOTSTRAP. It has to be the same rustc as below: both see the same structures.
FROM rust:1-slim-bookworm AS rust
RUN rustup component add llvm-tools
WORKDIR /kylix
COPY vm/ vm/
COPY --from=otp-runtime / build/otp/
RUN RUSTC_BOOTSTRAP=1 rustc --edition 2021 -O -C codegen-units=1 -C panic=abort -C relocation-model=static -C no-redzone=yes --cfg stencils --crate-type=lib --emit=obj vm/kylix_vm.rs -o stencils.o

FROM otp-base AS stencils
WORKDIR /stencils
COPY boot/kylix_stencils.erl ./
COPY --from=rust /kylix/stencils.o ./
RUN erlc kylix_stencils.erl && erl -noinput -eval 'kylix_stencils:main(["stencils.o", "stencils.bin"]), halt().'

# The VM is compiled twice. The first one counts what it executes while it compiles some modules, and with these counts
# rustc puts together what runs together: about 10% faster. On an old C library, for the package to run in more systems.
FROM rust AS vm
COPY --from=stencils /stencils/stencils.bin build/
RUN set -e; rust() { rustc --edition 2021 -O -C codegen-units=1 -C panic=abort -C lto=fat vm/kylix_vm.rs "$@"; }; \
    B=build/otp/erts-17.1.4/bin; mkdir -p $B out; \
    rust -C profile-generate=/profile -o $B/beam.smp; ln -s beam.smp $B/erlc; \
    for m in lists gb_trees io_lib_format; do KYLIX_TARGET=64MB $B/erlc -o out build/otp/lib/stdlib-8.1.3/src/$m.erl; done; \
    KYLIX_TARGET=8MB $B/erlc -o out build/otp/lib/stdlib-8.1.3/src/string.erl; \
    KYLIX_JIT=0 KYLIX_TARGET=64MB $B/erlc -o out build/otp/lib/stdlib-8.1.3/src/lists.erl; \
    $(rustc --print sysroot)/lib/rustlib/*/bin/llvm-profdata merge -o vm.profdata /profile; \
    rust -C profile-use=/kylix/vm.profdata -o /usr/local/bin/kylix_vm

FROM scratch AS vm-program
COPY --from=vm /usr/local/bin/kylix_vm /

FROM otp-base AS compiler
WORKDIR /kylix
COPY --from=odbc /odbcserver build/otp/lib/odbc-2.17.3/priv/bin/odbcserver
COPY --from=vm /usr/local/bin/kylix_vm build/kylix_vm
RUN make -o otp -o build/kylix_vm -o bootstrap programs stage3

FROM compiler AS otp-libs
WORKDIR /kylix/build
COPY test/otp/ cases/
COPY test/kylix_otp_probe.erl ./
RUN erlc -o oracle kylix_otp_probe.erl \
    && erl -pa stage3 -pa oracle -noshell -s kylix_otp_lib build -s init stop \
    && ./kylix_vm -pa stage3 -main kylix_beam -o . kylix_otp_probe.erl
RUN timeout 120 ./kylix_vm -main kylix_otp_probe \
    && erl -pa oracle -noshell -s kylix_otp_lib verify -s init stop

FROM scratch AS otp-report
COPY --from=otp-libs /kylix/build/coverage.tsv /kylix/build/failures /

FROM otp-libs AS otp-verified
RUN test "$(cat failures)" = 0
FROM otp-verified AS otp-suite
COPY test/kylix_otp_suite.erl ./
RUN erlc -o oracle kylix_otp_suite.erl && ./kylix_vm -pa stage3 -main kylix_beam -o . kylix_otp_suite.erl
ENV ERL_CRASH_DUMP=/dev/null HOME=/tmp LANG=C.UTF-8
USER 65534:65534
# Where the virtual machine leaves what does not fit in its memory.
ENV KYLIX_SWAP=/tmp
ENTRYPOINT ["./kylix_vm", "-pa", "/kylix/build", "-main", "kylix_otp_suite"]

# The same cases with the modules of OTP that the official compiler made: it uses instructions that Kylix never emits.
FROM otp-suite AS otp-suite-official
USER root
RUN for d in otp/lib/*/ebin; do a=${d#otp/lib/}; a=/usr/local/lib/erlang/lib/${a%/ebin}/ebin; \
      case $a in */erts-*) continue;; esac; \
      for f in $d/*.beam; do b=${f##*/}; test $b = compile.beam || test ! -f $a/$b || cp $a/$b $f; done; done
USER 65534:65534


FROM compiler AS ems-build
RUN apt-get update && apt-get install -y --no-install-recommends git ca-certificates \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY test/projects/erlangms/ems-bus/rebar.config test/projects/erlangms/ems-bus/rebar.lock ./
RUN rebar3 get-deps
COPY test/projects/erlangms/ems-bus/include/ include/
COPY test/projects/erlangms/ems-bus/src/ src/
RUN PATH="/kylix/build/otp/bin:$PATH" rebar3 compile \
    && mkdir /ebin && cp /app/_build/default/lib/*/ebin/*.beam /ebin/ \
    && cp /app/_build/default/lib/*/ebin/*.app /ebin/ \
    && test -f /ebin/ems_bus.beam \
    && erl -noshell -eval 'lists:foreach(fun(F) -> {ok, {_, [{compile_info, Info}]}} = beam_lib:chunks(F, [compile_info]), "kylix-1.0.5" = proplists:get_value(version, Info) end, filelib:wildcard("/ebin/*.beam")), halt().'

FROM scratch AS ems-artifacts
COPY --from=ems-build /ebin/ /ebin/

FROM debian:trixie-slim AS runtime
RUN apt-get update && apt-get install -y --no-install-recommends curl ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --create-home --home-dir /app --uid 10001 kylix
COPY --from=compiler /kylix/build/kylix_vm /opt/kylix/bin/kylix_vm
COPY --from=compiler /kylix/build/stage3/ /opt/kylix/ebin/
COPY --from=otp-verified /kylix/build/otp/ /opt/kylix/otp/
COPY --from=otp-runtime /lib/kylix-1.0.5/ /opt/kylix/otp/lib/kylix-1.0.5/
ENV PATH="/opt/kylix/bin:${PATH}"
USER kylix
WORKDIR /app
ENTRYPOINT ["kylix_vm", "-pa", "/opt/kylix/ebin"]
CMD ["--version"]
