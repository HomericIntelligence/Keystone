#!/usr/bin/env bash
# Behavior test for the `make lint` dispatch (issue #636 residual scope).
#
# Contract:
#   1. Host tools present  -> lint runs natively via `uv run`, container never touched.
#   2. Host tools missing and no opt-in -> make fails loudly naming clang-tidy/cppcheck,
#      and the container is never started.
#   3. LINT_IN_CONTAINER=1 -> container path is used.
#
# Hermetic: builds a restricted PATH of symlinks with fake clang-tidy/cppcheck/uv/
# podman-compose binaries that only log their invocation. No real tool ever runs.
set -u

ROOT="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
cd "$ROOT" || exit 1

failures=0
check() { # check <description> <condition:0-ok>
  if [[ "$2" -eq 0 ]]; then
    echo "PASS: $1"
  else
    echo "FAIL: $1"
    failures=$((failures + 1))
  fi
}

makerestricted() { # makerestricted <dir> <with_tools:0|1>
  local dir="$1" with_tools="$2"
  mkdir -p "$dir"
  ln -sf /usr/bin/* /bin/* "$dir"/ 2>/dev/null
  find "$dir" -maxdepth 1 \( -name 'clang-tidy*' -o -name 'cppcheck*' -o -name 'uv' -o -name 'podman-compose*' \) -delete
  printf '#!/bin/sh\necho "FAKE-PODMAN:$*" >> "%s/calls.log"\nexit 0\n' "$dir" >"$dir/podman-compose"
  printf '#!/bin/sh\necho "FAKE-UV:$*" >> "%s/calls.log"\nexit 0\n' "$dir" >"$dir/uv"
  if [[ "$with_tools" -eq 1 ]]; then
    printf '#!/bin/sh\nexit 0\n' >"$dir/clang-tidy"
    printf '#!/bin/sh\nexit 0\n' >"$dir/cppcheck"
  fi
  chmod +x "$dir/podman-compose" "$dir/uv" "$dir/clang-tidy" "$dir/cppcheck" 2>/dev/null
  : >"$dir/calls.log"
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# --- Case 1: tools present -> native uv path, no container ---
makerestricted "$TMP/with-tools" 1
env PATH="$TMP/with-tools" timeout 30 make lint >"$TMP/case1.out" 2>&1
check "case1: make lint exits 0 with host tools" $?
grep -q "FAKE-UV:run ./scripts/run_static_analysis.sh" "$TMP/with-tools/calls.log"
check "case1: native path invokes uv run run_static_analysis.sh" $?
! grep -q "FAKE-PODMAN" "$TMP/with-tools/calls.log"
check "case1: container never touched" $?

# --- Case 2: tools missing, no opt-in -> loud failure, no container ---
makerestricted "$TMP/no-tools" 0
env PATH="$TMP/no-tools" timeout 30 make lint >"$TMP/case2.out" 2>&1
rc=$?
[[ $rc -ne 0 ]]
check "case2: make lint fails without host tools" $?
grep -q "clang-tidy" "$TMP/case2.out" && grep -q "cppcheck" "$TMP/case2.out"
check "case2: error names clang-tidy and cppcheck" $?
! grep -q "FAKE-PODMAN" "$TMP/no-tools/calls.log"
check "case2: container never started" $?

# --- Case 3: explicit opt-in -> container path ---
makerestricted "$TMP/opt-in" 0
env PATH="$TMP/opt-in" timeout 30 make LINT_IN_CONTAINER=1 lint >"$TMP/case3.out" 2>&1
check "case3: make LINT_IN_CONTAINER=1 lint exits 0" $?
grep -q "FAKE-PODMAN:up -d dev" "$TMP/opt-in/calls.log"
check "case3: container started on opt-in" $?

if [[ $failures -ne 0 ]]; then
  echo "RESULT: $failures expectation(s) failed"
  exit 1
fi
echo "RESULT: all lint-dispatch expectations passed"
