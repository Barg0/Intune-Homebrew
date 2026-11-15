#!/bin/bash

# =============================================================
# PreInstall_CheckBrew.sh
#
# PURPOSE:
#   Intune pre-install script for all app PKGs (Firefox, Chrome etc.)
#   Blocks the PKG install if Homebrew is not present.
#   Intune will retry the PKG deployment on next check-in.
#
# PASTE INTO:
#   Intune -> Apps -> <AppName>.pkg -> Program -> Pre-install script
# =============================================================

# ---------------------------[ Script Name ]---------------------------
SCRIPT_NAME="check-brew"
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

# =============================================================
# ---------------------------[ Script Start ]---------------------------
# =============================================================
HOSTNAME=$(hostname)
write_log "==================== Start ====================" "start"
write_log "$HOSTNAME | $SCRIPT_NAME" "info"
write_log "Pre-install check: is Homebrew ready for the app pkg?" "info"

# ---------------------------[ Detect Architecture ]---------------------------
ARCH=$(uname -m)

if [ "$ARCH" = "arm64" ]; then
    BREW_PATH="/opt/homebrew/bin/brew"
else
    BREW_PATH="/usr/local/bin/brew"
fi

write_log "Architecture: $ARCH | brew: $BREW_PATH" "get"

# ---------------------------[ Check Homebrew ]---------------------------
if [ ! -x "$BREW_PATH" ]; then
    write_log "Homebrew missing at $BREW_PATH - app install blocked." "error"
    write_log "Homebrew comes from the App - Homebrew script; Intune retries on the next check-in." "info"
    complete_script 1
fi

# Run brew the way the app pkg will: as the user who owns the prefix, not the console
# user (may differ, or be root at the login window - brew refuses root).
BREW_OWNER="$(stat -f%Su "$BREW_PATH")"
if [ -z "$BREW_OWNER" ] || [ "$BREW_OWNER" = "root" ]; then
    write_log "Homebrew owned by '$BREW_OWNER' (brew refuses root) - app install blocked." "error"
    complete_script 1
fi
BREW_OWNER_HOME="$(dscl . -read "/Users/$BREW_OWNER" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
[ -d "$BREW_OWNER_HOME" ] || BREW_OWNER_HOME="/Users/$BREW_OWNER"
write_log "Homebrew owner: $BREW_OWNER" "get"

BREW_VERSION=$(cd /tmp && /usr/bin/sudo -u "$BREW_OWNER" HOME="$BREW_OWNER_HOME" HOMEBREW_NO_AUTO_UPDATE=1 \
    "$BREW_PATH" --version 2>/dev/null | head -1)

if [ -z "$BREW_VERSION" ]; then
    write_log "brew --version fails as $BREW_OWNER - app install blocked (broken install or permissions)." "error"
    complete_script 1
fi

write_log "$BREW_VERSION ready - app install can proceed." "ok"

complete_script 0
