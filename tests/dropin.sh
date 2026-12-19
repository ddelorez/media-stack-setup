#!/usr/bin/env bash
# Regression checks for the docker.service mount drop-in and die() logging.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DROPIN="${ROOT}/systemd/docker-media-stack-mounts.conf"
# shellcheck disable=SC1091
source "${ROOT}/scripts/lib.sh"

fail_test() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

pass() {
  printf 'ok: %s\n' "$*"
}

[[ -f "${DROPIN}" ]] || fail_test "missing ${DROPIN}"

if grep -qE 'RequiresMountsFor=.*/mnt/scratch-incomplete.*/mnt/scratch-temp.*/mnt/media' "${DROPIN}"; then
  pass "drop-in uses RequiresMountsFor= for scratch + media paths"
else
  fail_test "drop-in must set RequiresMountsFor=/mnt/scratch-incomplete /mnt/scratch-temp /mnt/media"
fi

# Ignore comments that warn about the bad names; only unit directives count.
if grep -vE '^[[:space:]]*#' "${DROPIN}" | grep -qE 'mnt-scratch-incomplete\.mount|mnt-scratch-temp\.mount'; then
  fail_test "drop-in must not list unescaped mnt-scratch-*.mount unit names"
fi
pass "drop-in has no unescaped mnt-scratch-*.mount names"

if grep -vE '^[[:space:]]*#' "${DROPIN}" | grep -qE 'Requires=|After='; then
  fail_test "drop-in must not use hand-written Requires=/After= .mount unit names"
fi
pass "drop-in does not use hand-written Requires=/After= mount units"

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
set +e
(
  die "compose-swallowed-error"
) >"${tmp}/out" 2>"${tmp}/err"
rc=$?
set -e
[[ "${rc}" -eq 1 ]] || fail_test "die must exit 1 (got ${rc})"
grep -q "compose-swallowed-error" "${tmp}/err" || fail_test "die must write the error to stderr"
if grep -q "compose-swallowed-error" "${tmp}/out"; then
  fail_test "die must not put the fatal error on stdout (compose config >/dev/null would hide it)"
fi
pass "die writes the fatal error to stderr, not stdout"

printf '\nAll drop-in / die() regression checks passed.\n'
