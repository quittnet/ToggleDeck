#!/bin/bash
# Stops ToggleDeck. Pass --disable-login-item to also stop it starting at login.
set -e

for arg in "$@"; do
    if [ "$arg" = "--disable-login-item" ]; then
        launchctl bootout "gui/$(id -u)/com.user.toggledeck" 2>/dev/null || true
        rm -f "$HOME/Library/LaunchAgents/com.user.toggledeck.plist"
        echo "Login item removed."
    fi
done

process_uid="$(id -u)"
toggledeck_is_running() {
    local status=0
    pgrep -u "$process_uid" -x ToggleDeck >/dev/null || status=$?
    case "$status" in
        0|1) return "$status" ;;
        *) echo "Could not check whether ToggleDeck is running." >&2; exit "$status" ;;
    esac
}
if ! toggledeck_is_running; then
    echo "ToggleDeck was not running."
    exit 0
fi

pkill -u "$process_uid" -x ToggleDeck 2>/dev/null || true
# Wait for SIGTERM to take effect before a caller replaces or reopens the bundle.
for _ in $(seq 1 100); do
    toggledeck_is_running || break
    sleep 0.1
done
if toggledeck_is_running; then
    echo "ToggleDeck is still running. Quit the app and try again." >&2
    exit 1
fi
echo "ToggleDeck stopped."
