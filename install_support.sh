#!/bin/bash
# Shared by the installer and its isolated tests.

write_toggledeck_login_agent() {
    local path="$1" executable="$2"
    cat > "$path" <<'EOF' || return
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.user.toggledeck</string>
    <key>ProgramArguments</key>
    <array><string></string></array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
</dict>
</plist>
EOF
    plutil -replace ProgramArguments.0 -string "$executable" "$path" || return
    plutil -lint "$path"
}

rename_toggledeck_bundle() {
    swift -e '
import Darwin

let paths = CommandLine.arguments
let flags = UInt32(paths[3] == "swap" ? RENAME_SWAP : RENAME_EXCL)
if renamex_np(paths[1], paths[2], flags) != 0 {
  perror("Could not publish the ToggleDeck bundle")
  exit(1)
}
' "$1" "$2" "$3"
}

publish_toggledeck_bundle() {
    local staged="$1" app="$2" backup_root="$3"
    local backup_device app_device backup_dir
    if [ ! -e "$app" ] && [ ! -L "$app" ]; then
        rename_toggledeck_bundle "$staged" "$app" exclusive
        return
    fi
    if [ ! -d "$app" ] || [ -L "$app" ]; then
        printf 'Expected a real app bundle directory at %s\n' "$app" >&2
        return 1
    fi
    mkdir -p "$backup_root" || return
    backup_device=$(stat -Lf '%d' "$backup_root") || return
    app_device=$(stat -Lf '%d' "${app%/*}") || return
    if [ "$backup_device" != "$app_device" ]; then
        backup_root="${app%/*}/.ToggleDeck-backups"
        mkdir -p "$backup_root" || return
    fi
    backup_dir=$(mktemp -d "$backup_root/install-$(date +%Y%m%d-%H%M%S).XXXXXX") || return
    # The backup path is outside the installer's cleanup. Before the exchange it
    # holds the new bundle. After the exchange it holds the previous installation.
    mv "$staged" "$backup_dir/ToggleDeck.app" || return
    if ! rename_toggledeck_bundle "$backup_dir/ToggleDeck.app" "$app" swap; then
        printf 'The bundle at %s was retained. Check the installation at %s.\n' "$backup_dir" "$app" >&2
        return 1
    fi
    printf 'Previous installation saved in %s\n' "$backup_dir"
}
