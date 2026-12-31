#!/usr/bin/env bash
# v126.64 regression guard: the flatpak MENU-ICON auto-restore trigger.
#
# Drives the EXTRACTED znh_app_worlds_menu_cache_restore through the fixture
# hooks (ZNH_MENU_RESTORE_MAPS / _EXPORT_DIRS / _MAPPED_MTIME / _NO_RESTART)
# with PATH shims for getent + kbuildsycoca6, covering the full matrix:
#   1. fresh disk + stale served + old inode -> NO rebuild (a sweep already
#      rebuilt the disk cache — the coordination guarantee), restart decision
#   2. equivalent content (served >= exports) -> silent no-op
#   3. no flatpak exports -> no-op
#   4. no sycoca mapped -> no-op (non-KDE-session shape)
#   5. shell maps the CURRENT fresh inode -> NO rebuild, NO restart
#   6. disk cache stale -> rebuild runs; a rebuild that fails to refresh the
#      disk NEVER restarts (never restart into stale content)
#   7. rate limit fresh -> NO restart; expired -> restart decision again
#   8. non-root without the hook -> the honest needs-root hint
#   + the ZNH_MENU_ICONS_RESTORED Outcome flag is asserted both ways.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/target_resolver.sh"
TARGET_FILE="$(znh_regression_resolve_target_file "${REPO_ROOT}" "${1:-}")"

FAILURES=()
record_failure() {
    FAILURES+=("${1}")
}

if [ ! -f "${TARGET_FILE}" ]; then
    echo "FAIL SUMMARY (1)" >&2
    echo " - Target file not found: ${TARGET_FILE}" >&2
    exit 1
fi

# --- extract the function under test ---
FN_TMP="$(mktemp /tmp/znh_mcr_fn.XXXXXX)"
sed -n '/^znh_app_worlds_menu_cache_restore() {/,/^}$/p' "${TARGET_FILE}" > "${FN_TMP}" 2>/dev/null || true
if ! grep -q 'menu-cache-restore.state' "${FN_TMP}" 2>/dev/null; then
    echo "FAIL SUMMARY (1)" >&2
    echo " - Could not extract znh_app_worlds_menu_cache_restore from ${TARGET_FILE}" >&2
    rm -f "${FN_TMP}" 2>/dev/null || true
    exit 1
fi

# --- the fixture world ---
TMP="$(mktemp -d /tmp/znh_mcr.XXXXXX)"
STATE="${TMP}/state"
EXPORT="${TMP}/exports/applications"
CACHE="${TMP}/cache/ksycoca6_sv_FIXTURE"
SHIM="${TMP}/bin"
RECORD="${TMP}/record"
mkdir -p "${STATE}" "${EXPORT}" "${TMP}/cache" "${SHIM}"
printf 'fixture-sycoca\n' > "${CACHE}"

# getent shim: the fake desktop user resolves to a fake home
printf '#!/usr/bin/env bash\nif [ "$1" = passwd ] && [ "$2" = fbtest ]; then echo "fbtest:x:54321:54321::%s:/bin/bash"; fi\n' "${TMP}/home" > "${SHIM}/getent"
chmod +x "${SHIM}/getent"
# kbuildsycoca6 shim: exists for the command -v probe, does nothing
printf '#!/usr/bin/env bash\nexit 0\n' > "${SHIM}/kbuildsycoca6"
chmod +x "${SHIM}/kbuildsycoca6"

# one flatpak export .desktop, mtime 200 (epoch-anchored, deterministic)
printf '[Desktop Entry]\nType=Application\nName=Fixture Flatpak\n' > "${EXPORT}/io.fixture.App.desktop"
touch -d @200 "${EXPORT}/io.fixture.App.desktop"

write_maps() {
    # $1 = the inode the "shell" maps for the cache path.
    # REAL /proc/<pid>/maps lines are SIX fields: addr perms offset dev
    # inode pathname (verified live against plasmashell's maps).
    printf '7f0000000000-7f0000010000 r--p 00000000 fd:01 %s %s\n' "$1" "${CACHE}" > "${TMP}/maps"
}

run_case() {
    # runs one pass of the extracted function against the fixture world.
    # env knobs via globals: MCR_MTIME (override), MCR_NORESTART (0/1),
    # MCR_STAMP (seconds-ago written into the rate-limit state, empty = none).
    : > "${RECORD}" 2>/dev/null || true
    if [ -n "${MCR_STAMP:-}" ]; then
        printf '%s' "$(( $(date +%s) - MCR_STAMP ))" > "${STATE}/menu-cache-restore.state"
    else
        rm -f "${STATE}/menu-cache-restore.state" 2>/dev/null || true
    fi
    (
        export PATH="${SHIM}:/usr/bin:/bin"
        export ZNH_APP_WORLDS_STATE_DIR="${STATE}"
        export ZNH_MENU_RESTORE_MAPS="${TMP}/maps"
        export ZNH_MENU_RESTORE_EXPORT_DIRS="${EXPORT}"
        [ -n "${MCR_MTIME:-}" ] && export ZNH_MENU_RESTORE_MAPPED_MTIME="${MCR_MTIME}"
        if [ "${MCR_NORESTART:-1}" = "1" ]; then
            export ZNH_MENU_RESTORE_NO_RESTART=1
        else
            unset ZNH_MENU_RESTORE_NO_RESTART
        fi
        # stubs (the repo harness pattern: dynamic dispatch picks these up)
        znh_app_worlds_fixture_mode() { return 1; }
        znh_app_worlds_desktop_user() { printf 'fbtest|54321'; }
        znh_app_worlds_menu_refresh() { echo "REBUILD-CALLED" >> "${RECORD}"; }
        log_info() { echo "INFO: $*" >> "${RECORD}"; }
        log_warn() { echo "WARN: $*" >> "${RECORD}"; }
        znh_notify_desktop() { echo "NOTIFY: $*" >> "${RECORD}"; }
        # shellcheck disable=SC1090
        source "${FN_TMP}"
        znh_app_worlds_menu_cache_restore
        echo "RESTORED-FLAG=${ZNH_MENU_ICONS_RESTORED:-unset}" >> "${RECORD}"
    )
}

expect_in()  { grep -qF -- "$2" "${RECORD}" 2>/dev/null || record_failure "$1 (missing: $2)"; }
expect_out() { ! grep -qF -- "$2" "${RECORD}" 2>/dev/null || record_failure "$1 (must be absent: $2)"; }

REAL_INODE="$(stat -c %i "${CACHE}" 2>/dev/null || echo 1)"

# --- 1) COORDINATION (the main restore case): the disk cache is FRESH
#        (an icon-heal sweep just rebuilt it, mtime 300) but the shell
#        SERVES an old inode (mtime 100) predating the export (200) ->
#        NO double rebuild, restart decision fires ---
MCR_MTIME=100; MCR_NORESTART=1; MCR_STAMP=""
touch -d @300 "${CACHE}"
write_maps 99999
run_case
expect_in  "1 coordination: restore log" "restoring the icons"
expect_in  "1 coordination: disk-fresh skip" "no rebuild needed; ensuring the shell serves it"
expect_out "1 coordination: NO rebuild (the sweep already did it)" "REBUILD-CALLED"
expect_in  "1 coordination: would-restart decision" "WOULD restart plasma-plasmashell.service"
expect_in  "1 coordination: Outcome flag set" "RESTORED-FLAG=1"

# --- 2) EQUIVALENT CONTENT: served mtime (300) >= export (200) -> silent
#        no-op (the never-fire-wrongly guarantee) ---
MCR_MTIME=300; MCR_NORESTART=1; MCR_STAMP=""
write_maps 99999
run_case
expect_out "2 equivalent: no rebuild" "REBUILD-CALLED"
expect_out "2 equivalent: no restore log" "restoring the icons"
expect_in  "2 equivalent: Outcome flag clear" "RESTORED-FLAG=0"

# --- 3) NO EXPORTS -> nothing to restore ---
MCR_MTIME=100; MCR_NORESTART=1; MCR_STAMP=""
mv "${EXPORT}/io.fixture.App.desktop" "${TMP}/stashed.desktop" 2>/dev/null || true
write_maps 99999
run_case
expect_out "3 no-exports: no rebuild" "REBUILD-CALLED"
mv "${TMP}/stashed.desktop" "${EXPORT}/io.fixture.App.desktop" 2>/dev/null || true
touch -d @200 "${EXPORT}/io.fixture.App.desktop"

# --- 4) NO SYSCOCA MAPPED (a non-KDE-session shape) -> no-op ---
MCR_MTIME=100; MCR_NORESTART=1; MCR_STAMP=""
printf '7f0000000000-7f0000010000 r--p 00000000 fd:01 1 /usr/lib/fixture.so\n' > "${TMP}/maps"
run_case
expect_out "4 no-mapped-cache: no rebuild" "REBUILD-CALLED"

# --- 5) DBUS NOTIFY WORKED: the shell maps the CURRENT disk inode and the
#        disk file is fresh -> no rebuild, no restart ---
MCR_MTIME=100; MCR_NORESTART=1; MCR_STAMP=""
touch -d @300 "${CACHE}"
write_maps "${REAL_INODE}"
run_case
expect_in  "5 notify-worked: no-restart log" "already serves the fresh cache"
expect_out "5 notify-worked: no rebuild" "REBUILD-CALLED"
expect_out "5 notify-worked: no restart decision" "WOULD restart"

# --- 6) DISK STALE (mtime 50 < export 200): the rebuild RUNS; the stub
#        rebuild does not refresh the disk -> the honest no-restart path
#        (a failed rebuild NEVER restarts the shell) — both with the
#        current inode mapped and with an old one ---
MCR_MTIME=50; MCR_NORESTART=1; MCR_STAMP=""
touch -d @50 "${CACHE}"
write_maps "${REAL_INODE}"
run_case
expect_in  "6 stale-disk: rebuild ran" "REBUILD-CALLED"
expect_in  "6 stale-disk: honest log" "rebuild did not refresh"
expect_out "6 stale-disk: no restart decision" "WOULD restart"
write_maps 99999
run_case
expect_in  "6b stale-disk old-inode: rebuild ran" "REBUILD-CALLED"
expect_in  "6b stale-disk old-inode: honest log" "rebuild did not refresh"
expect_out "6b stale-disk old-inode: no restart decision" "WOULD restart"
touch -d @300 "${CACHE}"

# --- 7) RATE LIMIT: fresh stamp (10s ago) blocks; expired (7200s) allows ---
MCR_MTIME=100; MCR_NORESTART=1; MCR_STAMP=10
write_maps 99999
run_case
expect_in  "7 rate-limit blocks: the log" "rate-limited"
expect_out "7 rate-limit blocks: no restart decision" "WOULD restart"
MCR_STAMP=7200
run_case
expect_in  "7 rate-limit expired: would restart" "WOULD restart plasma-plasmashell.service"

# --- 8) NON-ROOT without the no-restart hook: the honest needs-root hint ---
MCR_MTIME=100; MCR_NORESTART=0; MCR_STAMP=""
write_maps 99999
run_case
expect_in  "8 non-root: needs-root hint" "needs root"
expect_out "8 non-root: no restart decision" "WOULD restart"

# --- 9) SYMLINK EXPORT (the live-caught v126.65 bug): flatpak exports are
#         SYMLINKS into the per-app tree — the scan must follow to the
#         TARGET's mtime. Discriminator: served mtime 250 sits BETWEEN the
#         link-based newest (200) and the target-based newest (400) — with
#         the fix the trigger fires; with link-mtimes it would no-op. ---
MCR_MTIME=250; MCR_NORESTART=1; MCR_STAMP=""
touch -d @500 "${CACHE}"
printf '[Desktop Entry]\nType=Application\nName=Fixture Target\n' > "${TMP}/target.desktop"
ln -s "${TMP}/target.desktop" "${EXPORT}/io.fixture.Link.desktop"
touch -d @400 "${TMP}/target.desktop"
touch -h -d @100 "${EXPORT}/io.fixture.Link.desktop"
write_maps 99999
run_case
expect_in  "9 symlink: trigger follows the TARGET" "restoring the icons"
expect_in  "9 symlink: would-restart decision" "WOULD restart plasma-plasmashell.service"
expect_out "9 symlink: no rebuild (disk fresh)" "REBUILD-CALLED"

# --- cleanup ---
rm -rf -- "${TMP}" 2>/dev/null || true
rm -f -- "${FN_TMP}" 2>/dev/null || true

if [ "${#FAILURES[@]}" -gt 0 ]; then
    echo "FAIL SUMMARY (${#FAILURES[@]})" >&2
    for f in "${FAILURES[@]}"; do
        echo " - ${f}" >&2
    done
    exit 1
fi

echo "PASS: menu-cache auto-restore (flatpak icon) trigger-matrix regression checks passed"
