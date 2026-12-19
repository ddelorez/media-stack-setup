#!/usr/bin/env bash
# Recyclarr v9 template + host self-heal (ensure_recyclarr_config).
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

TEMPLATE="${ROOT}/templates/recyclarr/recyclarr.yml"
[[ -f "${TEMPLATE}" ]] || fail_test "missing ${TEMPLATE}"

# --- template: YAML parse (!secret) and Recyclarr 9.0.0 shape ---------------
python3 - "${TEMPLATE}" <<'PY' || fail_test "recyclarr.yml failed YAML parse or Recyclarr v9 shape checks"
import sys
from pathlib import Path

import yaml

path = Path(sys.argv[1])
text = path.read_text()

forbidden = (
    "replace_existing_custom_formats",
    "sonarr-quality-definition-series",
)
for token in forbidden:
    if token in text:
        raise SystemExit(f"template must not contain {token!r}")

if "include:" in text:
    raise SystemExit("template must not contain include:")


class Loader(yaml.SafeLoader):
    pass


def _secret(loader, node):
    return loader.construct_scalar(node)


Loader.add_constructor("!secret", _secret)
data = yaml.load(text, Loader=Loader)
if not isinstance(data, dict):
    raise SystemExit("parsed YAML was not a mapping")

tv = data["sonarr"]["tv"]
ids = {p["trash_id"] for p in tv["quality_profiles"]}
want = {
    "d1498e7d189fbe6c7110ceaabb7473e6",
    "72dae194fc92bf828f32cde7744e51a1",
}
if ids != want:
    raise SystemExit(f"sonarr.tv trash_ids {ids} != {want}")
if tv.get("quality_definition", {}).get("type") != "series":
    raise SystemExit("sonarr.tv.quality_definition.type must be series")
PY
pass "recyclarr.yml parses as YAML with !secret and has v9 Sonarr trash_ids"

grep -qE 'sonarr-v4-' "${TEMPLATE}" && fail_test "template still mentions sonarr-v4 include templates"
pass "template comment no longer references sonarr-v4 include templates"

# --- self-heal: legacy recyclarr.yml is backed up and replaced ---------------
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
CONFIG_ROOT="${tmp}/config"
mkdir -p "${CONFIG_ROOT}/recyclarr"
cat >"${CONFIG_ROOT}/recyclarr/recyclarr.yml" <<'EOF'
sonarr:
  tv:
    replace_existing_custom_formats: true
    include:
      - template: sonarr-quality-definition-series
EOF
PUID="$(id -u)"
PGID="$(id -g)"
DRY_RUN=0
ensure_recyclarr_config

[[ -f "${CONFIG_ROOT}/recyclarr/recyclarr.yml.bak" ]] || \
  fail_test "legacy recyclarr.yml was not backed up to recyclarr.yml.bak"
grep -q 'sonarr-quality-definition-series' "${CONFIG_ROOT}/recyclarr/recyclarr.yml.bak" || \
  fail_test "backup must keep the legacy include template name"
if grep -qE 'sonarr-quality-definition-series|replace_existing_custom_formats' \
  "${CONFIG_ROOT}/recyclarr/recyclarr.yml"; then
  fail_test "self-heal left a legacy recyclarr.yml in place"
fi
grep -q 'd1498e7d189fbe6c7110ceaabb7473e6' "${CONFIG_ROOT}/recyclarr/recyclarr.yml" || \
  fail_test "self-heal must install the v9 template (WEB-2160p trash_id)"
cmp -s "${ROOT}/templates/recyclarr/recyclarr.yml" "${CONFIG_ROOT}/recyclarr/recyclarr.yml" || \
  fail_test "self-heal must copy templates/recyclarr/recyclarr.yml in place"
pass "legacy recyclarr.yml is backed up and replaced on re-run"

# A current v9 file must not be overwritten.
mkdir -p "${tmp}/fresh/recyclarr"
CONFIG_ROOT="${tmp}/fresh"
cp "${TEMPLATE}" "${CONFIG_ROOT}/recyclarr/recyclarr.yml"
printf 'marker-must-remain\n' >>"${CONFIG_ROOT}/recyclarr/recyclarr.yml"
ensure_recyclarr_config
grep -q 'marker-must-remain' "${CONFIG_ROOT}/recyclarr/recyclarr.yml" || \
  fail_test "current recyclarr.yml must not be replaced"
[[ ! -f "${CONFIG_ROOT}/recyclarr/recyclarr.yml.bak" ]] || \
  fail_test "current recyclarr.yml must not create a backup"
pass "current recyclarr.yml is left in place"

printf '\nAll phase_containers Recyclarr regression checks passed.\n'
