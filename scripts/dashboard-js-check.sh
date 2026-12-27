#!/usr/bin/env bash
# dashboard-js-check.sh — node-based syntax gate for the generated WebUI.
#
# WHY THIS EXISTS (v122.64): the whole dashboard HTML+JS is embedded inside
# UNI-auto.sh in an UNQUOTED heredoc (write_atomic ... <<EOF), because the
# bash side intentionally expands a handful of ${VAR} template variables into
# the HTML. The price: bash ALSO executes `backticks` and $(...) inside the
# JS. v122.62/v122.63 introduced markdown-style `danger` / `needs_confirm`
# backticks inside JS comments — bash executed them as commands ("danger:
# command not found") and silently emptied them into the generated file.
# A raw $ or a stray backtick in CODE (not comments) corrupts the generated
# JS so every browser button dies ("missing ) after argument list").
#
# WHAT IT DOES: extracts every inline <script> block from one or more
# generated dashboard HTML files and syntax-checks each block with
# `node --check` (the repo rule: JS validity is checked with node, never
# assumed). Any node error is mapped back to the HTML line number so the
# failing line can be found in the file AND in the UNI-auto.sh heredoc
# (heredoc source line = html line + 14577 for the v122.x layout).
#
# Usage:
#   scripts/dashboard-js-check.sh <file.html> [<file2.html> ...]
#   scripts/dashboard-js-check.sh                # auto-finds the usual copies
#
# Env overrides: DASHJS_NODE (default: node), DASHJS_TMPDIR (default: mktemp).
# Exit: 0 = every inline script block parses clean; 1 = any failure, with a
# final "FAIL SUMMARY (N)" block listing each failed check (the repo rule).

set -u

NODE_BIN="${DASHJS_NODE:-node}"
FAILED=0
FAIL_NAMES=""

_log()  { printf '%s\n' "$*"; }
_fail() { FAILED=$((FAILED + 1)); FAIL_NAMES="${FAIL_NAMES}${1}|"; }

if ! command -v "${NODE_BIN}" >/dev/null 2>&1; then
    _log "ERROR: node not found (${NODE_BIN}) — install it first (dnf install nodejs or nvm)."
    exit 1
fi

TMPD="$(mktemp -d "${DASHJS_TMPDIR:-/tmp}/dashjs-check.XXXXXX")" || exit 1
trap 'rm -rf "${TMPD}"' EXIT INT TERM

# Extract the inline script blocks of one HTML file with python3 (repo
# standard for parsing), then node --check each block.
check_file() {
    local html="$1"
    local base idx tsv blockno htmlline tmpfile nlines errout errline mapped

    [ -r "${html}" ] || { _log "SKIP (unreadable): ${html}"; _fail "read:${html}"; return; }
    base="$(basename "${html}")"
    idx="$(printf '%s' "${html}" | tr '/' '_')"

    tsv="$(python3 - "${html}" "${TMPD}" <<'PYEOF'
import re, sys, os
path, outdir = sys.argv[1], sys.argv[2]
try:
    html = open(path, encoding="utf-8", errors="replace").read()
except Exception as e:
    print("READERR\t%s" % e); sys.exit(0)
def line_of(i):
    return html.count("\n", 0, i) + 1
n = 0
for m in re.finditer(r"<script\b([^>]*)>", html):
    attrs = m.group(1) or ""
    if re.search(r"\bsrc\s*=", attrs):
        continue  # external script: nothing inline to check
    start = m.end()
    close = html.find("</script>", start)
    if close < 0:
        continue
    code = html[start:close]
    if not code.strip():
        continue
    n += 1
    out = os.path.join(outdir, "block-%03d.js" % n)
    with open(out, "w", encoding="utf-8") as f:
        f.write(code)
    print("BLOCK\t%d\t%d\t%s\t%d" % (n, line_of(start), out, code.count("\n") + 1))
if n == 0:
    print("NO_BLOCKS")
PYEOF
)" || { _log "ERROR: python extractor failed for ${html}"; _fail "extract:${base}"; return; }

    if printf '%s' "${tsv}" | grep -q '^READERR'; then
        _log "READERR ${html}: $(printf '%s' "${tsv}" | head -1 | cut -f2-)"
        _fail "read:${base}"; return
    fi
    if printf '%s' "${tsv}" | grep -q '^NO_BLOCKS'; then
        _log "NO inline <script> blocks found in ${base} — nothing to check (is this a generated dashboard?)."
        _fail "noblocks:${base}"; return
    fi

    # Process substitution (not a pipe) keeps this loop in the CURRENT shell
    # so failures are counted; per-block verdicts also land in results.txt so
    # the count survives regardless (v122.64 fix: the old pipe ran the loop in
    # a subshell and the exit code always said PASS).
    local _res="${TMPD}/results.txt"
    : > "${_res}"
    while IFS="$(printf '\t')" read -r _tag blockno htmlline tmpfile nlines; do
        errout="$("${NODE_BIN}" --check "${tmpfile}" 2>&1)"
        if [ -n "${errout}" ]; then
            errline="$(printf '%s\n' "${errout}" | sed -n 's/^.*block-[0-9]*\.js:\([0-9]*\).*$/\1/p' | head -1)"
            mapped="${htmlline}"
            [ -n "${errline}" ] && mapped=$(( htmlline + errline - 1 ))
            _log "FAIL  ${base} script block #${blockno} (html line ~${mapped}):"
            printf '%s\n' "${errout}" | head -6 | sed 's/^/      /'
            _log "      (find the source: grep the shown line text in UNI-auto.sh — the heredoc offset varies per region)"
            printf 'FAIL\t%s\tblock#%s\thtml-line~%s\n' "${base}" "${blockno}" "${mapped}" >> "${_res}"
        else
            _log "PASS  ${base} script block #${blockno} (html line ${htmlline}, ${nlines} lines)"
            printf 'PASS\t%s\tblock#%s\n' "${base}" "${blockno}" >> "${_res}"
        fi
    done < <(printf '%s\n' "${tsv}" | grep '^BLOCK')

    local _nf
    _nf="$(grep -c '^FAIL' "${_res}" 2>/dev/null || true)"
    if [ "${_nf:-0}" -gt 0 ]; then
        _fail "blocks:${base}"
    fi
}

_log "== dashboard-js-check: node $("${NODE_BIN}" --version 2>/dev/null || echo '?') =="

if [ "$#" -gt 0 ]; then
    for f in "$@"; do
        check_file "${f}"
    done
else
    # Auto-find the usual generated copies (root served copy + user copy).
    FOUND=0
    for c in "/var/log/zypper-auto/status.html" \
             "/var/lib/zypper-auto/dashboard/status.html" \
             "${HOME}/.local/share/zypper-notify/status.html"; do
        if [ -r "${c}" ]; then
            check_file "${c}"; FOUND=1
        fi
    done
    if [ "${FOUND}" -eq 0 ]; then
        _log "No generated status.html found (pass a file argument, or run --dashboard first)."
        exit 1
    fi
fi

if [ "${FAILED}" -gt 0 ]; then
    _log ""
    _log "FAIL SUMMARY (${FAILED})"
    printf '%s' "${FAIL_NAMES}" | tr '|' '\n' | grep -v '^$' | sed 's/^/  - /'
    exit 1
fi
_log ""
_log "ALL SCRIPT BLOCKS PASS"
exit 0
