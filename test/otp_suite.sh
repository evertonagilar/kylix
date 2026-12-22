#!/bin/sh
# Each call gets two fresh runtimes with independent scratch directories.
set -eu
export ERL_CRASH_DUMP=/dev/null HOME=/tmp LANG=C.UTF-8
export ROOT=/kylix/build
ulimit -c 0
if [ "$#" = 1 ]; then
    out=/tmp/$1
    mkdir "$out"
    input=$ROOT/vectors/$1
    for side in otp vm; do
        mkdir "$out/work"
        cd "$out/work"
        printf 'fixture.\n' > sample.txt
        mkdir empty
        if [ "$side" = otp ]; then
            set -- erl +S 1:1 +A 1 +SDio 1 +SDcpu 1 -noshell -pa "$ROOT/oracle" -s kylix_otp_suite oracle -extra
        else
            export KYLIX_OTP_LIB="$ROOT/otp/lib"
            set -- "$ROOT/kylix_vm" -pa "$ROOT" -main kylix_otp_probe
        fi
        status=0
        timeout -k 1s 3s "$@" "$input" "$out/$side.etf" </dev/null >/dev/null 2>&1 || status=$?
        cd "$out"
        mv work "$side"
        printf %s "$status" > "$out/$side.exit"
    done
else
    cd "$ROOT"
    erl +S 2 -noshell -pa oracle -s kylix_otp_suite select > /tmp/ids
    xargs -r -P 12 -n 1 sh "$ROOT/otp_suite.sh" </tmp/ids
    exec erl +S 2 -noshell -pa "$ROOT/oracle" -s kylix_otp_suite report
fi
