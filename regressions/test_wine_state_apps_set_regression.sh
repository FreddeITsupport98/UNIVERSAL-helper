#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/target_resolver.sh"
TARGET_FILE="$(znh_regression_resolve_target_file "${REPO_ROOT}" "${1:-}")"

usage() {
    cat <<'EOF'
Usage: ./test_wine_state_apps_set_regression.sh [path/to/UNI-auto.sh]

Regression for the wine/proton per-app state list logic (the v126.24 class):
  - extracts the REAL znh_wine_state_apps_set + znh_proton_state_apps_set
    from UNI-auto.sh into a sandbox with stubbed state read/write
  - asserts: append new app; REPLACE on re-set (never duplicate-append —
    the fully-quoted-glob bug made the skip never fire); DROP on empty
    spec; per-appid collapse of a dirty duplicated input; the same for
    the proton setter
  - static lint: no fully-quoted glob case patterns ("${var}:*") may
    remain anywhere in UNI-auto.sh (the exact bug shape)
EOF
}

FAILURES=()

record_failure() {
    local msg="$1"
    FAILURES+=("${msg}")
}

print_fail_summary_and_exit() {
    if [ "${#FAILURES[@]}" -gt 0 ]; then
        echo "FAIL SUMMARY (${#FAILURES[@]})" >&2
        for f in "${FAILURES[@]}"; do
            echo " - ${f}" >&2
        done
        exit 1
    fi
}

require_contains() {
    local haystack="$1" needle="$2" label="$3"
    if ! printf '%s' "${haystack}" | grep -qF -- "${needle}"; then
        record_failure "${label}: expected [${needle}] in [${haystack}]"
    fi
}

require_not_contains() {
    local haystack="$1" needle="$2" label="$3"
    if printf '%s' "${haystack}" | grep -qF -- "${needle}"; then
        record_failure "${label}: did NOT expect [${needle}] in [${haystack}]"
    fi
}

SANDBOX="$(mktemp -d)"
trap 'rm -rf -- "${SANDBOX}"' EXIT

# --- extract the two setters verbatim from the target (name-anchored, so
# line shifts never matter) ---
extract_fn() {
    local fn="$1" out="$2"
    if ! sed -n "/^${fn}() {/,/^}/p" "${TARGET_FILE}" >"${out}"; then
        record_failure "extract: could not read ${fn} from the target"
        return 1
    fi
    if ! grep -q "^${fn}() {" "${out}" 2>/dev/null; then
        record_failure "extract: ${fn} not found in ${TARGET_FILE}"
        return 1
    fi
    return 0
}

extract_fn znh_wine_state_apps_set "${SANDBOX}/wine_set.sh" || true
extract_fn znh_proton_state_apps_set "${SANDBOX}/proton_set.sh" || true

# --- stub state layer + source the real setters ---
cat >"${SANDBOX}/stubs.sh" <<'EOF'
WINE_STATE=""
PROTON_STATE=""
znh_app_worlds_state_read() {
    case "$1" in
        wine) printf '%s' "${WINE_STATE}" ;;
        proton) printf '%s' "${PROTON_STATE}" ;;
    esac
}
znh_app_worlds_state_set() {
    case "$1" in
        wine) WINE_STATE="$3" ;;
        proton) PROTON_STATE="$3" ;;
    esac
}
EOF

# shellcheck disable=SC1090,SC1091
. "${SANDBOX}/stubs.sh"
# shellcheck disable=SC1090,SC1091
. "${SANDBOX}/wine_set.sh"
# shellcheck disable=SC1090,SC1091
. "${SANDBOX}/proton_set.sh"

# --- 1) append a new app ---
znh_wine_state_apps_set "app1" "/x/app1.exe"
require_contains "${WINE_STATE}" "app1:/x/app1.exe" "wine append"

# --- 2) append a second app ---
znh_wine_state_apps_set "app2" "/x/app2.exe"
require_contains "${WINE_STATE}" "app1:/x/app1.exe" "wine append keeps first"
require_contains "${WINE_STATE}" "app2:/x/app2.exe" "wine append adds second"

# --- 3) REPLACE on re-set (the v126.24 core: the old fully-quoted glob
# made the skip never fire, so this APPENDED a duplicate instead) ---
znh_wine_state_apps_set "app1" "/x/app1-NEW.exe"
require_contains "${WINE_STATE}" "app1:/x/app1-NEW.exe" "wine re-set records the new path"
require_not_contains "${WINE_STATE}" "app1:/x/app1.exe" "wine re-set drops the old path"
if [ "$(printf '%s' "${WINE_STATE}" | tr ';' '\n' | grep -c '^app1:')" != "1" ]; then
    record_failure "wine re-set: app1 must appear exactly once (got [${WINE_STATE}])"
fi

# --- 4) DROP on empty spec ---
znh_wine_state_apps_set "app1" ""
require_not_contains "${WINE_STATE}" "app1:" "wine drop removes the entry"
require_contains "${WINE_STATE}" "app2:/x/app2.exe" "wine drop keeps the other app"

# --- 5) collapse a dirty duplicated input (the debug-era tripling class) ---
WINE_STATE="dup:1;dup:2;other:3"
znh_wine_state_apps_set "dup" "9"
if [ "$(printf '%s' "${WINE_STATE}" | tr ';' '\n' | grep -c '^dup:')" != "1" ]; then
    record_failure "wine collapse: dup must appear exactly once (got [${WINE_STATE}])"
fi
require_contains "${WINE_STATE}" "dup:9" "wine collapse keeps the new spec"
require_contains "${WINE_STATE}" "other:3" "wine collapse keeps other apps"

# --- 6) the proton setter: same append/replace/drop contract ---
znh_proton_state_apps_set "p1" "/y/p1.exe"
require_contains "${PROTON_STATE}" "p1:/y/p1.exe" "proton append"
znh_proton_state_apps_set "p1" "/y/p1-NEW.exe"
require_contains "${PROTON_STATE}" "p1:/y/p1-NEW.exe" "proton re-set records the new path"
if [ "$(printf '%s' "${PROTON_STATE}" | tr ';' '\n' | grep -c '^p1:')" != "1" ]; then
    record_failure "proton re-set: p1 must appear exactly once (got [${PROTON_STATE}])"
fi
znh_proton_state_apps_set "p1" ""
require_not_contains "${PROTON_STATE}" "p1:" "proton drop removes the entry"

# --- 7) static lint: no fully-quoted glob case pattern may remain ---
BAD_PATTERNS="$(grep -n 'case "${[A-Za-z_]*}" in "${[A-Za-z_]*}:\*")' "${TARGET_FILE}" 2>/dev/null || true)"
if [ -n "${BAD_PATTERNS}" ]; then
    record_failure "static lint: fully-quoted glob case pattern(s) remain: ${BAD_PATTERNS}"
fi

print_fail_summary_and_exit
echo "PASS: wine/proton state set logic (append/replace/drop/collapse + lint)"
exit 0
