#!/bin/bash
# test.sh -- Build and test the Swift package on macOS (host or CI) and write
# the result to _logs/test.log, where a Claude session in the Docker
# container (which has no Swift toolchain) reads it.
#
# Usage: scripts/test.sh [--perf] [--filter <regex>]
#   --perf            also run the timing tests in PerformanceTests.swift
#                     (skipped by default: they are noise on a busy machine)
#   --filter <regex>  run only the tests matching <regex> (swift test --filter)
#
# Exit code: that of the failing step, 0 when build and tests pass.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PKG_DIR="$REPO_DIR/LinakControl"
LOG_DIR="$REPO_DIR/_logs"
LOG_FILE="$LOG_DIR/test.log"
PERF_TESTS_PATTERN='(Latency|Throughput|Performance)Tests'

RUN_PERF=false
FILTER=""

while [ $# -gt 0 ]; do
    case "$1" in
        --perf) RUN_PERF=true ;;
        --filter)
            if [ $# -lt 2 ]; then
                echo "--filter needs a regex" >&2
                exit 2
            fi
            FILTER="$2"
            shift
            ;;
        -h|--help)
            sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
    esac
    shift
done

if [ "$(uname -s)" != "Darwin" ]; then
    echo "test.sh needs macOS (run it on the host, not in the container)." >&2
    exit 2
fi

mkdir -p "$LOG_DIR"
: > "$LOG_FILE"

log() {
    printf '%s\n' "$*" | tee -a "$LOG_FILE"
}

# Runs a step, streams its output to the terminal and the log, and returns
# the step's own exit code (not tee's).
run_step() {
    local name="$1"
    shift
    log ""
    log "=== $name: $*"
    local status=0
    (cd "$PKG_DIR" && "$@") 2>&1 | tee -a "$LOG_FILE" || status=${PIPESTATUS[0]}
    log "=== $name: exit $status"
    return "$status"
}

finish() {
    local status="$1"
    log ""
    log "finished: $(date '+%Y-%m-%d %H:%M:%S %z')"
    if [ "$status" -eq 0 ]; then
        log "RESULT: PASS"
    else
        log "RESULT: FAIL (exit $status)"
    fi
    exit "$status"
}

cd "$REPO_DIR"
DIRTY="clean"
if [ -n "$(git status --porcelain)" ]; then
    DIRTY="uncommitted changes"
fi

log "test.sh"
log "started:  $(date '+%Y-%m-%d %H:%M:%S %z')"
log "branch:   $(git rev-parse --abbrev-ref HEAD)"
log "commit:   $(git rev-parse --short HEAD) ($DIRTY)"
log "macOS:    $(sw_vers -productVersion)"
log "swift:    $(swift --version 2>&1 | head -1)"
log "perf:     $RUN_PERF"
log "filter:   ${FILTER:-none}"

TEST_ARGS=()
if [ -n "$FILTER" ]; then
    TEST_ARGS+=(--filter "$FILTER")
fi
if [ "$RUN_PERF" = false ]; then
    TEST_ARGS+=(--skip "$PERF_TESTS_PATTERN")
fi

STATUS=0
run_step build swift build || STATUS=$?
if [ "$STATUS" -eq 0 ]; then
    # ${arr[@]+"${arr[@]}"}: bash 3.2 treats an empty array as unset under set -u.
    run_step test swift test ${TEST_ARGS[@]+"${TEST_ARGS[@]}"} || STATUS=$?
fi

finish "$STATUS"
