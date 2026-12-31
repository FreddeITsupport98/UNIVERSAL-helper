#!/usr/bin/env bash
# regressions/test_resource_guard_regression.sh — v126.59
# The RESOURCE GUARD harness (the user's plan: "do harness test to see it
# works and improve the guard"): drives the ACTUAL guard functions from
# UNI-auto.sh offline through the fixture hooks (ZNH_RESGUARD_MEMINFO /
# _DRM_DIR / _WIN_CGROUP / _WD_CGROUP + a flat state file + PATH-shimmed
# podman/waydoid), asserting every decision rule:
#   - host RAM >= threshold + contributor >= floor -> STOP that VM
#   - below threshold -> quiet no-op
#   - small VM under pressure -> never blamed (the floor)
#   - RUNAWAY (a VM alone >= threshold% of host RAM) -> STOP even when
#     MemAvailable still looks fine
#   - VRAM >= threshold with waydroid running -> STOP android
#   - marker fresh/stale semantics (the heal bypass) + recovery clears it
#   - a real (non-dry) action: the stop function runs the shimmed command
#     + writes the marker + notifies
#   - the host suitability verdicts (windows/android) + the meminfo parser
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MAIN="${REPO_ROOT}/UNI-auto.sh"
TMP="$(mktemp -d /tmp/znh-rg-test.XXXXXX)"
trap 'rm -rf -- "${TMP}"' EXIT

PASS=0
FAIL=0
FAILED_NAMES=()

ok()   { PASS=$((PASS + 1)); }
fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  [FAIL] $1"; }
check() { # check <name> <expected> <actual>
    if [ "$2" = "$3" ]; then ok; else fail "$1 (expected [$2] got [$3])"; fi
}

mkdir -p "${TMP}/bin" "${TMP}/drm/card0/device" "${TMP}/win-cg" "${TMP}/wd-cg"

# ---- PATH shims: record every podman/waydroid invocation ----
cat >"${TMP}/bin/waydroid" <<EOF
#!/usr/bin/env bash
echo "waydroid \$*" >>"${TMP}/cmds.log"
exit 0
EOF
cat >"${TMP}/bin/podman" <<EOF
#!/usr/bin/env bash
echo "podman \$*" >>"${TMP}/cmds.log"
exit 0
EOF
chmod +x "${TMP}/bin/waydoid" "${TMP}/bin/podman" 2>/dev/null || true
chmod +x "${TMP}/bin/waydroid" "${TMP}/bin/podman"
: >"${TMP}/cmds.log"

# ---- the flat state file + the state stubs ----
STATE="${TMP}/state.txt"
: >"${STATE}"
znh_app_worlds_state_read() { grep -m1 "^$1.$2=" "${STATE}" 2>/dev/null | cut -d= -f2-; }
znh_app_worlds_state_set() { sed -i "/^$1.$2=/d" "${STATE}" 2>/dev/null; printf '%s.%s=%s\n' "$1" "$2" "$3" >>"${STATE}"; }

# ---- stubs for everything the guard functions call ----
znh_app_worlds_fixture_mode() { return 1; }
znh_app_worlds_user_cmd() { return 0; }
znh_notify_desktop() { echo "notify: $1" >>"${TMP}/notify.log"; }
update_status() { echo "status: $1" >>"${TMP}/status.log"; }
log_info()    { :; }
log_warn()    { echo "warn: $*" >>"${TMP}/warn.log"; }
log_success() { :; }
log_error()   { echo "error: $*" >>"${TMP}/warn.log"; }
execute_guarded() { shift; "$@"; }

# ---- the module-level threshold defaults (the functions reference
# them; they are env-overridable by design — the harness sets them
# exactly as the module would)
export ZNH_RESGUARD_THRESHOLD_PCT="90"
export ZNH_RESGUARD_FLOOR_PCT="20"
export ZNH_RESGUARD_COOLDOWN_S="1800"

# ---- extract the ACTUAL guard functions from the main script ----
EXTRACT="${TMP}/guard.sh"
: >"${EXTRACT}"
for fn in znh_resguard_host_mem znh_resguard_vram_pct znh_resguard_cgroup_mem_mb \
          znh_resguard_winpodx_mem_mb znh_resguard_waydroid_mem_mb \
          znh_resguard_marker_fresh znh_resguard_stop_winpodx znh_resguard_stop_waydroid \
          znh_resguard_run znh_windows_suitability znh_android_suitability \
          znh_windows_autosize znh_windows_alloc_bounds; do
    sed -n "/^${fn}() {/,/^}/p" "${MAIN}" >>"${EXTRACT}" || true
    printf '\n' >>"${EXTRACT}"
done
# shellcheck disable=SC1090
. "${EXTRACT}" || { echo "FATAL: could not source the extracted guard functions"; exit 1; }

# ---- fixtures: a 16 GB host ----
# kB values: total 16777216 kB = 16384 MB.
meminfo() { # meminfo [total_kB] <avail_kB> — one arg = the 16 GB
    # fixture with the given available; two args = a custom-total host
    # (the suitability tests need small-host fixtures).
    if [ "$#" -ge 2 ]; then
        printf 'MemTotal:       %s kB\nMemFree:         1234567 kB\nMemAvailable:    %s kB\n' "$1" "$2" >"${TMP}/meminfo"
    else
        printf 'MemTotal:       16777216 kB\nMemFree:         1234567 kB\nMemAvailable:    %s kB\n' "$1" >"${TMP}/meminfo"
    fi
}
# healthy ~0% used / 95% used / 85% used / 98% used
meminfo 16000000   # ~5%
meminfo_p95()  { meminfo 838861; }    # ~95%
meminfo_p85()  { meminfo 2516583; }   # ~85%
meminfo_p98()  { meminfo 335544; }    # ~98%

# cgroup memory.current fixtures (BYTES)
cg_set() { printf '%s' "$2" >"$1/memory.current"; }
# waydroid 6 GB = 6442450944 (37.5% of 16 GB — above the 20% floor)
cg_set "${TMP}/wd-cg" 6442450944
# winpodx 3 GB
cg_set "${TMP}/win-cg" 3221225472

export ZNH_RESGUARD_MEMINFO="${TMP}/meminfo"
export ZNH_RESGUARD_WD_CGROUP="${TMP}/wd-cg"
export ZNH_RESGUARD_WIN_CGROUP="${TMP}/win-cg"
export ZNH_RESGUARD_DRM_DIR="${TMP}/drm"
export PATH="${TMP}/bin:${PATH}"
# v126.62: the guard writes its warning stamp directly (not through the
# stubbed state functions) — point the state dir at a fixture so the
# harness sees the rate limiting.
export ZNH_APP_WORLDS_STATE_DIR="${TMP}/rgstate"
mkdir -p "${TMP}/rgstate"

# ================= 1. the meminfo parser =================
meminfo 838861
out="$(znh_resguard_host_mem)"
# 838861 kB / 1024 = 819 MB (integer division); used = 100 - 838861*100/16777216 = 95
check "host_mem exact" "95|819|16384" "${out}"
printf 'garbage\n' >"${TMP}/meminfo"
check "host_mem garbage" "0|0|0" "$(znh_resguard_host_mem)"
meminfo 838861

# ================= 2. quiet when healthy =================
meminfo 16000000
out="$(ZNH_RESGUARD_DRY=1 znh_resguard_run)"
check "healthy: quiet no-op" "" "${out}"

# ================= 3. below threshold: no stop =================
meminfo_p85
out="$(ZNH_RESGUARD_DRY=1 znh_resguard_run)"
check "85pct: no stop" "" "${out}"

# ================= 4. host pressure + android contributor (bigger) =================
meminfo_p95
out="$(ZNH_RESGUARD_DRY=1 znh_resguard_run)"
case "${out}" in
    *"[dry-run] WOULD STOP — android:"*) ok ;;
    *) fail "95pct+wd6G should stop android (got: ${out})" ;;
esac

# ================= 5. host pressure + windows contributor =================
cg_set "${TMP}/wd-cg" 0
cg_set "${TMP}/win-cg" 4294967296   # 4 GB = 25% >= the 20% floor (3 GB would be 18.75% — correctly NOT blamed)
out="$(ZNH_RESGUARD_DRY=1 znh_resguard_run)"
case "${out}" in
    *"[dry-run] WOULD STOP — windows:"*) ok ;;
    *) fail "95pct+win4G should stop windows (got: ${out})" ;;
esac

# ================= 6. small VMs are never blamed (the floor) =================
cg_set "${TMP}/win-cg" 104857600   # 100 MB (way under 20% floor)
out="$(ZNH_RESGUARD_DRY=1 znh_resguard_run)"
check "95pct tiny VMs: no stop" "" "${out}"

# ================= 7. RUNAWAY: a VM alone >= 90% of host RAM =================
meminfo 16000000            # host looks healthy
cg_set "${TMP}/wd-cg" 15800000000   # ~15.8 GB of 16 GB = ~96%
out="$(ZNH_RESGUARD_DRY=1 znh_resguard_run)"
case "${out}" in
    *"[dry-run] WOULD STOP — android: the container alone holds"*) ok ;;
    *) fail "runaway waydroid should stop android (got: ${out})" ;;
esac

# ================= 8. VRAM pressure with waydroid running =================
meminfo 16000000
cg_set "${TMP}/wd-cg" 6442450944
printf '%s' 980000000  >"${TMP}/drm/card0/device/mem_info_vram_used"
printf '%s' 1000000000 >"${TMP}/drm/card0/device/mem_info_vram_total"
printf '%s' 2000000000 >"${TMP}/drm/card0/device/mem_info_gtt_used"
printf '%s' 2000000000 >"${TMP}/drm/card0/device/mem_info_gtt_total"
out="$(ZNH_RESGUARD_DRY=1 znh_resguard_run)"
case "${out}" in
    *"GPU memory at"*) ok ;;
    *) fail "VRAM 98% should stop android (got: ${out})" ;;
esac
# ================= 8b. GPU SELECTION: boot_vga beats first-readable ========
# (v126.66 — the user's bug report: the guard watched the FIRST readable
# card, not the desktop GPU). card0 = the WRONG GPU (idle 10%, readable —
# the old first-read winner); card1 = the DESKTOP GPU (boot_vga=1) at 98%.
mkdir -p "${TMP}/drm/card1/device"
printf '100000000\n'  >"${TMP}/drm/card0/device/mem_info_vram_used"
printf '1000000000\n' >"${TMP}/drm/card0/device/mem_info_vram_total"
printf '0\n' >"${TMP}/drm/card0/device/mem_info_gtt_used"
printf '0\n' >"${TMP}/drm/card0/device/mem_info_gtt_total"
printf '980000000\n'  >"${TMP}/drm/card1/device/mem_info_vram_used"
printf '1000000000\n' >"${TMP}/drm/card1/device/mem_info_vram_total"
printf '0\n' >"${TMP}/drm/card1/device/mem_info_gtt_used"
printf '0\n' >"${TMP}/drm/card1/device/mem_info_gtt_total"
printf '1\n' >"${TMP}/drm/card1/device/boot_vga"
check "vram: boot_vga card selected (not the first readable)" "98" "$(znh_resguard_vram_pct)"
out="$(ZNH_RESGUARD_DRY=1 znh_resguard_run)"
case "${out}" in
    *"GPU memory at"*) ok ;;
    *) fail "boot_vga-card VRAM 98% should stop android (got: ${out})" ;;
esac

# ================= 8c. GPU SELECTION: a connected connector beats first ====
# no boot_vga anywhere; card0 idle with NO connectors; card1 has a
# CONNECTED connector and sits at 98% — the desktop GPU by connector truth.
rm -f "${TMP}/drm/card1/device/boot_vga"
mkdir -p "${TMP}/drm/card1-DP-1"
printf 'connected\n' >"${TMP}/drm/card1-DP-1/status"
check "vram: connected-connector card selected" "98" "$(znh_resguard_vram_pct)"
rm -rf "${TMP}/drm/card1-DP-1"
check "vram: no selection cues -> first readable (card0, 10%)" "10" "$(znh_resguard_vram_pct)"

# ================= 8d. GPU SELECTION: boot_vga beats a connected connector =
# card0 carries a CONNECTED connector but is idle (10%); card1 has
# boot_vga=1 at 98% — the firmware-primary card must win over the
# connector cue (the multi-GPU desktop host shape).
mkdir -p "${TMP}/drm/card0-DP-1"
printf 'connected\n' >"${TMP}/drm/card0-DP-1/status"
printf '1\n' >"${TMP}/drm/card1/device/boot_vga"
check "vram: boot_vga beats a connected connector" "98" "$(znh_resguard_vram_pct)"

# ================= 8e. GPU SELECTION: a counter-less cue card falls ========
# through (the hybrid-laptop shape): card1 is boot_vga=1 but exposes NO
# amdgpu counters (the Intel-iGPU shape); card0 (no cues) has counters at
# 98% — the guard must watch the card that actually reports VRAM.
rm -rf "${TMP}/drm/card0-DP-1"
rm -f "${TMP}"/drm/card1/device/mem_info_*
printf '980000000\n'  >"${TMP}/drm/card0/device/mem_info_vram_used"
check "vram: counter-less boot_vga card falls through to the readable card" "98" "$(znh_resguard_vram_pct)"
rm -rf "${TMP}/drm/card1" "${TMP}/drm/card1-DP-1"
rm -f "${TMP}"/drm/card0/device/mem_info_*

# ================= 9. marker fresh / stale =================
: >"${STATE}"
znh_app_worlds_state_set android resource_guard "$(date +%s)"
znh_resguard_marker_fresh android && ok || fail "fresh marker should be true"
znh_app_worlds_state_set android resource_guard "$(( $(date +%s) - 3600 ))"
znh_resguard_marker_fresh android && fail "stale marker (3600s > 1800s cooldown) should be false" || ok

# ================= 10. recovery clears the marker =================
: >"${STATE}"
znh_app_worlds_state_set android resource_guard "$(( $(date +%s) - 3600 ))"
meminfo 16000000
cg_set "${TMP}/wd-cg" 0
cg_set "${TMP}/win-cg" 0
znh_resguard_run >/dev/null 2>&1
check "recovery clears marker" "" "$(znh_app_worlds_state_read android resource_guard)"

# ================= 11. a REAL action: the stop function runs =================
: >"${STATE}"; : >"${TMP}/cmds.log"; : >"${TMP}/notify.log"
meminfo_p98
cg_set "${TMP}/wd-cg" 6442450944
cg_set "${TMP}/win-cg" 0
znh_resguard_run >/dev/null 2>&1
grep -q "waydroid session stop" "${TMP}/cmds.log" && ok || fail "real action: waydroid session stop was not run ($(cat "${TMP}/cmds.log" 2>/dev/null))"
[ -n "$(znh_app_worlds_state_read android resource_guard)" ] && ok || fail "real action: marker not written"
grep -q "resource guard" "${TMP}/notify.log" && ok || fail "real action: no notification"
# windows action (winpodx contributor this time)
: >"${STATE}"; : >"${TMP}/cmds.log"
meminfo_p98
cg_set "${TMP}/wd-cg" 0
cg_set "${TMP}/win-cg" 4294967296   # 4 GB = 25% >= floor
znh_resguard_run >/dev/null 2>&1
grep -q "podman stop winpodx-windows" "${TMP}/cmds.log" && ok || fail "real action: podman stop was not run ($(cat "${TMP}/cmds.log" 2>/dev/null))"
[ "$(znh_app_worlds_state_read windows keep_stopped)" = "1" ] && ok || fail "real action: keep_stopped not set"

# ================= 12. the suitability verdicts =================
meminfo 16777216 16000000    # 16 GB host, ~5% used
wout="$(znh_windows_suitability)"
check "windows 16G verdict" "OK" "${wout%%|*}"
aout="$(znh_android_suitability)"
check "android 16G verdict" "OK" "${aout%%|*}"
meminfo 4194304 3800000     # 4 GB host
wout="$(znh_windows_suitability)"
check "windows 4G verdict" "NO" "${wout%%|*}"
aout="$(znh_android_suitability)"
check "android 4G verdict" "TIGHT" "${aout%%|*}"
meminfo 3145728 2900000     # 3 GB host
aout="$(znh_android_suitability)"
check "android 3G verdict" "NO" "${aout%%|*}"

# ================= 13. autosize + the allocation bounds (v126.61) =================
# A fresh setup picks its DEFAULT allocation from the host — half the RAM
# (4-8 GB), half the cores (floor 2), CAPPED by the host-fit rule (total
# - 4 GB headroom) so the default never exceeds what the allocate gate
# would refuse.
export ZNH_WINDOWS_NPROC_OVERRIDE=8
meminfo 16777216 16000000    # 16 GB host
check "autosize 16G/8c" "8 4" "$(znh_windows_autosize)"
meminfo 12582912 12000000    # 12 GB host
check "autosize 12G/8c" "6 4" "$(znh_windows_autosize)"
meminfo 8388608 8000000      # 8 GB host
check "autosize 8G/8c" "4 4" "$(znh_windows_autosize)"
meminfo 7602176 7000000      # 7.4 GB laptop class: half 3 -> floor 4 -> capped by max(2, 7-4)=3
check "autosize 7.4G host-fit capped" "3 4" "$(znh_windows_autosize)"
meminfo 4194304 3800000      # 4 GB: max(2, 4-4)=2 -> capped to 2
check "autosize 4G capped to min 2" "2 4" "$(znh_windows_autosize)"
export ZNH_WINDOWS_NPROC_OVERRIDE=2
meminfo 16777216 16000000
check "autosize 2 cores floors cpu" "8 2" "$(znh_windows_autosize)"
unset ZNH_WINDOWS_NPROC_OVERRIDE

# the bounds the status JSON carries (the drawer bounds its presets by it)
export ZNH_WINDOWS_NPROC_OVERRIDE=8
meminfo 16777216 16000000    # 16 GB / 8 cores -> max 12 GB / 8 cores
check "alloc bounds 16G/8c" "12|8" "$(znh_windows_alloc_bounds)"
meminfo 8388608 8000000      # 8 GB -> max 4
check "alloc bounds 8G" "4|8" "$(znh_windows_alloc_bounds)"
meminfo 3145728 2900000      # 3 GB -> min 2
check "alloc bounds 3G min 2" "2|8" "$(znh_windows_alloc_bounds)"
unset ZNH_WINDOWS_NPROC_OVERRIDE

# ================= 14. the 80% early warning (v126.62) =================
# One rate-limited warning notification in the 80-90% band (before the
# force-stop line), naming the running VMs. No stop happens.
: >"${STATE}"; : >"${TMP}/notify.log"; rm -f "${TMP}/rgstate/resource-guard-warn.state"
meminfo_p85
cg_set "${TMP}/wd-cg" 6442450944
cg_set "${TMP}/win-cg" 0
znh_resguard_run >/dev/null 2>&1
grep -q "warning" "${TMP}/notify.log" && ok || fail "80pct warning: no notification fired"
znh_resguard_run >/dev/null 2>&1
check "80pct warning rate-limited (one per 30 min)" "1" "$(grep -c "warning" "${TMP}/notify.log" 2>/dev/null || printf '%s' 0)"

# ================= the FAIL SUMMARY (the repo rule) =================
echo ""
echo "PASS: ${PASS}  FAIL: ${FAIL}"
if [ "${FAIL}" -gt 0 ]; then
    echo ""
    echo "FAIL SUMMARY (${#FAILED_NAMES[@]}):"
    for n in "${FAILED_NAMES[@]}"; do
        echo "  - ${n}"
    done
    exit 1
fi
exit 0
