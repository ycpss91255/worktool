#!/usr/bin/env bats
load "${BATS_TEST_DIRNAME}/../../helper/common"
bats_require_minimum_version 1.5.0

setup() {
    cd "$REPO_ROOT" || return 1
    export D="$BATS_TEST_TMPDIR" PATH="$BATS_TEST_TMPDIR:$PATH"
    cat >"$D/ssh" <<'SH'
#!/bin/sh
touch "$D/contact"
exit 99
SH
    chmod +x "$D/ssh"
}

@test "remote rejects missing and option-like aliases before SSH" {
    for arg in '' -oProxyCommand=x; do
        run just test remote ${arg:+"$arg"}
        assert_failure 2
        assert_output --partial 'SSH alias'
        [ ! -e "$D/contact" ]
    done
}

remote_shims() {
    cat >"$D/ssh" <<'SH'
#!/bin/sh
agent= x11= forwards= tty=
while [ "$1" != -- ]; do
    case "$1" in
        -T) tty=1 ;;
        -a) agent=1 ;;
        -x) x11=1 ;;
        -o) shift; [ "$1" = ClearAllForwardings=yes ] || exit 98; forwards=1 ;;
        *) exit 98 ;;
    esac
    shift
done
[ "$tty" = 1 ] && [ "$2" = "$ALIAS" ] || exit 98
if [ "$agent$x11$forwards" != 111 ]; then touch "$D/forwarding"; fi
shift 2
if [ -n "$CHECK_STDIN" ]; then
    case "$*" in
        "docker exec "*) ;;
        *) cat >>"$D/consumed" ;;
    esac
fi
if [ -n "$BLOCK" ] && echo "$*" | grep -q "$BLOCK"; then
    touch "$D/blocked"
    exec sleep 5
fi
case "$*" in
    "docker run "*|*" just test"*)
        if [ -n "$SIGNAL" ] && echo "$*" | grep -q "$PHASE"; then
            kill -"$SIGNAL" "$PPID"
        fi ;;
esac
case "$*" in
    nproc) echo "${CPUS-8}"; exit "${CPU_RC:-0}" ;;
    'cat /proc/loadavg') echo "${LOAD:-0.01} 0 0 1/1 1"; exit "${LOAD_RC:-0}" ;;
esac
exec /bin/sh -c "$*"
SH
    cat >"$D/docker" <<'SH'
#!/bin/bash
echo "$*" >>"$D/calls"
case "$1" in
    ps) echo "${ACTIVE:-}"; exit "${PS_RC:-0}" ;;
    image)
        case "$2" in
            ls) if [ "$*" = 'image ls -a --no-trunc -q' ]; then
                    echo "${INVENTORY:-}"
                    exit "${INVENTORY_RC:-0}"
                fi
                if [ -e "$D/pulled" ]; then
                    echo "${AFTER:-base}"
                    exit "${AFTER_LS_RC:-0}"
                fi
                echo "${BEFORE-base}" ;;
            rm) exit "${IMAGE_RC:-0}" ;;
        esac ;;
    container)
        if [ "${ABSENT:-0}" = 0 ]; then
            name=$(awk '/^run / {print $5}' "$D/calls" | tail -1)
            echo "base ${OWNER:-worktool} ${name#worktool-}"
        fi ;;
    inspect) [ "${ABSENT:-0}" = 0 ] || exit 1; echo base ;;
    run) touch "$D/pulled"; if [ "${CREATE_RC:-0}" = 0 ]; then echo created; fi; exit "${CREATE_RC:-0}" ;;
    rm)
        if [ -n "${SLOW_RM:-}" ]; then sleep 0.4; touch "$D/removed"; fi
        exit "${RM_RC:-0}" ;;
    exec)
        case "$*" in
            *" just test"*)
                printf '%s\n' "$@" >"$D/argv"
                echo 'ok 1 - live'
                echo diagnostic >&2
                if [ -n "${SLOW_RM:-}" ]; then touch "$D/ready"; exec sleep 10; fi
                exit "${TEST_RC:-0}" ;;
            *bundle*)
                mkdir "$D/clone" && cd "$D/clone" || exit 1
                command=${!#}
                exec bash -ec "${command//\/tmp\/head.bundle/$D/head.bundle}" ;;
            *) cat >"$D/setup"; exit "${BOOT_RC:-0}" ;;
        esac ;;
    *) exit 88 ;;
esac
SH
    chmod +x "$D/docker"
    mkdir -p "$D/repo/script/test" "$D/repo/lib"
    cp justfile "$D/repo/"
    cp script/test/{test.sh,remote.sh,justfile.test} "$D/repo/script/test/"
    cp lib/log.sh "$D/repo/lib/"
    cd "$D/repo" || return 1
    git init -q
    for value in base tip; do
        echo "$value" >tracked
        git add tracked
        git -c user.name=test -c user.email=test commit -qm "$value"
    done
    echo dirty >tracked
    export ALIAS="$RANDOM"
}

@test "remote refuses high load, running containers and failed probes without mutation" {
    remote_shims
    for probe in LOAD=42 LOAD=bad LOAD_RC=1 ACTIVE=busy PS_RC=1; do
        run env "$probe" just test remote "$ALIAS" unit
        assert_failure 1
        assert_output --regexp 'loadavg|docker ps'
        if [ -e "$D/calls" ]; then
            run grep -v '^ps ' "$D/calls"
            assert_failure 1
        fi
    done
}

@test "remote provisions a labelled privileged Ubuntu runner with its own Docker" {
    remote_shims
    run just test remote "$ALIAS" unit
    assert_success
    grep -E '^run .*--privileged .*--label owner=worktool .*--label worktool.run=[a-f0-9-]+ .*ubuntu:24.04 ' "$D/calls"
    grep 'dockerd ' "$D/setup"
    grep 'docker info' "$D/setup"
    grep '1000' "$D/setup"
    run env BOOT_RC=42 just test remote "$ALIAS" unit
    assert_failure
}

@test "remote delivers HEAD history and warns about uncommitted changes" {
    remote_shims
    run --separate-stderr just test remote "$ALIAS" unit
    assert_success
    [[ "${stderr:-}" == *HEAD*uncommitted* ]]
    assert_equal "$(git -C "$D/clone" rev-parse HEAD)" "$(git rev-parse HEAD)"
    assert_equal "$(git -C "$D/clone" show HEAD^:tracked)" base
    assert_equal "$(cat "$D/clone/tracked")" tip
}

@test "remote streams just test as uid 1000 with literal arguments and exact status" {
    remote_shims
    local pattern="a ' * \$(touch $D/leak) ;"
    run --separate-stderr env TEST_RC=17 just test remote "$ALIAS" unit 'a b.bats' --filter "$pattern"
    assert_failure 17
    assert_output 'ok 1 - live'
    [[ "${stderr:-}" == *diagnostic* ]]
    [ ! -e "$D/leak" ]
    grep -F 'exec -i -u 1000' "$D/calls"
    assert_equal "$(tail -5 "$D/argv")" "$(printf '%s\n' test unit 'a b.bats' --filter "$pattern")"
}

@test "remote removes only its named runner and volumes and fails on cleanup errors" {
    remote_shims
    local condition name
    for condition in TEST_RC=0 TEST_RC=17 CREATE_RC=8 RM_RC=1; do
        : >"$D/calls"
        run env "$condition" just test remote "$ALIAS" unit
        case "$condition" in
            TEST_RC=0) assert_success ;;
            TEST_RC=17) assert_failure 17 ;;
            RM_RC=1) assert_failure; assert_output --partial 'cleanup failed' ;;
            *) assert_failure ;;
        esac
        name=$(awk '/^run / {print $5}' "$D/calls")
        [[ "$name" == worktool-?* ]]
        assert_equal "$(grep '^rm ' "$D/calls")" "rm -fv $name"
        run grep prune "$D/calls"
        assert_failure 1
        if [ -d "$D/clone" ]; then mv "$D/clone" "$D/$condition"; fi
    done
}

@test "remote catches signals during creation and execution and removes this run" {
    remote_shims
    local signal phase
    for phase in 'docker run' 'just test'; do
        for signal in INT TERM HUP; do
            : >"$D/calls"
            run env SIGNAL="$signal" PHASE="$phase" node -e '
                const child = require("child_process").spawnSync(process.argv[1], process.argv.slice(2), {stdio:"inherit"})
                process.exit(child.status ?? 1)
            ' ./script/test/test.sh --remote "$ALIAS" unit
            assert_failure "$((128 + $(kill -l "$signal")))"
            grep '^rm -fv worktool-' "$D/calls"
            if [ -d "$D/clone" ]; then mv "$D/clone" "$D/$signal"; fi
        done
    done
}

@test "remote restores only a newly pulled image and reports inventory or removal errors" {
    remote_shims
    local mode
    for mode in existing fresh replaced failed unreadable; do
        : >"$D/calls"
        export BEFORE="" AFTER=base IMAGE_RC=0 AFTER_LS_RC=0
        case "$mode" in
            existing) BEFORE=base ;;
            replaced) AFTER=other ;;
            failed) IMAGE_RC=1 ;;
            unreadable) AFTER_LS_RC=1 ;;
        esac
        run just test remote "$ALIAS" unit
        case "$mode" in
            existing|fresh) assert_success ;;
            unreadable)
                assert_failure 1
                assert_output --partial "cleanup failed to query Ubuntu image"
                grep "^rm -fv worktool-" "$D/calls" ;;
            *) assert_failure ;;
        esac
        case "$mode" in
            fresh|failed) grep -E '^image rm .*ubuntu:24.04$' "$D/calls" ;;
            *) run grep '^image rm' "$D/calls"; assert_failure 1 ;;
        esac
        if [ -d "$D/clone" ]; then mv "$D/clone" "$D/$mode"; fi
        if [ -e "$D/pulled" ]; then mv "$D/pulled" "$D/$mode.pull"; fi
    done
}

@test "remote handles a pull without a container and refuses a foreign owner" {
    remote_shims
    run env ABSENT=1 BEFORE= CREATE_RC=1 just test remote "$ALIAS" unit
    assert_failure
    grep -E '^image rm .*ubuntu:24.04$' "$D/calls"
    run grep '^rm ' "$D/calls"
    assert_failure 1
    run env OWNER=other CREATE_RC=1 just test remote "$ALIAS" unit
    assert_failure
    assert_output --partial 'ownership'
    run grep '^rm ' "$D/calls"
    assert_failure 1
}

@test "just waits for slow cleanup after process group TERM HUP and INT" {
    remote_shims
    # Alpine ash optimizes away the last command. Keep the recipe shell
    # alive as dash does on the development host.
    cat >"$D/sh" <<'SH'
#!/bin/bash
flags=$1
line=$2
shift 2
exec /bin/sh "$flags" "$line; exit \$?" "$@"
SH
    chmod +x "$D/sh"
    local signal
    for signal in TERM HUP INT; do
        run env SLOW_RM=1 GROUP_SIGNAL="$signal" node -e '
            const fs = require("fs")
            const {D, ALIAS, GROUP_SIGNAL} = process.env
            const child = require("child_process").spawn("just", ["test","remote",ALIAS,"unit"],
                {detached:true, stdio:"ignore"})
            const timer = setInterval(() => {
                if (!fs.existsSync(D+"/ready")) return
                clearInterval(timer)
                process.kill(-child.pid, "SIG"+GROUP_SIGNAL)
            }, 10)
            const deadline = setTimeout(() => { process.kill(-child.pid,"SIGKILL") }, 15000)
            child.on("exit", (code, signal) => {
                clearInterval(timer)
                clearTimeout(deadline)
                const removed = fs.existsSync(D+"/removed")
                console.log({code,signal,removed})
                process.exitCode = removed && (signal || code > 0) ? 0 : 1
            })
        '
        assert_success
        mv "$D/clone" "$D/$signal"
        mv "$D/ready" "$D/$signal.ready"
        mv "$D/removed" "$D/$signal.removed"
    done
}

@test "launcher interrupts blocked bootstrap and bundle transfer before SSH completes" {
    remote_shims
    local phase
    for phase in 'bash -seuo' 'head.bundle'; do
        : >"$D/calls"
        run env BLOCK="$phase" node -e '
            const fs = require("fs")
            const {D, ALIAS} = process.env
            const child = require("child_process").spawn("./script/test/test.sh", ["--remote",ALIAS,"unit"],
                {stdio:"ignore"})
            let start
            const timer = setInterval(() => {
                if (!fs.existsSync(D+"/blocked")) return
                clearInterval(timer)
                start = Date.now()
                child.kill("SIGTERM")
            }, 10)
            child.on("exit", code => {
                clearInterval(timer)
                const elapsed = Date.now()-start
                console.log({code,elapsed})
                process.exitCode = code === 143 && elapsed < 2500 ? 0 : 1
            })
        '
        assert_success
        grep '^rm -fv worktool-' "$D/calls"
        mv "$D/blocked" "$D/$phase.done"
    done
}

@test "remote rejects load at half the available CPUs and invalid CPU probes" {
    remote_shims
    run env CPUS=8 LOAD=1.00 just test remote "$ALIAS" unit
    assert_success
    : >"$D/calls"
    local probe
    for probe in CPUS=0 CPUS=bad CPUS= CPU_RC=1 LOAD=4.00; do
        run env CPUS=8 "$probe" just test remote "$ALIAS" unit
        assert_failure 1
        assert_output --regexp 'CPU|loadavg'
    done
    run env CPUS=3 LOAD=1.50 just test remote "$ALIAS" unit
    assert_failure 1
    [ ! -s "$D/calls" ]
}

@test "remote accepts load 1.62 on eight CPUs when awk reserves load" {
    remote_shims
    REAL_AWK=$(command -v awk)
    export REAL_AWK
    cat >"$D/awk" <<'SH'
#!/bin/sh
case " $* " in
    *" -v load="*)
        echo "awk: fatal: cannot use gawk builtin \`load' as variable name" >&2
        exit 2 ;;
esac
exec "$REAL_AWK" "$@"
SH
    chmod +x "$D/awk"
    run env CPUS=8 LOAD=1.62 just test remote "$ALIAS" unit
    assert_success
    assert_output --partial 'ok 1 - live'
}

@test "absolute remote entry sends and reports the script checkout HEAD from another repo" {
    remote_shims
    local expected
    expected=$(git rev-parse HEAD)
    git init -q "$D/other"
    cd "$D/other" || return 1
    git -c user.name=test -c user.email=test commit -qm other --allow-empty
    run --separate-stderr "$D/repo/script/test/test.sh" --remote "$ALIAS" unit
    assert_success
    assert_equal "$(git -C "$D/clone" rev-parse HEAD)" "$expected"
    [[ "${stderr:-}" == *"HEAD=$expected"* ]]
}

@test "remote preserves digest-only images even after failed creation and requires an inventory" {
    remote_shims
    export INVENTORY=$'other\nbase\nlast'
    local absent
    for absent in 0 1; do
        : >"$D/calls"
        run --separate-stderr env BEFORE= ABSENT="$absent" CREATE_RC="$absent" just test remote "$ALIAS" unit
        if [ "$absent" = 0 ]; then assert_success; else assert_failure 1; fi
        [[ "${stderr:-}" == *"[WARN]"*"ubuntu:24.04"* ]]
        run grep '^image rm ' "$D/calls"
        assert_failure 1
        mv "$D/pulled" "$D/pulled-$absent"
    done
    : >"$D/calls"
    run env BEFORE= INVENTORY_RC=1 just test remote "$ALIAS" unit
    assert_failure 1
    assert_output --partial 'inventory'
    run grep '^run ' "$D/calls"
    assert_failure 1
}

create_with_broken_pipe() {
    CREATE_RC=8 ./script/test/test.sh --remote "$ALIAS" unit 2>&1 | :
    return "${PIPESTATUS[0]}"
}

create_with_full_stderr() {
    CREATE_RC=8 ./script/test/test.sh --remote "$ALIAS" unit 2>/dev/full
}

@test "remote cleans up failed creation when stderr fails with SIGPIPE" {
    remote_shims
    run create_with_broken_pipe
    assert_failure 8
    grep '^rm -fv worktool-' "$D/calls"
}

@test "remote cleans up failed creation when stderr fails with ENOSPC" {
    remote_shims
    run create_with_full_stderr
    assert_failure 8
    grep '^rm -fv worktool-' "$D/calls"
}

@test "remote leaves caller input untouched during probes and cleanup" {
    remote_shims
    run env CHECK_STDIN=1 just test remote "$ALIAS" unit <<<"caller input"
    assert_success
    [ ! -s "$D/consumed" ]
}

@test "remote disables forwarding on every SSH invocation" {
    remote_shims
    run env BEFORE= just test remote "$ALIAS" unit
    assert_success
    [ ! -e "$D/forwarding" ]
}

@test "remote help succeeds without an alias or SSH" {
    local flag
    for flag in --help -h; do
        run just test remote "$flag"
        assert_success
        assert_output --partial 'test.sh --remote SSH_ALIAS'
        [ ! -e "$D/contact" ]
    done
}
