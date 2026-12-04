#!/usr/bin/env bash
# Minimal test helpers; source from a test script.
PASS=0
FAIL=0

# Record a passing assertion.
ok() {
    echo "ok   $1"
    PASS=$((PASS + 1))
}

# Record a failing assertion.
nok() {
    echo "FAIL $1"
    FAIL=$((FAIL + 1))
}

# Run COMMAND and record pass/fail under DESCRIPTION.
check() {
    local desc=$1
    shift
    if "$@"; then ok "$desc"; else nok "$desc"; fi
}

# Assert exact string equality: assert_eq DESCRIPTION WANT GOT.
assert_eq() {
    if [[ "$2" == "$3" ]]; then ok "$1"; else nok "$1: want '$2', got '$3'"; fi
}

# Assert substring presence: assert_contains DESCRIPTION HAYSTACK NEEDLE.
assert_contains() {
    if [[ "$2" == *"$3"* ]]; then ok "$1"; else nok "$1: '$3' not found in: $2"; fi
}

# Poll COMMAND every 0.1s up to SECONDS until it succeeds.
wait_for() {
    local deadline=$((SECONDS + $1))
    shift
    until "$@"; do
        ((SECONDS < deadline)) || return 1
        sleep 0.1
    done
}

# Print summary and exit non-zero if any assertion failed.
finish() {
    echo "$PASS passed, $FAIL failed"
    exit $((FAIL > 0))
}
