#!/usr/bin/env bash
# Non-interactive smoke tests for scratch disk selection.
# Exercises select_disk / scratch_require_distinct_disks without real SATA devices.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091
source "${ROOT}/setup.sh"

fail_test() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

pass() {
  printf 'ok: %s\n' "$*"
}

# --- static audit: UI functions must not be captured by $(...) ---------------
# Value-only helpers (PHASE_BLURB, next_phase_command, host_ip, xml_api_key, …)
# are allowed. These names print prompts or status lines.
ui_in_subst="$(
  grep -nE '\$\((select_disk|ensure_nfs_fstab|info|warn|ok|fail|header|phase_intro|phase_pass|phase_fail|die|confirm_continue|read_value|read_secret|mount_fstab_target|prepare_scratch_disk|offer_next)[[:space:]"]' \
    "${ROOT}/setup.sh" "${ROOT}/scripts/lib.sh" "${ROOT}/scripts/wire.sh" || true
)"
if [[ -n "${ui_in_subst}" ]]; then
  printf '%s\n' "${ui_in_subst}" >&2
  fail_test "UI function invoked inside \$(...) — stdout would be captured"
fi
if grep -qE '\$\(select_disk' "${ROOT}/setup.sh"; then
  fail_test "select_disk is still called via command substitution"
fi
if grep -qE '\$\(ensure_nfs_fstab' "${ROOT}/setup.sh"; then
  fail_test "ensure_nfs_fstab is still called via command substitution"
fi
pass "no UI helpers inside \$(...) in setup.sh / lib.sh / wire.sh"

# --- two distinct paths ------------------------------------------------------
scratch_require_distinct_disks "/dev/null" "/dev/zero"
pass "distinct /dev/null and /dev/zero accepted"

# --- same path / same canonical target --------------------------------------
if (scratch_require_distinct_disks "/dev/null" "/dev/null") >/dev/null 2>&1; then
  fail_test "identical paths should be rejected"
fi
pass "identical paths rejected"

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
ln -s /dev/null "${tmp}/a"
ln -s /dev/null "${tmp}/b"
if (scratch_require_distinct_disks "${tmp}/a" "${tmp}/b") >/dev/null 2>&1; then
  fail_test "two names for the same device should be rejected"
fi
pass "symlink pair resolving to the same device rejected"

# --- captured UI / empty paths (the original regression) ---------------------
if (scratch_require_distinct_disks $'Pick a disk\n/dev/sda' $'Pick a disk\n/dev/sdb') >/dev/null 2>&1; then
  fail_test "multiline captured UI must not compare as empty==empty"
fi
pass "multiline captured stdout rejected"

if (scratch_require_distinct_disks "" "") >/dev/null 2>&1; then
  fail_test "empty paths should be rejected"
fi
pass "empty paths rejected"

# --- select_disk writes the path to the output var, not stdout ---------------
SELECT_ANSWERS=("/dev/null" "/dev/zero")
read_value() {
  local _prompt="$1"
  local var="$2"
  local next="${SELECT_ANSWERS[0]:-}"
  SELECT_ANSWERS=("${SELECT_ANSWERS[@]:1}")
  printf -v "${var}" '%s' "${next}"
}

picked=""
stdout_log="${tmp}/select_disk.stdout"
select_disk "SABnzbd incomplete (disk 1)" picked >"${stdout_log}" 2>/dev/null
captured="$(cat "${stdout_log}")"
[[ -z "${captured}" ]] || fail_test "select_disk stdout must be empty (got: ${captured@Q})"
[[ "${picked}" == "/dev/null" ]] || fail_test "expected /dev/null in output var, got ${picked@Q}"
pass "select_disk output var is the path; stdout is empty"

picked2=""
select_disk "FileFlows temp + Plex transcode (disk 2)" picked2 >/dev/null 2>&1
[[ "${picked2}" == "/dev/zero" ]] || fail_test "expected /dev/zero, got ${picked2@Q}"
scratch_require_distinct_disks "${picked}" "${picked2}"
pass "phase_scratch-style two-disk selection with distinct paths"

printf '\nAll select_disk / scratch disk-selection smoke tests passed.\n'
