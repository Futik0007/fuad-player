#!/bin/bash
# Fuad iPhone Link — install / update from GitHub. In Terminal:
#   curl -fsSL https://raw.githubusercontent.com/Futik0007/fuad-player/main/iphone-link/install.sh | bash
set -e
BASE="https://raw.githubusercontent.com/Futik0007/fuad-player/main/iphone-link"
DIR="/Library/Application Support/FuadIPhoneLink"
PLIST="/Library/LaunchDaemons/com.fuad.iphonelink.plist"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

echo "Fuad iPhone Link indiriliyor…"
curl -fsSL "$BASE/link.sh" -o "$TMP/link.sh"
curl -fsSL "$BASE/com.fuad.iphonelink.plist" -o "$TMP/com.fuad.iphonelink.plist"
bash -n "$TMP/link.sh"
grep -q '<string>com.fuad.iphonelink</string>' "$TMP/com.fuad.iphonelink.plist"

echo "Kuruluyor. Mac şifren istenecek (yazarken görünmez)."
sudo mkdir -p "$DIR"
sudo install -o root -g wheel -m 755 "$TMP/link.sh" "$DIR/link.sh"
sudo install -o root -g wheel -m 644 "$TMP/com.fuad.iphonelink.plist" "$PLIST"
sudo launchctl bootout system/com.fuad.iphonelink >/dev/null 2>&1 || true
sudo launchctl bootstrap system "$PLIST"
sudo launchctl enable system/com.fuad.iphonelink
sleep 3
if sudo launchctl print system/com.fuad.iphonelink >/dev/null 2>&1; then
    echo ""
    echo "Kuruldu ($(grep -m1 '^# Fuad iPhone Link' "$DIR/link.sh" | sed 's/^# //'))."
    echo "Her dakika arka planda çalışır, Mac yeniden başlayınca da."
    echo "Kayıt: /var/log/fuad-iphone-link.log"
else
    echo "Bir sorun oldu, bu pencerenin ekran görüntüsünü gönder."
    exit 1
fi
