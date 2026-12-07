#!/bin/bash
# Postinstall run as root by macOS installer, from the pkg (empty payload, receipt only) built by Start-IntuneHomebrew.ps1.
# This IS the install step (Win32: the install command): Apple only runs pkg scripts named
# "preinstall"/"postinstall", and the empty payload leaves all the work to this script.
# The builder (modules/AppBuild.psm1) puts the per-app settings (CASK_TOKEN, APP_NAME, ...) in place of the marker below.
# @BUILD_SETTINGS@

# ---------------------------[ Script Name ]---------------------------
SCRIPT_NAME="Install_${APP_NAME// /_}"
LOG_FILE_NAME="$(date '+%Y-%m-%d').log"

# ---------------------------[ Logging Setup ]---------------------------
LOG=true
LOG_DEBUG=true
LOG_GET=true
LOG_RUN=true
ENABLE_LOG_FILE=true
# Folder named after the brew token: always path-safe, unlike display names ("C/C++").
LOG_FILE_DIRECTORY="/Library/Logs/intune-logs/apps/${CASK_TOKEN}"
LOG_FILE="$LOG_FILE_DIRECTORY/$LOG_FILE_NAME"
[ -d "$LOG_FILE_DIRECTORY" ] || mkdir -p "$LOG_FILE_DIRECTORY"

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

# ---------------------------[ sudoers helpers (cask only) ]---------------------------
# brew elevates the cask PKG install internally with:
#   /usr/bin/sudo -u root -E LOGNAME=.. USER=.. USERNAME=.. -- /usr/sbin/installer ...
# The leading env assignments require the SETENV tag, hence the exact rule below.
# Standard (non-admin) brew owner: /Applications is root:admin, so brew retries its app move
#   /usr/bin/sudo -A -E -- /bin/cp -pR <Caskroom>/X.app /Applications/X.app
# without the rule: "sudo: a password is required". The list is every binary brew 7.0.19's cask
# code retries with sudo for app casks (cask/artifact/moved.rb, app.rb, cask/utils.rb, quarantine.rb).
# cp/chown/env as root equal full root, so the rule is root-equivalent while it exists (seconds).
SUDOERS_FILE="/etc/sudoers.d/intune-brew-${CASK_TOKEN}"

remove_sudoers() { rm -f "$SUDOERS_FILE" 2>/dev/null; }

setup_sudoers() {
    # $1 = the user brew runs as (must own the brew prefix)
    local owner="$1"
    local tmp
    tmp=$(mktemp) || return 1
    printf '%s ALL=(root) NOPASSWD: SETENV: /usr/sbin/installer, /bin/cp, /bin/mkdir, /bin/rmdir, /bin/rm, /bin/ln, /bin/chmod, /usr/bin/chgrp, /usr/sbin/chown, /usr/bin/xattr, /usr/bin/touch, /usr/bin/env\n' "$owner" > "$tmp"
    if /usr/sbin/visudo -cf "$tmp" >/dev/null 2>&1; then
        /usr/bin/install -m 0440 -o root -g wheel "$tmp" "$SUDOERS_FILE"
        rm -f "$tmp"
        if /usr/sbin/visudo -cf "$SUDOERS_FILE" >/dev/null 2>&1; then
            return 0
        fi
        rm -f "$SUDOERS_FILE"
        return 1
    fi
    rm -f "$tmp"
    return 1
}

# Always clean up the temporary sudoers rule, even on unexpected exit or a
# catchable kill (SIGKILL can't be trapped - so we also clear any stale rule
# left by a previously killed run, just below, and setup_sudoers overwrites).
# Signals exit explicitly (which fires the EXIT trap): a handler that only cleaned up would
# swallow the signal and let the script run on after being told to stop.
trap remove_sudoers EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
trap 'exit 129' HUP
remove_sudoers   # clear any stale rule a prior killed run may have left behind

# ---------------------------[ Script Start ]---------------------------
write_log "==================== Start ====================" "start"
write_log "$(hostname) | $APP_NAME | $SCRIPT_NAME" "info"
write_log "Type: $INSTALL_KIND | Token: $CASK_TOKEN" "info"
write_log "Running as: $(whoami) (uid $(id -u))" "debug"

# ---------------------------[ Locate Homebrew + its owner ]---------------------------
ARCH=$(uname -m)
if [ "$ARCH" = "arm64" ]; then
    BREW="/opt/homebrew/bin/brew"
else
    BREW="/usr/local/bin/brew"
fi
if [ ! -x "$BREW" ]; then
    write_log "Homebrew missing at $BREW (App - Homebrew not finished yet)." "error"
    complete_script 1
fi
BREW_PREFIX="$(cd "$(dirname "$BREW")/.." && pwd)"

# brew must run as the user that OWNS the prefix (single-user by design),
# which is usually - but not necessarily - the console user.
BREW_OWNER="$(stat -f%Su "$BREW")"
if [ -z "$BREW_OWNER" ] || [ "$BREW_OWNER" = "root" ]; then
    write_log "Homebrew owned by '$BREW_OWNER' - brew refuses root." "error"
    complete_script 1
fi
USER_HOME="$(dscl . -read "/Users/$BREW_OWNER" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
[ -d "$USER_HOME" ] || USER_HOME="/Users/$BREW_OWNER"
write_log "Architecture: $ARCH | brew: $BREW | owner: $BREW_OWNER" "get"

# ---------------------------[ Run brew as the owner ]---------------------------
# Drop from root to the prefix owner with a clean, explicit environment.
# The OUTER sudo (root -> owner, setting env) is allowed by root's default
# sudoers rule; the INNER sudo (owner -> root, /usr/sbin/installer) is allowed
# by the temporary SETENV drop-in. We do NOT set HOMEBREW_SUDO_THROUGH_SUDO_USER
# (it would force a much broader NOPASSWD: ALL rule).
brew_as_owner() {
    cd /tmp || return 1
    /usr/bin/sudo -u "$BREW_OWNER" \
        HOME="$USER_HOME" \
        HOMEBREW_NO_AUTO_UPDATE=1 \
        HOMEBREW_NO_ENV_HINTS=1 \
        HOMEBREW_NO_ANALYTICS=1 \
        NONINTERACTIVE=1 \
        SUDO_ASKPASS=/usr/bin/false \
        PATH="$BREW_PREFIX/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
        "$BREW" "$@"
}

# Run a brew command as the owner, captured into INSTALL_OUTPUT and bounded by
# INSTALL_TIMEOUT seconds. This is the safety net for the headless-MDM trap:
# if brew's internal `sudo /usr/sbin/installer` were ever to block on a prompt,
# SUDO_ASKPASS=/usr/bin/false makes it fail fast instead - and even if something
# else stalls, we kill it rather than let Intune hang and kill us mid-receipt.
INSTALL_OUTPUT=""
TIMED_OUT=0
brew_timed() {
    local outfile
    outfile=$(mktemp)
    TIMED_OUT=0
    cd /tmp || true
    /usr/bin/sudo -u "$BREW_OWNER" \
        HOME="$USER_HOME" \
        HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_ANALYTICS=1 \
        NONINTERACTIVE=1 SUDO_ASKPASS=/usr/bin/false \
        PATH="$BREW_PREFIX/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
        "$BREW" "$@" >"$outfile" 2>&1 </dev/null &
    local pid=$! waited=0
    while kill -0 "$pid" 2>/dev/null; do
        sleep 3; waited=$(( waited + 3 ))
        if [ "$waited" -ge "${INSTALL_TIMEOUT:-480}" ]; then
            kill -TERM "$pid" 2>/dev/null; sleep 2; kill -KILL "$pid" 2>/dev/null
            TIMED_OUT=1; break
        fi
    done
    wait "$pid" 2>/dev/null; local rc=$?
    INSTALL_OUTPUT="$(cat "$outfile" 2>/dev/null)"
    rm -f "$outfile"
    [ "$TIMED_OUT" = 1 ] && return 124
    return $rc
}

BREW_VERSION="$(brew_as_owner --version 2>/dev/null | head -1)"
write_log "Homebrew: ${BREW_VERSION:-unknown}" "get"

# ---------------------------[ Idempotency check ]---------------------------
KIND_FLAG="--cask"
[ "$INSTALL_KIND" = "formula" ] && KIND_FLAG="--formula"

app_is_present() {
    # brew keeps listing an app the user deleted, so check the bundle itself - but only
    # when brew named its path; a guessed path could be wrong and loop reinstalls.
    [ "$INSTALL_KIND" != "cask" ] || [ "$APP_PATH_KNOWN" != "true" ] || [ -d "$APP_BUNDLE_PATH" ]
}

CASK_INSTALL_VERB="install"
if brew_as_owner list "$KIND_FLAG" "$CASK_TOKEN" >/dev/null 2>&1 && ! app_is_present; then
    write_log "$APP_NAME brew-tracked but $APP_BUNDLE_PATH is gone - reinstalling." "warn"
    CASK_INSTALL_VERB="reinstall"
elif brew_as_owner list "$KIND_FLAG" "$CASK_TOKEN" >/dev/null 2>&1; then
    INSTALLED_LINE="$(brew_as_owner list "$KIND_FLAG" --versions "$CASK_TOKEN" 2>/dev/null)"
    write_log "$APP_NAME already installed (brew): ${INSTALLED_LINE:-$CASK_TOKEN}" "ok"
    if [ "$UPGRADE_ON_REINSTALL" = "true" ]; then
        write_log "Upgrading (UPGRADE_ON_REINSTALL=true): brew upgrade $KIND_FLAG --greedy $CASK_TOKEN..." "run"
        if [ "$INSTALL_KIND" = "cask" ]; then
            setup_sudoers "$BREW_OWNER" || write_log "sudoers rule failed - cask upgrade may fail." "warn"
        fi
        UP_OUT="$(brew_as_owner upgrade "$KIND_FLAG" "$CASK_TOKEN" --greedy 2>&1)"
        UP_EXIT=$?
        remove_sudoers
        while IFS= read -r LINE; do [ -n "$LINE" ] && write_log "brew | $LINE" "debug"; done <<< "$UP_OUT"
        if [ "$UP_EXIT" -eq 0 ]; then
            write_log "Upgrade finished." "ok"
        else
            write_log "brew upgrade exited $UP_EXIT - installed version stays." "warn"
        fi
        complete_script 0
    fi
    write_log "Nothing to do - update-brewapps handles upgrades." "info"
    complete_script 0
fi

# Take over an app that was installed outside brew (so brew can track + upgrade it).
ADOPT_FLAG=""
if [ "$INSTALL_KIND" = "cask" ] && [ -n "$APP_BUNDLE_PATH" ] && [ -d "$APP_BUNDLE_PATH" ]; then
    write_log "$APP_NAME found at $APP_BUNDLE_PATH, not brew-tracked - installing with --adopt." "info"
    ADOPT_FLAG="--adopt"
fi

# ---------------------------[ Install via brew ]---------------------------
if [ "$INSTALL_KIND" = "cask" ]; then
    write_log "Staging sudoers rule (installer + file tools, NOPASSWD) for $BREW_OWNER..." "run"
    if ! setup_sudoers "$BREW_OWNER"; then
        write_log "sudoers rule failed validation - pkg/dmg casks cannot install headless." "error"
        complete_script 1
    fi
    write_log "sudoers rule active: $SUDOERS_FILE" "debug"

    write_log "Running (<=${INSTALL_TIMEOUT}s): brew $CASK_INSTALL_VERB --cask $ADOPT_FLAG $CASK_TOKEN" "run"
    brew_timed "$CASK_INSTALL_VERB" --cask $ADOPT_FLAG "$CASK_TOKEN"
    INSTALL_EXIT=$?

    remove_sudoers
    write_log "sudoers rule removed." "debug"
else
    write_log "Running (<=${INSTALL_TIMEOUT}s): brew install $CASK_TOKEN" "run"
    brew_timed install "$CASK_TOKEN"
    INSTALL_EXIT=$?
fi

while IFS= read -r LINE; do [ -n "$LINE" ] && write_log "brew | $LINE" "debug"; done <<< "$INSTALL_OUTPUT"

if [ "$INSTALL_EXIT" = "124" ]; then
    write_log "brew install killed after ${INSTALL_TIMEOUT}s - checking what landed." "warn"
elif [ "$INSTALL_EXIT" -ne 0 ]; then
    write_log "brew install exited $INSTALL_EXIT - checking what landed." "warn"
fi

# ---------------------------[ Verify ]---------------------------
if brew_as_owner list "$KIND_FLAG" "$CASK_TOKEN" >/dev/null 2>&1 && app_is_present; then
    INSTALLED_LINE="$(brew_as_owner list "$KIND_FLAG" --versions "$CASK_TOKEN" 2>/dev/null)"
    write_log "$APP_NAME installed (brew): ${INSTALLED_LINE:-$CASK_TOKEN}" "ok"
    complete_script 0
fi

# Cask: the installer placed the app but brew didn't finalize the Caskroom
# receipt (the classic headless interruption). Reconcile once: close any
# instance the pkg launched, then re-run so brew records it.
if [ "$INSTALL_KIND" = "cask" ] && [ -n "$APP_BUNDLE_PATH" ] && [ -d "$APP_BUNDLE_PATH" ]; then
    write_log "$APP_NAME on disk but not brew-tracked - reconciling once (--adopt)..." "run"
    # pkill takes a regex; escape the path so "C++" or "(Beta)" match literally.
    BUNDLE_PATH_PATTERN="$(printf '%s' "$APP_BUNDLE_PATH" | sed 's/[][\.*^$+?(){}|]/\\&/g')"
    /usr/bin/pkill -f "$BUNDLE_PATH_PATTERN" 2>/dev/null || true
    if setup_sudoers "$BREW_OWNER"; then
        brew_timed install --cask --adopt "$CASK_TOKEN"
        while IFS= read -r LINE; do [ -n "$LINE" ] && write_log "brew | $LINE" "debug"; done <<< "$INSTALL_OUTPUT"
        remove_sudoers
    else
        write_log "sudoers rule failed - reconcile skipped." "warn"
    fi
    if brew_as_owner list --cask "$CASK_TOKEN" >/dev/null 2>&1; then
        INSTALLED_LINE="$(brew_as_owner list --cask --versions "$CASK_TOKEN" 2>/dev/null)"
        write_log "$APP_NAME brew-tracked after reconcile: ${INSTALLED_LINE:-$CASK_TOKEN}" "ok"
        complete_script 0
    fi
    if [ "$REQUIRE_BREW_TRACKING" = "true" ]; then
        write_log "$APP_NAME installed but not brew-tracked - failing so Intune retries (REQUIRE_BREW_TRACKING=true)." "error"
        write_log "update-brewapps only upgrades brew-tracked apps." "info"
        complete_script 1
    fi
    write_log "$APP_NAME installed but not brew-tracked - reporting success (REQUIRE_BREW_TRACKING=false); update-brewapps will not upgrade it." "warn"
    complete_script 0
fi

write_log "$APP_NAME not found after install - see brew output above." "error"
complete_script 1
