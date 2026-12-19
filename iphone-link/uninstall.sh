#!/bin/bash
# Fuad iPhone Link — remove. In Terminal:
#   curl -fsSL https://raw.githubusercontent.com/Futik0007/fuad-player/main/iphone-link/uninstall.sh | bash
echo "Fuad iPhone Link kaldırılıyor (Mac şifren istenecek)."
sudo launchctl bootout system/com.fuad.iphonelink >/dev/null 2>&1
sudo rm -f /Library/LaunchDaemons/com.fuad.iphonelink.plist
sudo rm -rf "/Library/Application Support/FuadIPhoneLink"
sudo rm -f /var/db/fuad-iphone-link.state
echo "Kaldırıldı."
