#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=../../lib/log.sh
source "$(dirname "$0")/../../lib/log.sh"

fail() {
    log_error "test.sh: $*"
    exit 1
}

target=$1
shift
remote() {
    ssh -T -- "$target" "$1"
}

load=$(remote 'cat /proc/loadavg') || fail "cannot read /proc/loadavg"
load=${load%% *}
[[ $load =~ ^[0-9]+([.][0-9]+)?$ ]] || fail "invalid /proc/loadavg"
(( 10#${load%%.*} < 1 )) || fail "busy: loadavg $load"
active=$(remote 'docker ps -q') || fail "docker ps failed"
[[ -z $active ]] || fail "busy: docker ps found running containers"

read -r id </proc/sys/kernel/random/uuid
name=worktool-$id
remote "docker run -d --privileged --name $name --label owner=worktool --label worktool.run=$id -v /var/lib/docker ubuntu:24.04 sleep infinity" >&2
remote "docker exec -i $name bash -seuo pipefail" >&2 <<'BOOT'
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends docker.io docker-buildx git ca-certificates curl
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

log_info "sending HEAD only; uncommitted changes are excluded"
runner="docker exec -i -u 1000 -w /work $name"
git bundle create - HEAD |
    remote "$runner bash -ec 'cat >/tmp/head.bundle && git clone /tmp/head.bundle .'" >&2
