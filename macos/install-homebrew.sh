#!/bin/bash

# =============================================================================
# install-homebrew.sh - Homebrew and its dependency for Microsoft Intune (macOS)
# =============================================================================
#
# WHAT THIS DOES (in this order, in ONE script - Intune runs separate shell
# scripts in parallel, so a dependency in another script would race)
#   1. Command Line Tools for Xcode - brew's hard dependency (git, clang).
#      Installed headless through softwareupdate.
#   2. The official Homebrew.pkg from the latest GitHub release, verified by the
#      SHA-256 GitHub publishes for it and by Gatekeeper (unnotarized releases
#      pass only with a valid signature from TRUSTED_TEAM_IDS), then installed
#      for the logged-in user (the pkg refuses root).
#   Exits 0 at once when brew already works, so it is safe to run daily.
#
# SUPPORTED
#   Apple Silicon with macOS 15 or newer - the only target the official pkg has.
#
# DEPLOY IN INTUNE
#   Devices > macOS > Shell scripts > Add
#     Run script as signed-in user : No   (root)
#     Script frequency             : every 1 day   (self-heals; nobody logged in = retry)
#     Max retries                  : 3
#   Apps get macos/check-brew.sh as pre-install script, so they wait for this.
# =============================================================================

# ---------------------------[ Configuration ]---------------------------
RELEASE_API_URL="https://api.github.com/repos/Homebrew/brew/releases/latest"
PKG_ASSET_NAME="Homebrew.pkg"
BREW="/opt/homebrew/bin/brew"
MINIMUM_MACOS_MAJOR=15
# Apple team ids (space separated) allowed to sign a Homebrew.pkg that Gatekeeper
# rejects only as "Unnotarized Developer ID". Empty = never accept an unnotarized pkg.
TRUSTED_TEAM_IDS="927JGANW46"
CLT_TRIGGER_FILE="/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress"
CLT_REGISTER_TIMEOUT=60

# ---------------------------[ Script Name ]---------------------------
SCRIPT_NAME="install-homebrew"
LOG_FILE_NAME="$(date '+%Y-%m-%d').log"

# ---------------------------[ Logging Setup ]---------------------------
LOG=true
LOG_DEBUG=false
LOG_GET=true
LOG_RUN=true
ENABLE_LOG_FILE=true
LOG_FILE_DIRECTORY="/Library/Logs/intune-logs/scripts/app-homebrew"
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
# ---------------------------[ Helpers ]---------------------------
WORK_DIRECTORY=""
cleanup() {
    rm -f "$CLT_TRIGGER_FILE"
    [ -n "$WORK_DIRECTORY" ] && rm -rf "$WORK_DIRECTORY"
}
# Signals exit explicitly (which fires the EXIT trap); a cleanup-only handler would
# swallow the signal and let the run continue.
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
trap 'exit 129' HUP

log_lines() {
    # One log line per line of captured command output.
    local TAG="$1" TEXT="$2"
    while IFS= read -r LINE; do
        [ -n "$LINE" ] && write_log "    | $LINE" "$TAG"
    done <<< "$TEXT"
}

clt_is_installed() {
    # xcode-select -p can answer for a partial install, so check a real tool inside the
    # developer dir. Never /usr/bin/git: that stub exists on every Mac.
    local developer_dir
    developer_dir="$(xcode-select -p 2>/dev/null)" || return 1
    [ -x "$developer_dir/usr/bin/git" ]
}

console_user() {
    # The pkg installs for this user; login window and system accounts do not count.
    local user
    user="$(stat -f%Su /dev/console 2>/dev/null)"
    case "$user" in
        "" | root | loginwindow | _mbsetupuser) return 1 ;;
    esac
    echo "$user"
}

brew_version_as_owner() {
    # brew refuses root, so ask it as the user that owns the prefix.
    local owner owner_home
    owner="$(stat -f%Su "$BREW" 2>/dev/null)" || return 1
    [ -n "$owner" ] && [ "$owner" != "root" ] || return 1
    owner_home="$(dscl . -read "/Users/$owner" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
    [ -d "$owner_home" ] || owner_home="/Users/$owner"
    (cd /tmp && /usr/bin/sudo -u "$owner" HOME="$owner_home" HOMEBREW_NO_AUTO_UPDATE=1 \
        "$BREW" --version 2>/dev/null | head -1)
}

# ---------------------------[ Script Start ]---------------------------
write_log "==================== Start ====================" "start"
write_log "$(hostname) | $SCRIPT_NAME" "info"
write_log "Running as: $(whoami) (uid $(id -u))" "debug"

# ---------------------------[ Platform ]---------------------------
ARCH="$(uname -m)"
MACOS_VERSION="$(sw_vers -productVersion)"
write_log "Platform: macOS $MACOS_VERSION ($ARCH)" "get"
if [ "$ARCH" != "arm64" ] || [ "${MACOS_VERSION%%.*}" -lt "$MINIMUM_MACOS_MAJOR" ]; then
    write_log "Unsupported: Homebrew pkg needs Apple Silicon + macOS $MINIMUM_MACOS_MAJOR+ (found $ARCH, macOS $MACOS_VERSION)." "error"
    complete_script 1
fi

# ---------------------------[ Already installed? ]---------------------------
if clt_is_installed && [ -x "$BREW" ]; then
    INSTALLED_VERSION="$(brew_version_as_owner)"
    if [ -n "$INSTALLED_VERSION" ]; then
        write_log "Command Line Tools and $INSTALLED_VERSION present - nothing to do." "ok"
        complete_script 0
    fi
    write_log "brew at $BREW does not answer - reinstalling." "warn"
fi

# ---------------------------[ 1. Command Line Tools ]---------------------------
if clt_is_installed; then
    write_log "Command Line Tools present at $(xcode-select -p)." "ok"
else
    write_log "Command Line Tools missing." "info"
    # The trigger file makes softwareupdate list the tools without the GUI prompt
    # that xcode-select --install would show.
    touch "$CLT_TRIGGER_FILE"
    # Catalina+ prints "* Label: Command Line Tools for Xcode-16.0"; softwareupdate -i
    # only accepts the bare label, so "Label: " has to go.
    CLT_LABEL="$(softwareupdate -l 2>/dev/null \
        | grep -B1 "Command Line Tools" \
        | awk -F"*" '/\*/ {print $2}' \
        | sed -e 's/^ *//' -e 's/^Label: //' -e 's/[()]//g' \
        | sort -V | tail -n1)"
    if [ -z "$CLT_LABEL" ]; then
        write_log "softwareupdate offers no Command Line Tools (offline, updates deferred, or install running)." "error"
        complete_script 1
    fi

    write_log "Installing $CLT_LABEL via softwareupdate (several minutes)..." "run"
    SOFTWAREUPDATE_OUTPUT="$(softwareupdate -i "$CLT_LABEL" --verbose 2>&1)"
    SOFTWAREUPDATE_EXIT=$?
    rm -f "$CLT_TRIGGER_FILE"
    if [ "$SOFTWAREUPDATE_EXIT" -ne 0 ]; then
        log_lines "error" "$SOFTWAREUPDATE_OUTPUT"
        write_log "softwareupdate exited $SOFTWAREUPDATE_EXIT." "error"
        complete_script 1
    fi
    log_lines "debug" "$SOFTWAREUPDATE_OUTPUT"

    WAITED=0
    until clt_is_installed; do
        if [ "$WAITED" -ge "$CLT_REGISTER_TIMEOUT" ]; then
            write_log "Command Line Tools not registered ${CLT_REGISTER_TIMEOUT}s after install." "error"
            complete_script 1
        fi
        sleep 5
        WAITED=$((WAITED + 5))
    done
    write_log "Command Line Tools installed at $(xcode-select -p)." "ok"
fi

# ---------------------------[ 2. Install user ]---------------------------
INSTALL_USER="$(console_user)"
if [ -z "$INSTALL_USER" ]; then
    write_log "No user logged in - the Homebrew pkg installs for the console user; retry next run." "error"
    complete_script 1
fi
write_log "Install user: $INSTALL_USER" "get"

# ---------------------------[ 3. Download Homebrew.pkg ]---------------------------
WORK_DIRECTORY="$(mktemp -d /tmp/install-homebrew.XXXXXX)" || complete_script 1
RELEASE_JSON="$WORK_DIRECTORY/release.json"
PKG_PATH="$WORK_DIRECTORY/$PKG_ASSET_NAME"

write_log "Looking up the latest Homebrew release on GitHub..." "get"
if ! curl -fsSL --retry 3 -o "$RELEASE_JSON" "$RELEASE_API_URL"; then
    write_log "Release lookup failed: $RELEASE_API_URL" "error"
    complete_script 1
fi

# python3 ships with the Command Line Tools installed above. Prints: tag, url, sha256.
RELEASE_FIELDS="$(RELEASE_JSON="$RELEASE_JSON" ASSET="$PKG_ASSET_NAME" /usr/bin/python3 -I -c '
import json, os, sys
release = json.load(open(os.environ["RELEASE_JSON"]))
for asset in release.get("assets", []):
    if asset.get("name") == os.environ["ASSET"]:
        digest = asset.get("digest") or ""
        if not digest.startswith("sha256:"):
            sys.exit(2)
        print(release.get("tag_name", "?"), asset["browser_download_url"], digest[len("sha256:"):])
        sys.exit(0)
sys.exit(1)
' 2>/dev/null)"
read -r RELEASE_TAG PKG_URL PKG_SHA256 <<< "$RELEASE_FIELDS"
if [ -z "$PKG_URL" ] || [ -z "$PKG_SHA256" ]; then
    write_log "Latest release has no $PKG_ASSET_NAME with a SHA-256 - not installing unverified." "error"
    complete_script 1
fi
write_log "Release $RELEASE_TAG: $PKG_URL" "get"

write_log "Downloading $PKG_ASSET_NAME..." "get"
if ! curl -fsSL --retry 3 -o "$PKG_PATH" "$PKG_URL"; then
    write_log "Download failed: $PKG_URL" "error"
    complete_script 1
fi

# ---------------------------[ 4. Verify ]---------------------------
ACTUAL_SHA256="$(shasum -a 256 "$PKG_PATH" | awk '{print $1}')"
if [ "$ACTUAL_SHA256" != "$PKG_SHA256" ]; then
    write_log "SHA-256 mismatch (expected $PKG_SHA256, got $ACTUAL_SHA256) - not installing." "error"
    complete_script 1
fi
write_log "SHA-256 matches the release." "ok"

# Gatekeeper's install assessment checks the Developer ID signature and notarization.
GATEKEEPER_OUTPUT="$(spctl --assess --type install -vv "$PKG_PATH" 2>&1)"
if [ $? -eq 0 ]; then
    log_lines "debug" "$GATEKEEPER_OUTPUT"
    write_log "Gatekeeper accepts signature and notarization." "ok"
else
    # Homebrew has shipped releases without a notarization ticket. Accept ONLY that
    # one rejection reason, and only when the signature is valid and from a pinned team.
    SIGNATURE_OUTPUT="$(pkgutil --check-signature "$PKG_PATH" 2>&1)"
    SIGNATURE_EXIT=$?
    SIGNER_TEAM_ID="$(printf '%s\n' "$SIGNATURE_OUTPUT" |
        sed -n 's/^ *1\. Developer ID Installer: .*(\([A-Z0-9]\{10\}\))$/\1/p' | head -n 1)"
    if printf '%s\n' "$GATEKEEPER_OUTPUT" | grep -q 'source=Unnotarized Developer ID' &&
        [ "$SIGNATURE_EXIT" -eq 0 ] &&
        printf '%s\n' "$SIGNATURE_OUTPUT" | grep -q 'Status: signed by a developer certificate issued by Apple for distribution' &&
        [ -n "$SIGNER_TEAM_ID" ] &&
        printf ' %s ' "$TRUSTED_TEAM_IDS" | grep -q " $SIGNER_TEAM_ID "; then
        log_lines "debug" "$GATEKEEPER_OUTPUT"
        log_lines "debug" "$SIGNATURE_OUTPUT"
        write_log "$PKG_ASSET_NAME is not notarized; valid Developer ID signature from trusted team $SIGNER_TEAM_ID - continuing." "warn"
    else
        log_lines "error" "$GATEKEEPER_OUTPUT"
        log_lines "error" "$SIGNATURE_OUTPUT"
        write_log "Gatekeeper rejected $PKG_ASSET_NAME (signer team '${SIGNER_TEAM_ID:-none}', trusted: $TRUSTED_TEAM_IDS) - not installing." "error"
        complete_script 1
    fi
fi

# ---------------------------[ 5. Install ]---------------------------
write_log "Installing Homebrew $RELEASE_TAG for $INSTALL_USER..." "run"
INSTALLER_OUTPUT="$(/usr/sbin/installer -pkg "$PKG_PATH" -target / -verboseR 2>&1)"
INSTALLER_EXIT=$?
if [ "$INSTALLER_EXIT" -ne 0 ]; then
    log_lines "error" "$INSTALLER_OUTPUT"
    write_log "installer exited $INSTALLER_EXIT." "error"
    complete_script 1
fi
log_lines "debug" "$INSTALLER_OUTPUT"

# ---------------------------[ 6. Verify brew ]---------------------------
INSTALLED_VERSION="$(brew_version_as_owner)"
if [ -z "$INSTALLED_VERSION" ]; then
    write_log "installer succeeded, but brew does not answer as $(stat -f%Su "$BREW" 2>/dev/null)." "error"
    complete_script 1
fi
write_log "$INSTALLED_VERSION installed for $(stat -f%Su "$BREW")." "ok"
complete_script 0
