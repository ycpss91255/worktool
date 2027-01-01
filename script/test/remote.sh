#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source-path=SCRIPTDIR/../../lib
# shellcheck source=log.sh
source "${SCRIPT_DIR}/../../lib/log.sh"

fail() {
    log_error "test.sh: $*"
    exit 1
}

target=$1
ssh_cmd=(ssh -T -a -x -o ClearAllForwardings=yes -- "$target")
shift
remote() {
    "${ssh_cmd[@]}" "$1" </dev/null
}

load=$(remote 'cat /proc/loadavg') || fail "cannot read /proc/loadavg"
load=${load%% *}
[[ $load =~ ^([0-9]+)([.]([0-9])[0-9]*)?$ ]] || fail "invalid /proc/loadavg"
# Half-CPU thresholds are exact in tenths. Truncate, never round up.
load_tenths=$((10#${BASH_REMATCH[1]} * 10 + ${BASH_REMATCH[3]:-0}))
cpus=$(remote nproc) || fail "cannot query remote CPU count"
[[ $cpus =~ ^[1-9][0-9]*$ ]] || fail "invalid remote CPU count"
if (( load_tenths >= cpus * 5 )); then
    fail "busy: loadavg $load on $cpus CPUs"
fi
active=$(remote 'docker ps -q') || fail "docker ps failed"
[[ -z $active ]] || fail "busy: docker ps found running containers"

image_id() {
    remote 'docker image ls --no-trunc -q ubuntu:24.04'
}
inventory=$(remote 'docker image ls -a --no-trunc -q') || fail "cannot query image inventory"
before=$(image_id) || fail "cannot query Ubuntu image"

read -r id </proc/sys/kernel/random/uuid
name=worktool-$id

# Diagnostics are best effort: a broken stderr must not abort removal under errexit.
cleanup_log() {
    if ! "$@"; then return 0; fi
}

cleanup() {
    trap '' INT TERM HUP PIPE
    if [[ -n ${client:-} ]]; then
        if ! kill -TERM "$client" 2>/dev/null; then cleanup_log log_info "SSH already stopped"; fi
    fi
    if [[ -n ${creating:-} ]]; then
        wait "$creating" || cleanup_log log_warn "creation interrupted"
    fi
    local record used="" current prior
    record=$(remote "docker container ls -a --filter 'name=^/$name$' --format '{{.Image}} {{.Label \"owner\"}} {{.Label \"worktool.run\"}}'") ||
        fail "cleanup failed to query $name"
    if [[ -n $record ]]; then
        [[ ${record#* } == "worktool $id" ]] || fail "cleanup refused: ownership mismatch for $name"
        used=$(remote "docker inspect --format '{{.Image}}' $name") || fail "cleanup failed to inspect $name"
        remote "docker rm -fv $name" >&2 || fail "cleanup failed for $name"
    fi
    if [[ -z $before ]]; then
        current=$(image_id) || fail "cleanup failed to query Ubuntu image"
        [[ -n $current ]] || return 0
        [[ -z $used || $current == "$used" ]] || fail "cleanup failed: Ubuntu tag changed"
        # With no container after a failed create, only the tag identifies the image.
        while IFS= read -r prior; do
            if [[ $prior == "$current" ]]; then
                cleanup_log log_warn "keeping ubuntu:24.04 to protect pre-existing image $current"
                return 0
            fi
        done <<<"$inventory"
        remote 'docker image rm --no-prune ubuntu:24.04' >&2 || fail "image cleanup failed"
    fi
}
# A group TERM also reaches just, which forwards TERM to its child.
# Ignore the duplicate before entering EXIT, not only inside cleanup.
interrupt() {
    trap '' INT TERM HUP
    exit "$1"
}
trap cleanup EXIT
trap 'interrupt 130' INT
trap 'interrupt 143' TERM
trap 'interrupt 129' HUP
# Let creation settle before EXIT looks for the runner, even on group INT.
setsid "${ssh_cmd[@]}" "docker run -d --privileged --name $name --label owner=worktool --label worktool.run=$id -v /var/lib/docker ubuntu:24.04 sleep infinity" >&2 &
creating=$!
wait "$creating"
creating=""
# Bash dispatches traps immediately during wait, even for launcher-only signals.
wait_client() {
    local rc=0
    client=$!
    wait "$client" || rc=$?
    client=""
    return "$rc"
}

setsid "${ssh_cmd[@]}" "docker exec -i $name bash -seuo pipefail" >&2 <<'BOOT' &
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends docker.io docker-buildx git ca-certificates curl
# Same pinned musl binaries as Dockerfile.test.
case "$(uname -m)" in
    x86_64) sum=409044617b6f06517c1035e55ca38c8c856ff8b650e41bc2aa1ef82d5903a23e ;;
    aarch64) sum=23871b1702bfd550fb5f901778fd4290ecf2ee034a45a889fbe96d89b188086d ;;
    *) exit 1 ;;
esac
curl -fsSL -o /tmp/just.tgz "https://github.com/casey/just/releases/download/1.59.0/just-1.59.0-$(uname -m)-unknown-linux-musl.tar.gz"
echo "$sum  /tmp/just.tgz" | sha256sum -c -
tar xzf /tmp/just.tgz -C /usr/local/bin just
id 1000 >/dev/null || useradd -m -u 1000 runner
install -d -o 1000 /work
dockerd --storage-driver=vfs >/tmp/docker.log 2>&1 </dev/null &
for ((i=0; i<60; i++)); do
    if docker info >/dev/null 2>&1; then
        chown 1000 /var/run/docker.sock
        exit 0
    fi
    sleep 1
done
cat /tmp/docker.log
exit 1
BOOT
wait_client

log_info "sending HEAD only; uncommitted changes are excluded"
runner="docker exec -i -u 1000 -w /work $name"
git -C "$SCRIPT_DIR/../.." bundle create - HEAD |
    setsid "${ssh_cmd[@]}" "$runner bash -ec 'cat >/tmp/head.bundle && git clone /tmp/head.bundle . && git log -1 --format=HEAD=%H'" >&2 &
wait_client

# SSH passes a single command to the login shell. Escape embedded quotes
# without relying on Bash-specific quoting in that shell.
command="$runner just test"
for arg in "$@"; do
    command+=" '${arg//\'/\'\\\'\'}'"
done
# wait is interruptible even when only the launcher receives the signal.
setsid "${ssh_cmd[@]}" "$command" </dev/null &
wait_client
