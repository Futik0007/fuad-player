#!/bin/bash
# Fuad Mac Remote — remove:
#   curl -fsSL https://raw.githubusercontent.com/Futik0007/fuad-player/main/mac-remote/uninstall.sh | bash
launchctl bootout "gui/$(id -u)/com.fuad.macremote" >/dev/null 2>&1
rm -f "$HOME/Library/LaunchAgents/com.fuad.macremote.plist"
rm -rf "$HOME/Library/Application Support/FuadMacRemote"
echo "Fuad Mac Remote kaldırıldı."
