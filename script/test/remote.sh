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
