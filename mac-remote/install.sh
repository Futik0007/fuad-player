#!/bin/bash
# Fuad Mac Remote — install / update. In Terminal (no password needed):
#   curl -fsSL https://raw.githubusercontent.com/Futik0007/fuad-player/main/mac-remote/install.sh | bash
set -e
BIN_URL="https://github.com/Futik0007/fuad-player/releases/download/mac-remote/fuad-mac-remote"
DIR="$HOME/Library/Application Support/FuadMacRemote"
AGENTS="$HOME/Library/LaunchAgents"
PLIST="$AGENTS/com.fuad.macremote.plist"
LABEL="com.fuad.macremote"
mkdir -p "$DIR" "$AGENTS"

echo "Fuad Mac Remote indiriliyor…"
curl -fsSL "$BIN_URL" -o "$DIR/fuad-mac-remote.new"
chmod 755 "$DIR/fuad-mac-remote.new"
mv -f "$DIR/fuad-mac-remote.new" "$DIR/fuad-mac-remote"

cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key><array><string>$DIR/fuad-mac-remote</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ProcessType</key><string>Background</string>
    <key>StandardOutPath</key><string>$HOME/Library/Logs/fuad-mac-remote.log</string>
    <key>StandardErrorPath</key><string>$HOME/Library/Logs/fuad-mac-remote.log</string>
</dict>
</plist>
PLIST

launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
sleep 2
if launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
    echo ""
    echo "Kuruldu. Mac açıldığında arka planda kendiliğinden çalışır."
    echo "macOS \"yerel ağdaki aygıtları bulma\" izni sorarsa İzin Ver'e bas."
    echo "Kayıt: ~/Library/Logs/fuad-mac-remote.log"
    tail -n 2 "$HOME/Library/Logs/fuad-mac-remote.log" 2>/dev/null || true
else
    echo "Bir sorun oldu, bu pencerenin ekran görüntüsünü gönder."
    exit 1
fi
