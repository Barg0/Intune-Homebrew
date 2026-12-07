#!/bin/bash

# =============================================================================
# update-brewapps.sh - Keep brew-deployed apps current (Microsoft Intune)
# =============================================================================
#
# WHAT THIS DOES
#   Deploy this as a Microsoft Intune macOS SHELL-SCRIPT policy on a schedule.
#   It runs as root, drops to the user that owns Homebrew, and keeps every
#   brew-tracked formula and cask current:
#       brew update                       (refresh the package index)
#       brew upgrade --formula            (all CLI tools)
#       brew upgrade --cask               (GUI apps that DON'T self-update)
#       brew cleanup                      (reclaim disk)
#
# WHY NOT A PLAIN  brew upgrade --greedy ?
#   Casks marked `auto_updates true` (VS Code, Chrome, TeamViewer, Zoom,
#   Teams, ...) update THEMSELVES. brew only records the version it installed,
#   so once the app self-updates, brew's receipt goes stale and `--greedy`
#   tries to "upgrade" an app that is already current - which fails, e.g.:
#       Error: visual-studio-code: It seems the App source
#       '/tmp/brew_appdir_.../Visual Studio Code.app' is not there.
#   ...on EVERY run, forever. So with GREEDY_AUTO_UPDATES=true (the setting
#   below) self-updating casks are upgraded one by one and any cask whose
#   on-disk version is already >= the tap version is SKIPPED, which avoids the
#   failure above. With false, self-updaters are left to their own updater.
#
# PKG/DMG CASKS
#   Upgrading a pkg-type cask first UNINSTALLS the old version (launchctl,
#   pkgutil --forget, rm of receipt-listed files - all via internal sudo) and
#   then re-runs `sudo /usr/sbin/installer`. We stage a temporary, SETENV-tagged
#   NOPASSWD sudoers drop-in covering exactly those binaries around each cask
#   upgrade so it succeeds non-interactively, then remove it (extends the
#   installer-only rule used by build-pkg.sh, which only needs fresh installs).
#
# DEPLOY IN INTUNE
#   Devices > macOS > Shell scripts > Add
#     Run script as signed-in user : No   (must run as root)
#     Script frequency             : e.g. every 1 day
#     Max retries                  : 1-3
# =============================================================================


# ---------------------------[ Behaviour Configuration ]----------------------
# Also brew-upgrade self-updating casks (see header). Casks already current on
# disk are skipped, so this causes no spurious failures. false = leave them alone.
GREEDY_AUTO_UPDATES=true

# Exit 1 (Intune marks the run "failed") if any package fails to upgrade.
# Default false: log the failure clearly but exit 0, so routine scheduled runs
# don't perpetually alarm on transient issues (e.g. an app being open).
FAIL_ON_PACKAGE_ERROR=false

# Defer the greedy brew-upgrade of an .app-bundle cask when that app is
# currently OPEN on the device (replacing an in-use bundle is disruptive and
# can fail with "It seems the App source ... is not there"; the cask is simply
# retried on the next scheduled run). pkg-type casks (e.g. TeamViewer) are
# never deferred - their background daemons would otherwise defer them forever.
# Set false to always upgrade regardless of whether the app is running.
SKIP_RUNNING_APPS=false
# =============================================================================


# ---------------------------[ Script Name ]---------------------------
SCRIPT_NAME="update-brewapps"
LOG_FILE_NAME="$(date '+%Y-%m-%d').log"

# ---------------------------[ Logging Setup ]---------------------------
LOG=true
LOG_DEBUG=false
LOG_GET=true
LOG_RUN=true
ENABLE_LOG_FILE=true
LOG_FILE_DIRECTORY="/Library/Logs/intune-logs/scripts/$SCRIPT_NAME"
LOG_FILE="$LOG_FILE_DIRECTORY/$LOG_FILE_NAME"

if [ "$ENABLE_LOG_FILE" = true ] && [ ! -d "$LOG_FILE_DIRECTORY" ]; then
    mkdir -p "$LOG_FILE_DIRECTORY"
fi

# ---------------------------[ Log Retention ]---------------------------
# Keep only the newest LOG_RETENTION_COUNT log files in this folder; older ones are deleted.
LOG_RETENTION_COUNT=14
if [ "$ENABLE_LOG_FILE" = true ]; then
    ls -1t "$LOG_FILE_DIRECTORY" 2>/dev/null | grep '\.log$' | tail -n +$((LOG_RETENTION_COUNT + 1)) |
        while IFS= read -r OLD_LOG; do rm -f "$LOG_FILE_DIRECTORY/$OLD_LOG"; done
fi

# ---------------------------[ Logging Function ]---------------------------
write_log() {
    # Same tags and layout as Write-Log in modules/Logging.psm1: lower case, five wide.
    # Old spellings (Success, Warning) still map; an unknown tag shows as error, never silently.
    local MESSAGE="$1"
    local TAG
    TAG=$(printf '%s' "${2:-info}" | tr '[:upper:]' '[:lower:]')

    [ "$LOG" = false ] && return
    [ "$TAG" = "debug" ] && [ "$LOG_DEBUG" = false ] && return
    [ "$TAG" = "get" ]   && [ "$LOG_GET" = false ] && return
    [ "$TAG" = "run" ]   && [ "$LOG_RUN" = false ] && return

    local SHOWN COLOR
    case "$TAG" in
        start)        SHOWN="start"; COLOR="\033[96m" ;;   # Cyan
        get)          SHOWN="get";   COLOR="\033[94m" ;;   # Blue
        run)          SHOWN="run";   COLOR="\033[95m" ;;   # Magenta
        info)         SHOWN="info";  COLOR="\033[93m" ;;   # Yellow
        warn|warning) SHOWN="warn";  COLOR="\033[33m" ;;   # DarkYellow
        ok|success)   SHOWN="o.k.";  COLOR="\033[92m" ;;   # Green
        error)        SHOWN="error"; COLOR="\033[91m" ;;   # Red
        debug)        SHOWN="debug"; COLOR="\033[90m" ;;   # DarkGray
        end)          SHOWN="end";   COLOR="\033[96m" ;;   # Cyan
        *)            SHOWN="error"; COLOR="\033[91m" ;;
    esac

    local TIMESTAMP PADDED_TAG
    TIMESTAMP=$(date "+%Y-%m-%d %H:%M:%S")
    PADDED_TAG=$(printf "%-5s" "$SHOWN")

    if [ "$ENABLE_LOG_FILE" = true ]; then
        { echo "$TIMESTAMP [ $PADDED_TAG ] $MESSAGE" >> "$LOG_FILE"; } 2>/dev/null
    fi
    printf "%s \033[97m[\033[0m %b%s\033[0m \033[97m]\033[0m %s\n" "$TIMESTAMP" "$COLOR" "$PADDED_TAG" "$MESSAGE"
}

# Log a captured multi-line command output, one indented line per row.
log_block() {
    local TAG="$1"; local TEXT="$2"
    while IFS= read -r LINE; do
        [ -n "$LINE" ] && write_log "    | $LINE" "$TAG"
    done <<< "$TEXT"
}

# ---------------------------[ Exit Function ]---------------------------
complete_script() {
    local EXIT_CODE="${1:-0}"
    # $SECONDS = seconds since the script started. Not `date +%s%N`: macOS date has no %N,
    # and the resulting arithmetic error made bash skip the exit below and run on.
    write_log "Runtime $(printf '%02d:%02d:%02d' $((SECONDS / 3600)) $((SECONDS % 3600 / 60)) $((SECONDS % 60)))" "info"
    write_log "Exit $EXIT_CODE" "info"
    write_log "==================== End ====================" "end"
    exit "$EXIT_CODE"
}

# ---------------------------[ Version compare: $1 >= $2 ? ]---------------------------
ver_ge() {
    [ "$1" = "$2" ] && return 0
    local lowest
    lowest=$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)
    [ "$lowest" = "$2" ]
}

# =============================================================================
# ---------------------------[ Script Start ]---------------------------
# =============================================================================
HOSTNAME=$(hostname)
ERRORS=0
FAILED_PKGS=()

write_log "==================== Start ====================" "start"
write_log "$HOSTNAME | $(whoami) | $SCRIPT_NAME" "info"
write_log "Running as: $(whoami) (uid $(id -u)) | greedy=$GREEDY_AUTO_UPDATES" "debug"

# ---------------------------[ Locate Homebrew + owner ]---------------------------
ARCH=$(uname -m)
if [ "$ARCH" = "arm64" ]; then
    BREW="/opt/homebrew/bin/brew"
else
    BREW="/usr/local/bin/brew"
fi
if [ ! -x "$BREW" ]; then
    write_log "Homebrew missing at $BREW - nothing to update." "error"
    complete_script 1
fi
BREW_PREFIX="$(cd "$(dirname "$BREW")/.." && pwd)"
BREW_OWNER="$(stat -f%Su "$BREW")"
if [ -z "$BREW_OWNER" ] || [ "$BREW_OWNER" = "root" ]; then
    write_log "Homebrew owned by '$BREW_OWNER' - brew refuses root." "error"
    complete_script 1
fi
USER_HOME="$(dscl . -read "/Users/$BREW_OWNER" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
[ -d "$USER_HOME" ] || USER_HOME="/Users/$BREW_OWNER"
write_log "Architecture: $ARCH | brew: $BREW | owner: $BREW_OWNER" "get"

# ---------------------------[ Run brew as the owner ]---------------------------
# Works whether the script runs as root (Intune) or already as the owner (manual test).
brew_as_owner() {
    cd /tmp || return 1
    # NONINTERACTIVE + SUDO_ASKPASS=/usr/bin/false (same as build-pkg.sh): any
    # internal sudo NOT covered by the temporary sudoers rule fails fast
    # instead of stalling on a password prompt in the headless Intune context.
    if [ "$(id -un)" = "$BREW_OWNER" ]; then
        HOME="$USER_HOME" \
        HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_ANALYTICS=1 \
        NONINTERACTIVE=1 \
        PATH="$BREW_PREFIX/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
        "$BREW" "$@"
    elif [ "$(id -u)" -eq 0 ]; then
        /usr/bin/sudo -u "$BREW_OWNER" \
            HOME="$USER_HOME" \
            HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_ANALYTICS=1 \
            NONINTERACTIVE=1 SUDO_ASKPASS=/usr/bin/false \
            PATH="$BREW_PREFIX/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
            "$BREW" "$@"
    else
        write_log "Not running as root or as brew owner '$BREW_OWNER' - cannot run brew." "error"
        return 97
    fi
}

# ---------------------------[ sudoers helpers (cask upgrades) ]---------------------------
# Same SETENV-tagged pattern as build-pkg.sh, but broader: a cask UPGRADE first
# UNINSTALLS the old version, and brew internally elevates more than just
# /usr/sbin/installer for that, e.g.:
#   sudo launchctl remove <service>                     (launchd services)
#   sudo -E -- /usr/bin/xargs -0 -- /bin/rm --          (pkgutil file lists)
#   sudo pkgutil --forget <id>                          (package receipts)
#   sudo -A -E -- /bin/cp -pR <Caskroom>/X.app /Applications/X.app   (standard-user owner:
#       /Applications is root:admin; brew also retries mkdir, rmdir, rm, ln, chmod, chgrp, chown,
#       xattr, touch, env with sudo - same list as templates/postinstall.sh)
# Without these, pkg-casks like TeamViewer fail mid-upgrade with
# "sudo: a terminal is required to read the password".
# The rule is staged immediately before each upgrade and removed right after.
SUDOERS_FILE="/etc/sudoers.d/intune-brew-update"
remove_sudoers() { [ "$(id -u)" -eq 0 ] && rm -f "$SUDOERS_FILE" 2>/dev/null; }
setup_sudoers() {
    [ "$(id -u)" -eq 0 ] || return 0   # only root can/need write sudoers; manual runs auth interactively
    local tmp
    tmp=$(mktemp) || return 1
    printf '%s ALL=(root) NOPASSWD: SETENV: /usr/sbin/installer, /bin/launchctl, /usr/sbin/pkgutil, /usr/bin/xargs, /usr/bin/pkill, /bin/ls, /bin/cp, /bin/mkdir, /bin/rmdir, /bin/rm, /bin/ln, /bin/chmod, /usr/bin/chgrp, /usr/sbin/chown, /usr/bin/xattr, /usr/bin/touch, /usr/bin/env\n' "$BREW_OWNER" > "$tmp"
    if /usr/sbin/visudo -cf "$tmp" >/dev/null 2>&1; then
        /usr/bin/install -m 0440 -o root -g wheel "$tmp" "$SUDOERS_FILE"
        rm -f "$tmp"
        /usr/sbin/visudo -cf "$SUDOERS_FILE" >/dev/null 2>&1 && return 0
        rm -f "$SUDOERS_FILE"; return 1
    fi
    rm -f "$tmp"; return 1
}
# Signals exit explicitly (which fires the EXIT trap); a cleanup-only handler would
# swallow the signal and let the run continue.
trap remove_sudoers EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
trap 'exit 129' HUP
remove_sudoers   # clear any stale rule a prior killed run may have left behind

# ---------------------------[ Resolve a cask's installed .app path ]---------------------------
# Used by the greedy pass to compare the on-disk version against the tap.
# Prints "<kind> <path>" where kind is:
#   app - the cask installs a plain .app bundle (brew moves it itself)
#   pkg - pkg/dmg-installer cask; the .app path was recovered from
#         uninstall/zap stanzas (the macOS installer manages it)
# NOTE: the JSON is passed via an env var (like build-pkg.sh does) - piping it
# to `python3 - << 'PY'` does NOT work, the heredoc clobbers the piped stdin.
cask_app_path() {
    local json
    json="$(brew_as_owner info --cask "$1" --json=v2 2>/dev/null)"
    [ -n "$json" ] || return 1
    CASK_JSON="$json" python3 - << 'PY' 2>/dev/null
import os, sys, json
try:
    c = json.loads(os.environ.get("CASK_JSON", ""))["casks"][0]
except Exception:
    sys.exit(1)
def base(p): return str(p).rstrip("/").split("/")[-1]
arts = c.get("artifacts") or []
for a in arts:
    if isinstance(a, dict) and a.get("app"):
        src=None
        tgt=a.get("target")   # rename sits next to "app" in current JSON, inside the list in older ones
        for e in a["app"]:
            if isinstance(e, str): src = e
            elif isinstance(e, dict) and e.get("target") and not tgt: tgt = e["target"]
        if tgt:
            tgt = str(tgt)
            if not tgt.startswith("/"): tgt = "/Applications/" + tgt
            print("app " + tgt); sys.exit(0)
        if src: print("app /Applications/" + base(src)); sys.exit(0)
for a in arts:
    if not isinstance(a, dict): continue
    for k in ("uninstall","zap"):
        for entry in (a.get(k) or []):
            if not isinstance(entry, dict): continue
            for fld in ("delete","trash"):
                vals = entry.get(fld) or []
                if isinstance(vals, str): vals=[vals]
                for v in vals:
                    v=str(v)
                    if v.endswith(".app") and "/Applications/" in v:
                        print("pkg " + v); sys.exit(0)
PY
}

# ---------------------------[ Heal poisoned cask configs ]---------------------------
# Older install wrappers ran `brew install --cask --appdir=<mktemp dir>` and
# brew PERSISTS that explicit appdir in Caskroom/<token>/.metadata/config.json
# forever. Every later upgrade then looks for the app in the long-gone temp
# dir and fails with:
#   Error: <token>: It seems the App source '/tmp/brew_appdir_.../<App>.app' is not there.
# Drop any recorded explicit appdir that points into a temp location or no
# longer exists, so brew falls back to the default /Applications. A legitimate
# custom appdir (existing, non-temp) is left untouched.
heal_cask_configs() {
    local caskroom="$BREW_PREFIX/Caskroom"
    [ -d "$caskroom" ] || return 0
    local cfg token fixed
    for cfg in "$caskroom"/*/.metadata/config.json; do
        [ -f "$cfg" ] || continue
        token="$(basename "$(dirname "$(dirname "$cfg")")")"
        fixed=$(CFG="$cfg" python3 - << 'PY' 2>/dev/null
import json, os, sys
p = os.environ["CFG"]
try:
    with open(p) as f:
        data = json.load(f)
except Exception:
    sys.exit(0)
explicit = data.get("explicit") or {}
appdir = explicit.get("appdir")
if not appdir:
    sys.exit(0)
is_tmp = appdir.startswith(("/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/"))
if not is_tmp and os.path.isdir(appdir):
    sys.exit(0)
del explicit["appdir"]
with open(p, "w") as f:
    json.dump(data, f)
print(appdir)
PY
)
        [ -n "$fixed" ] && write_log "Repaired $token: dropped stale appdir '$fixed' from its cask config." "ok"
    done
    return 0
}

# =============================================================================
# Homebrew
# =============================================================================
BREW_VERSION="$(brew_as_owner --version 2>/dev/null | head -1)"
write_log "Homebrew: ${BREW_VERSION:-unknown}" "get"

# --- brew update (refresh index) ---
write_log "Updating Homebrew package index..." "run"
UPDATE_OUTPUT="$(brew_as_owner update 2>&1)"; UPDATE_EXIT=$?
if [ $UPDATE_EXIT -ne 0 ]; then
    write_log "brew update failed (exit $UPDATE_EXIT):" "error"
    log_block "error" "$UPDATE_OUTPUT"
    FAILED_PKGS+=("brew-update")
    ERRORS=$(( ERRORS + 1 ))
else
    write_log "Package index updated." "ok"
fi

# --- repair cask configs poisoned by old install wrappers (stale --appdir) ---
heal_cask_configs

# =============================================================================
# Deployed apps still present?
# =============================================================================
# brew and a pkg receipt both outlive an app the user deleted. Our pkgs leave the receipt
# <RECEIPT_PREFIX>.<token>, which Intune uses for detection: forgetting it when the app is
# gone makes Intune see "not installed" and run the pkg again (required) or offer it again
# (available); the pkg's postinstall then reinstalls. Only apps whose path brew names are
# checked - a guessed path could be wrong and would trigger a reinstall every day.
RECEIPT_PREFIX="com.intune-homebrew"   # keep equal to packageIdentifierPrefix in config.json

verify_deployed_apps() {
    local receipt token app_info app_path checked=0 removed=0
    for receipt in $(pkgutil --pkgs 2>/dev/null | grep "^${RECEIPT_PREFIX}\."); do
        token="${receipt#"${RECEIPT_PREFIX}".}"
        # Undo the identifier escaping of modules/AppBuild.psm1 (ConvertTo-ReceiptId).
        token="${token//.at./@}"
        token="${token//.plus/+}"
        app_info="$(cask_app_path "$token")"
        app_path="${app_info#* }"
        if [ -z "$app_info" ] || [ -z "$app_path" ]; then
            write_log "  - $token: brew names no app path - not checked." "debug"
            continue
        fi
        checked=$(( checked + 1 ))
        [ -d "$app_path" ] && continue

        if pkgutil --forget "$receipt" >/dev/null 2>&1; then
            write_log "$token: $app_path deleted - receipt removed, Intune reinstalls." "warn"
            removed=$(( removed + 1 ))
        else
            write_log "$token: $app_path deleted, but removing receipt $receipt failed." "error"
            FAILED_PKGS+=("$token-receipt")
            ERRORS=$(( ERRORS + 1 ))
        fi
    done
    [ "$removed" -eq 0 ] && write_log "Deployed apps: $checked checked, all present." "ok"
}
verify_deployed_apps

# =============================================================================
# Formulae (CLI tools) - always safe to brew-upgrade
# =============================================================================
OUTDATED_F="$(brew_as_owner outdated --formula 2>/dev/null)"
if [ -z "$OUTDATED_F" ]; then
    write_log "Formulae: all up to date." "ok"
else
    F_COUNT=$(printf '%s\n' "$OUTDATED_F" | grep -c .)
    write_log "Formulae outdated ($F_COUNT):" "get"
    while IFS= read -r P; do [ -n "$P" ] && write_log "  -> $P" "get"; done <<< "$OUTDATED_F"
    write_log "Running brew upgrade --formula..." "run"
    F_OUT="$(brew_as_owner upgrade --formula 2>&1)"; F_EXIT=$?
    if [ $F_EXIT -ne 0 ]; then
        write_log "brew upgrade --formula failed (exit $F_EXIT):" "error"
        log_block "error" "$F_OUT"
        FAILED_PKGS+=("formulae")
        ERRORS=$(( ERRORS + 1 ))
    else
        log_block "debug" "$F_OUT"
        write_log "Formulae upgraded." "ok"
    fi
fi

# =============================================================================
# Casks (GUI apps) that do NOT self-update - brew owns their updates
# =============================================================================
OUTDATED_C="$(brew_as_owner outdated --cask 2>/dev/null)"
if [ -z "$OUTDATED_C" ]; then
    write_log "Casks (non-self-updating): all up to date." "ok"
else
    C_COUNT=$(printf '%s\n' "$OUTDATED_C" | grep -c .)
    write_log "Casks outdated ($C_COUNT):" "get"
    while IFS= read -r P; do [ -n "$P" ] && write_log "  -> $P" "get"; done <<< "$OUTDATED_C"
    write_log "Staging sudoers rule for pkg-cask upgrades..." "run"
    setup_sudoers || write_log "sudoers rule failed - pkg-cask upgrades may fail." "warn"
    write_log "Running brew upgrade --cask..." "run"
    C_OUT="$(brew_as_owner upgrade --cask 2>&1)"; C_EXIT=$?
    remove_sudoers
    if [ $C_EXIT -ne 0 ]; then
        write_log "brew upgrade --cask failed (exit $C_EXIT):" "error"
        log_block "error" "$C_OUT"
        FAILED_PKGS+=("casks")
        ERRORS=$(( ERRORS + 1 ))
    else
        log_block "debug" "$C_OUT"
        write_log "Casks upgraded." "ok"
    fi
fi

# =============================================================================
# Self-updating casks (auto_updates / :latest)
# =============================================================================
GREEDY_LIST="$(brew_as_owner outdated --cask --greedy 2>/dev/null)"
# Self-updaters = greedy-outdated minus the non-greedy list we already handled.
SELF_UPDATERS=""
while IFS= read -r P; do
    [ -z "$P" ] && continue
    if ! printf '%s\n' "$OUTDATED_C" | grep -qx "$P"; then
        SELF_UPDATERS+="$P"$'\n'
    fi
done <<< "$GREEDY_LIST"
SELF_UPDATERS="$(printf '%s' "$SELF_UPDATERS" | sed '/^$/d')"

if [ "$GREEDY_AUTO_UPDATES" != "true" ]; then
    if [ -n "$SELF_UPDATERS" ]; then
        S_COUNT=$(printf '%s\n' "$SELF_UPDATERS" | grep -c .)
        write_log "Leaving $S_COUNT self-updating cask(s) to the app's own updater (GREEDY_AUTO_UPDATES=false):" "info"
        while IFS= read -r P; do [ -n "$P" ] && write_log "  - $P" "info"; done <<< "$SELF_UPDATERS"
    fi
else
    if [ -n "$SELF_UPDATERS" ]; then
        write_log "Self-updating casks (skipped when current on disk):" "info"
        while IFS= read -r TOKEN; do
            [ -z "$TOKEN" ] && continue
            TAP_VER="$(brew_as_owner info --cask "$TOKEN" --json=v2 2>/dev/null \
                | python3 -c "import sys,json; print((json.load(sys.stdin)['casks'][0].get('version') or '').split(',')[0])" 2>/dev/null)"
            APP_INFO="$(cask_app_path "$TOKEN")"
            APP_KIND="${APP_INFO%% *}"
            APP_PATH="${APP_INFO#* }"
            DISK_VER=""
            [ -n "$APP_PATH" ] && [ -d "$APP_PATH" ] && \
                DISK_VER="$(defaults read "$APP_PATH/Contents/Info" CFBundleShortVersionString 2>/dev/null)"
            if [ -n "$DISK_VER" ] && [ -n "$TAP_VER" ] && ver_ge "$DISK_VER" "$TAP_VER"; then
                write_log "  - $TOKEN: disk $DISK_VER >= tap $TAP_VER - skipped (self-updated)." "info"
                continue
            fi
            # Optionally defer upgrades of OPEN .app-bundle casks (see
            # SKIP_RUNNING_APPS in the configuration block at the top).
            # Match on the bundle path only - Electron apps rewrite their
            # helper process command lines, so deeper paths don't reliably match.
            if [ "$SKIP_RUNNING_APPS" = "true" ] && [ "$APP_KIND" = "app" ] && [ -n "$APP_PATH" ] && /usr/bin/pgrep -qf "$APP_PATH" 2>/dev/null; then
                write_log "  - $TOKEN: app running - deferred to next run (disk ${DISK_VER:-?}, tap ${TAP_VER:-?})." "info"
                continue
            fi
            write_log "  -> upgrading $TOKEN (disk ${DISK_VER:-?}, tap ${TAP_VER:-?})..." "run"
            setup_sudoers || write_log "    sudoers rule failed for $TOKEN - upgrade may fail." "warn"
            G_OUT="$(brew_as_owner upgrade --cask "$TOKEN" --greedy 2>&1)"; G_EXIT=$?
            remove_sudoers
            if [ $G_EXIT -ne 0 ]; then
                write_log "  $TOKEN upgrade failed (exit $G_EXIT):" "error"
                log_block "error" "$G_OUT"
                FAILED_PKGS+=("$TOKEN")
                ERRORS=$(( ERRORS + 1 ))
            else
                log_block "debug" "$G_OUT"
                write_log "  $TOKEN upgraded." "ok"
            fi
        done <<< "$SELF_UPDATERS"
    fi
fi

# =============================================================================
# Cleanup
# =============================================================================
write_log "Running brew cleanup..." "run"
CLEAN_OUT="$(brew_as_owner cleanup 2>&1)"
log_block "debug" "$CLEAN_OUT"
write_log "Cleanup complete." "ok"

# =============================================================================
# Summary
# =============================================================================
if [ $ERRORS -eq 0 ]; then
    write_log "All sections completed without errors." "ok"
    complete_script 0
fi

write_log "$ERRORS failure(s) this run: ${FAILED_PKGS[*]}" "error"
if [ "$FAIL_ON_PACKAGE_ERROR" = "true" ]; then
    complete_script 1
else
    write_log "Reporting success to Intune despite errors (FAIL_ON_PACKAGE_ERROR=false)." "warn"
    complete_script 0
fi
