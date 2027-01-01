#!/usr/bin/env bats
load "${BATS_TEST_DIRNAME}/../../helper/common"
bats_require_minimum_version 1.5.0

setup() {
    cd "$REPO_ROOT"
    export D="$BATS_TEST_TMPDIR" PATH="$BATS_TEST_TMPDIR:$PATH"
    printf '#!/bin/sh\ntouch "$D/contact"\nexit 99\n' >"$D/ssh"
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
