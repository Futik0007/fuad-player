#!/bin/bash
# Fuad iPhone Link (v2)
# Runs every minute (launchd). Asks the Mac's iPhone connection service (usbmuxd) which iPhones
# it knows, then really opens a connection to each one (the lockdown service on port 62078, the
# same one Finder and AltServer use). If the phone stays unreachable, usbmuxd is restarted.
#
# v2 — fewer restarts (v1 restarted ~140 times a day):
#   * Grace period: the phone must be missing for 3 minutes before the first restart. Short Wi-Fi
#     gaps (the phone locks, Bonjour refresh) heal on their own.
#   * The back-off (2, 4, 8, 16, then every 30 minutes) only starts over once the phone has been
#     reachable for 15 minutes without a break, so a phone that keeps coming and going is not
#     reset every few minutes.
#   * Never restarts while AltServer is busy (installing / refreshing) or while iPhone Mirroring
#     is open (the phone drops out of the list then, and that's expected).
PATH=/usr/bin:/bin:/usr/sbin:/sbin
SOCK=${FIL_SOCK:-/var/run/usbmuxd}
STATE=${FIL_STATE:-/var/db/fuad-iphone-link.state}
LOG=${FIL_LOG:-/var/log/fuad-iphone-link.log}
GRACE=180     # seconds missing before the first restart
STABLE=900    # seconds reachable before the back-off starts over

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"
    size=$(stat -f%z "$LOG" 2>/dev/null || echo 0)
    if [ "$size" -gt 200000 ]; then
        tail -n 300 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
    fi
}

# 32-bit little-endian number as printf octal escapes
le32() {
    n=$1
    printf '\\%03o\\%03o\\%03o\\%03o' $((n & 255)) $(((n >> 8) & 255)) $(((n >> 16) & 255)) $(((n >> 24) & 255))
}

HEAD='<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict>'
TAIL='<key>ClientVersionString</key><string>fuad-iphone-link</string><key>ProgName</key><string>fuad-iphone-link</string></dict></plist>'

# Sends one usbmuxd request: 16-byte header (length, version 1, type 8 = plist, tag) + XML plist.
# Prints the reply with NUL bytes and whitespace removed.
usbmux() {
    body="$HEAD$1$TAIL"
    len=$(( ${#body} + 16 ))
    { printf "$(le32 $len)$(le32 1)$(le32 8)$(le32 1)"; printf '%s' "$body"; sleep 1; } \
        | nc -U -w 2 "$SOCK" 2>/dev/null | LC_ALL=C tr -d '\000\t\n\r '
}

list_devices() {
    usbmux '<key>MessageType</key><string>ListDevices</string>'
}

# Opens a connection to the phone's lockdown service (port 62078, sent in network byte order).
# Reply "Result" with Number 0 means the phone really answered.
can_connect() {
    reply=$(usbmux "<key>MessageType</key><string>Connect</string><key>DeviceID</key><integer>$1</integer><key>PortNumber</key><integer>32498</integer>")
    printf '%s' "$reply" | grep -q '<key>Number</key><integer>0</integer>'
}

restart_usbmuxd() {
    launchctl kickstart -k system/com.apple.usbmuxd >/dev/null 2>&1 || killall -9 usbmuxd >/dev/null 2>&1
}

# AltServer signing / installing uses the CPU; don't pull the connection away from it then.
altserver_busy() {
    pid=$(pgrep -x AltServer | head -1)
    [ -n "$pid" ] || return 1
    cpu=$(ps -o %cpu= -p "$pid" 2>/dev/null | tr -d ' ')
    [ -n "$cpu" ] && awk -v c="$cpu" 'BEGIN { exit !(c >= 3) }'
}

mirroring_open() {
    pgrep -f 'iPhone Mirroring.app/Contents/MacOS' >/dev/null 2>&1
}

save() { echo "$last $fails $missing $okSince" > "$STATE"; }

now=$(date +%s)
last=0; fails=0; missing=0; okSince=0
if [ -f "$STATE" ]; then
    read -r last fails missing okSince < "$STATE"
fi
last=${last:-0}; fails=${fails:-0}; missing=${missing:-0}; okSince=${okSince:-0}

if [ ! -S "$SOCK" ]; then
    # Service not running at all (rare): start it.
    log "usbmuxd socket missing, restarting"
    restart_usbmuxd
    last=$now; save
    exit 0
fi

devices=$(list_devices)
ids=$(printf '%s' "$devices" | grep -o '<key>DeviceID</key><integer>[0-9]*</integer>' | grep -o '[0-9][0-9]*' | sort -u)

ok=0
for id in $ids; do
    if can_connect "$id"; then ok=1; break; fi
done

if [ "$ok" = "1" ]; then
    changed=0
    if [ "$missing" != "0" ]; then missing=0; changed=1; fi
    if [ "$okSince" = "0" ]; then
        okSince=$now; changed=1
        if [ "$fails" != "0" ]; then log "iPhone reachable again"; fi
    fi
    if [ "$fails" != "0" ] && [ $(( now - okSince )) -ge "$STABLE" ]; then
        fails=0; changed=1
    fi
    if [ "$changed" = "1" ] || [ ! -f "$STATE" ]; then save; fi
    exit 0
fi

# Not reachable
okSince=0
if [ "$missing" = "0" ]; then
    missing=$now; save
    exit 0
fi
if [ $(( now - missing )) -lt "$GRACE" ]; then save; exit 0; fi

if mirroring_open; then save; exit 0; fi
if altserver_busy; then
    log "iPhone unreachable but AltServer is busy, not restarting"
    save
    exit 0
fi

if [ -z "$ids" ]; then why="not listed"; else why="listed but not answering"; fi

# Wait 2, 4, 8, 16, then 30 minutes between resets.
step=$fails
if [ "$step" -gt 4 ]; then step=4; fi
wait=$(( 120 * (1 << step) ))
if [ "$wait" -gt 1800 ]; then wait=1800; fi
if [ $(( now - last )) -lt "$wait" ]; then save; exit 0; fi

log "iPhone $why for $(( (now - missing) / 60 )) min, restarting usbmuxd (try $((fails + 1)))"
restart_usbmuxd
last=$now; fails=$((fails + 1))
save
exit 0
