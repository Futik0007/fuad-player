#!/bin/bash
# Fuad Sign'ı kurar veya günceller:
#   curl -fsSL https://github.com/Futik0007/fuad-player/releases/download/sideload/install.sh | bash
set -euo pipefail
URL="https://github.com/Futik0007/fuad-player/releases/download/sideload"
DEST="/Applications"; [ -w "$DEST" ] || { DEST="$HOME/Applications"; mkdir -p "$DEST"; }
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
echo "Fuad Sign indiriliyor…"
curl -fsSL "$URL/FuadSign.zip" -o "$W/a.zip"
curl -fsSL "$URL/FuadSign.zip.sha256" -o "$W/sum"
[ "$(shasum -a 256 "$W/a.zip" | cut -d' ' -f1)" = "$(cut -d' ' -f1 "$W/sum")" ] || { echo "✗ İndirilen dosya bozuk, yeniden dene."; exit 1; }
ditto -xk "$W/a.zip" "$W/x"
codesign --verify --deep --strict "$W/x/Fuad Sign.app"
# İmzalama sürüyorsa bitmesini bekle.
for _ in $(seq 60); do pgrep -f "Fuad Sign.app/Contents/Resources/engine.py" >/dev/null || break; sleep 2; done
pkill -x "Fuad Sign" 2>/dev/null || true
sleep 1
rm -rf "$DEST/Fuad Sign.app"
ditto "$W/x/Fuad Sign.app" "$DEST/Fuad Sign.app"
A="$HOME/Library/LaunchAgents/com.futik0007.fuadsign.plist"
# İlk kurulumda "Start at Login" açık; sonradan kapatıldıysa güncelleme yeniden açmaz.
if [ ! -d "$HOME/Library/Application Support/Fuad Sign" ]; then
  mkdir -p "$HOME/Library/LaunchAgents"
  cat > "$A" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>Label</key><string>com.futik0007.fuadsign</string>
<key>ProgramArguments</key><array><string>/usr/bin/open</string><string>-g</string><string>$DEST/Fuad Sign.app</string></array>
<key>RunAtLoad</key><true/></dict></plist>
PL
fi
[ -n "${NO_OPEN:-}" ] || open -g "$DEST/Fuad Sign.app"
echo "✓ Fuad Sign kuruldu. Menü çubuğunda onay işaretli rozet simgesi olarak durur."
