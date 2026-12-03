#!/bin/bash
#
# Install or update the daily citation update on this Mac:
#
#   scripts/install-local-update.sh              # install, or update after editing
#   scripts/install-local-update.sh --uninstall  # stop and remove the schedule
#
# Sets up ~/Library/Application Support/index-update with a clone of this
# repository, a virtualenv with the pinned requirements and a copy of
# scripts/local-update.sh, then has launchd run it every day. A launchd agent
# rather than cron: it runs in your login session, where the keychain entry
# that decrypts Chrome's cookies is available, and a run missed while the Mac
# was asleep happens on wake.
#
#   launchctl kickstart gui/$(id -u)/com.github.trvrb.index-update   # run now
#   tail -f ~/Library/Logs/index-update.log                          # watch it

set -euo pipefail

LABEL="com.github.trvrb.index-update"
HOUR=10  # local time
MINUTE=17

APP_DIR="$HOME/Library/Application Support/index-update"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/index-update.log"
DOMAIN="gui/$(id -u)"
SOURCE="$(cd "$(dirname "$0")/.." && pwd)"

unload() {
    launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
    # bootout returns before the job is gone, and bootstrap fails until it is
    while launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; do
        sleep 0.2
    done
}

if [ "${1:-}" = "--uninstall" ]; then
    unload
    rm -f "$PLIST"
    echo "Removed the schedule. Delete $APP_DIR to remove the clone and virtualenv."
    exit 0
fi

mkdir -p "$APP_DIR" "$(dirname "$PLIST")" "$(dirname "$LOG")"

if [ ! -d "$APP_DIR/repo/.git" ]; then
    echo "Cloning into $APP_DIR/repo"
    git clone -q "$(git -C "$SOURCE" remote get-url origin)" "$APP_DIR/repo"
fi
git -C "$APP_DIR/repo" fetch -q origin main
git -C "$APP_DIR/repo" checkout -q -f -B main origin/main

# The job can't rely on your global git config (see local-update.sh), so the
# clone carries the identity its commits are made with
for key in user.name user.email; do
    value=$(git -C "$SOURCE" config "$key") || { echo "Set git's $key before installing" >&2; exit 1; }
    git -C "$APP_DIR/repo" config "$key" "$value"
done

echo "Installing requirements"
python3 -m venv "$APP_DIR/venv"
"$APP_DIR/venv/bin/pip" install -q --disable-pip-version-check \
    -r "$APP_DIR/repo/requirements.txt" -c "$APP_DIR/repo/.github/constraints.txt"

install -m 755 "$SOURCE/scripts/local-update.sh" "$APP_DIR/update.sh"

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$APP_DIR/update.sh</string>
    </array>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>$HOUR</integer>
        <key>Minute</key>
        <integer>$MINUTE</integer>
    </dict>
    <key>StandardOutPath</key>
    <string>$LOG</string>
    <key>StandardErrorPath</key>
    <string>$LOG</string>
</dict>
</plist>
EOF

unload
launchctl bootstrap "$DOMAIN" "$PLIST"

printf 'Scheduled %s daily at %02d:%02d; output goes to %s\n' "$LABEL" "$HOUR" "$MINUTE" "$LOG"
