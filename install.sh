#!/bin/sh
#
# KBot installer and updater: builds kbot from source (Studio web bundle
# included) and keeps the installed binary up to date.
#
#   sh install.sh install                 build from source and install
#   sh install.sh install --auto-update   ...and schedule a daily update
#   sh install.sh update                  rebuild only when main has moved
#   sh install.sh uninstall [--auto-update] [--purge]
#
# Layout (override with environment variables):
#   KBOT_HOME      source checkout and build directory (default ~/.kbot)
#   KBOT_BIN_DIR   install target (default ~/.local/bin, /usr/local/bin for root)
#   KBOT_REPO_URL  repository to build from (default the upstream GitHub repo)
#   KBOT_BRANCH    branch to build from (default main)
#
# Scheduled updates run this script's `update` command once a day, using
# launchd on macOS, a systemd user timer on Linux, or cron as a fallback.

set -eu

REPO_URL="${KBOT_REPO_URL:-https://github.com/coreprime/kbot}"
KBOT_HOME="${KBOT_HOME:-$HOME/.kbot}"
KBOT_BRANCH="${KBOT_BRANCH:-main}"
if [ -n "${KBOT_BIN_DIR:-}" ]; then
    BIN_DIR="$KBOT_BIN_DIR"
elif [ "$(id -u)" = "0" ]; then
    BIN_DIR="/usr/local/bin"
else
    BIN_DIR="$HOME/.local/bin"
fi

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
SCRIPT_PATH="$SCRIPT_DIR/$(basename -- "$0")"
QUIET=0
AUTO=0
PURGE=0

info() {
    [ "$QUIET" = "1" ] || printf '==> %s\n' "$*"
}

warn() {
    printf 'warning: %s\n' "$*" >&2
}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<EOF
Usage: sh install.sh <install|update|uninstall> [--auto-update] [--quiet] [--purge]

  install       Build kbot from source and install it to $BIN_DIR.
  update        Fetch the latest source and rebuild only when it changed.
  uninstall     Remove the installed binary (and with --purge the source
                checkout and build directory under $KBOT_HOME).

  --auto-update   install/update: also schedule a daily background update.
                  uninstall: also remove that schedule.
EOF
}

# The source checkout to build from: this script's own repository when
# install.sh is run from inside a kbot clone, else $KBOT_HOME/src.
source_dir() {
    if [ -f "$SCRIPT_DIR/go.mod" ] && [ -d "$SCRIPT_DIR/.git" ]; then
        printf '%s\n' "$SCRIPT_DIR"
    else
        printf '%s\n' "$KBOT_HOME/src"
    fi
}

# fetch_latest SRC: clone or update the checkout to the latest KBOT_BRANCH
# and print the revision that is now checked out.
fetch_latest() {
    src=$1
    if [ ! -d "$src/.git" ]; then
        info "Cloning $REPO_URL into $src ..."
        mkdir -p "$src"
        git clone --depth 1 --branch "$KBOT_BRANCH" "$REPO_URL" "$src"
    else
        if [ -n "$(git -C "$src" status --porcelain)" ]; then
            die "$src has local changes; commit or stash them first, or point KBOT_HOME at a fresh directory."
        fi
        info "Fetching latest $KBOT_BRANCH ..."
        git -C "$src" fetch --depth 1 origin "$KBOT_BRANCH"
        git -C "$src" reset --hard "origin/$KBOT_BRANCH"
    fi
    git -C "$src" rev-parse --short HEAD
}

# build_kbot SRC REV: build the CLI (plus the Studio web bundle when the
# Node toolchain is available) into $KBOT_HOME/build/kbot.
build_kbot() {
    src=$1
    rev=$2
    mkdir -p "$KBOT_HOME/build"
    cd "$src"
    if command -v npm >/dev/null 2>&1 && command -v npx >/dev/null 2>&1; then
        info "Installing the JS workspace (npm install) ..."
        npm install --no-fund --no-audit
        info "Bundling the Studio web app (vite) ..."
        ( cd internal/studio/web && npx vite build )
    else
        warn "npm/npx not found: building without the Studio web bundle (kbot studio will have no UI)."
    fi
    info "Building kbot ($rev) ..."
    CGO_ENABLED=0 go build \
        -ldflags "-X github.com/coreprime/kbot/cmd/kbot/internal/cli.Version=$rev" \
        -o "$KBOT_HOME/build/kbot" ./cmd/kbot
}

install_binary() {
    mkdir -p "$BIN_DIR"
    mv -f "$KBOT_HOME/build/kbot" "$BIN_DIR/kbot"
    info "Installed $BIN_DIR/kbot"
    case ":$PATH:" in
        *":$BIN_DIR:"*) ;;
        *) warn "$BIN_DIR is not on your PATH; add it to your shell profile." ;;
    esac
}

# install_latest: fetch, build when the source moved, install, and record the
# installed revision so that later `update` runs can skip the rebuild.
install_latest() {
    rev=$(fetch_latest "$(source_dir)")
    if [ "$rev" = "$(cat "$KBOT_HOME/installed-rev" 2>/dev/null || true)" ] \
        && [ -x "$BIN_DIR/kbot" ]; then
        info "kbot is already up to date ($rev)."
    else
        build_kbot "$(source_dir)" "$rev"
        install_binary
        echo "$rev" > "$KBOT_HOME/installed-rev"
    fi
}

# --- auto-update schedules ------------------------------------------------

schedule_env() {
    # Environment the scheduled job should run with: the values in effect now,
    # so overrides made at install time survive the schedule.
    printf 'KBOT_HOME=%s\nKBOT_BIN_DIR=%s\nKBOT_REPO_URL=%s\nKBOT_BRANCH=%s\nPATH=%s\n' \
        "$KBOT_HOME" "$BIN_DIR" "$REPO_URL" "$KBOT_BRANCH" "$PATH"
}

schedule_launchd() {
    label="net.coreprime.kbot.update"
    plist="$HOME/Library/LaunchAgents/$label.plist"
    mkdir -p "$HOME/Library/LaunchAgents" "$KBOT_HOME"
    {
        printf '<?xml version="1.0" encoding="UTF-8"?>\n'
        printf '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        printf '<plist version="1.0"><dict>\n'
        printf '<key>Label</key><string>%s</string>\n' "$label"
        printf '<key>ProgramArguments</key><array>\n<string>%s</string>\n<string>update</string>\n<string>--quiet</string>\n</array>\n' "$SCRIPT_PATH"
        printf '<key>StartCalendarInterval</key><dict><key>Hour</key><integer>9</integer><key>Minute</key><integer>0</integer></dict>\n'
        printf '<key>StandardOutPath</key><string>%s/update.log</string>\n' "$KBOT_HOME"
        printf '<key>StandardErrorPath</key><string>%s/update.log</string>\n' "$KBOT_HOME"
        printf '<key>EnvironmentVariables</key><dict>\n'
        schedule_env | while IFS='=' read -r k v; do
            printf '<key>%s</key><string>%s</string>\n' "$k" "$v"
        done
        printf '</dict>\n'
        printf '</dict></plist>\n'
    } > "$plist"
    launchctl bootout "gui/$(id -u)/$label" >/dev/null 2>&1 || true
    launchctl bootstrap "gui/$(id -u)" "$plist" >/dev/null 2>&1 \
        || launchctl load "$plist"
    info "Scheduled daily updates (launchd: $plist, daily 09:00)."
}

unschedule_launchd() {
    plist="$HOME/Library/LaunchAgents/net.coreprime.kbot.update.plist"
    if [ -f "$plist" ]; then
        launchctl bootout "gui/$(id -u)/net.coreprime.kbot.update" >/dev/null 2>&1 \
            || launchctl unload "$plist" >/dev/null 2>&1 || true
        rm -f "$plist"
        info "Removed the launchd update schedule."
    fi
}

schedule_systemd() {
    unit_dir="$HOME/.config/systemd/user"
    mkdir -p "$unit_dir"
    {
        printf '[Unit]\nDescription=KBot source update and rebuild\n\n'
        printf '[Service]\nType=oneshot\n'
        schedule_env | while IFS='=' read -r k v; do
            printf 'Environment=%s=%s\n' "$k" "$v"
        done
        printf 'ExecStart=%s update --quiet\n' "$SCRIPT_PATH"
    } > "$unit_dir/kbot-update.service"
    {
        printf '[Unit]\nDescription=Daily KBot update\n\n'
        printf '[Timer]\nOnCalendar=daily\nPersistent=true\nRandomizedDelaySec=30m\n\n'
        printf '[Install]\nWantedBy=timers.target\n'
    } > "$unit_dir/kbot-update.timer"
    systemctl --user daemon-reload
    systemctl --user enable --now kbot-update.timer
    info "Scheduled daily updates (systemd user timer)."
}

unschedule_systemd() {
    if [ -f "$HOME/.config/systemd/user/kbot-update.timer" ]; then
        systemctl --user disable --now kbot-update.timer >/dev/null 2>&1 || true
        rm -f "$HOME/.config/systemd/user/kbot-update.timer" \
            "$HOME/.config/systemd/user/kbot-update.service"
        systemctl --user daemon-reload
        info "Removed the systemd update schedule."
    fi
}

CRON_MARKER="# kbot auto-update (added by install.sh; edit KBOT_HOME etc. by re-running install.sh --auto-update)"

schedule_cron() {
    {
        crontab -l 2>/dev/null | grep -v -e 'kbot auto-update' -e 'install.sh update --quiet' || true
        printf '%s\n' "$CRON_MARKER"
        printf '%s\n' "0 9 * * * $SCRIPT_PATH update --quiet >> $KBOT_HOME/update.log 2>&1"
    } | crontab -
    info "Scheduled daily updates (cron)."
}

unschedule_cron() {
    crontab -l 2>/dev/null | grep -v -e 'kbot auto-update' -e 'install.sh update --quiet' || true | crontab - || true
}

schedule_updates() {
    case "$(uname -s)" in
        Darwin) schedule_launchd ;;
        Linux)
            if systemctl --user show-environment >/dev/null 2>&1; then
                schedule_systemd
            elif command -v crontab >/dev/null 2>&1; then
                schedule_cron
            else
                warn "No systemd user session or crontab found; run 'sh install.sh update' manually to update."
            fi
            ;;
        *)
            warn "Unsupported platform for auto-update scheduling: $(uname -s)."
            ;;
    esac
}

unschedule_updates() {
    case "$(uname -s)" in
        Darwin)
            unschedule_launchd
            unschedule_cron
            ;;
        Linux)
            unschedule_systemd
            unschedule_cron
            ;;
    esac
}

# --- commands -------------------------------------------------------------

cmd_install() {
    install_latest
    if [ "$AUTO" = "1" ]; then
        schedule_updates
    fi
}

cmd_uninstall() {
    unschedule_updates
    if [ -f "$BIN_DIR/kbot" ]; then
        rm -f "$BIN_DIR/kbot"
        info "Removed $BIN_DIR/kbot"
    else
        info "No installed binary at $BIN_DIR/kbot."
    fi
    rm -f "$KBOT_HOME/installed-rev"
    if [ "$PURGE" = "1" ]; then
        rm -rf "$KBOT_HOME"
        info "Removed $KBOT_HOME (source checkout and build directory)."
    fi
}

main() {
    cmd=${1:-install}
    shift
    while [ $# -gt 0 ]; do
        case "$1" in
            --auto-update) AUTO=1 ;;
            --purge) PURGE=1 ;;
            --quiet) QUIET=1 ;;
            -h|--help) usage; exit 0 ;;
            *) die "unknown option: $1 (try --help)" ;;
        esac
        shift
    done
    case "$cmd" in
        install|update) cmd_install ;;
        uninstall) cmd_uninstall ;;
        -h|--help|help) usage ;;
        *) usage >&2; die "unknown command: $cmd" ;;
    esac
}

main "$@"
