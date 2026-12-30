#!/bin/bash
# Fallback cleanup: quits the GUI if running, stops leftover Host processes (SIGINT lets the host
# remove its virtual display), then removes the reverse port and stops the phone activity.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=env.sh
source "$ROOT/scripts/env.sh"

APP_PROC="JAndMac.app/Contents/MacOS/JAndMacGUI"
if pgrep -f "$APP_PROC" >/dev/null 2>&1; then
    echo "正在退出 JAndMac..."
    osascript -e 'tell application id "dev.jandmac.gui" to quit' >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        pgrep -f "$APP_PROC" >/dev/null 2>&1 || break
        sleep 0.3
    done
    if pgrep -f "$APP_PROC" >/dev/null 2>&1; then
        pkill -TERM -f "$APP_PROC" 2>/dev/null || true
    fi
fi

HOST_PATTERN="JAndMacHost.app/Contents/MacOS/jandmac run"
if pgrep -f "$HOST_PATTERN" >/dev/null 2>&1; then
    echo "正在停止残留的 JAndMac Host..."
    pkill -INT -f "$HOST_PATTERN" 2>/dev/null || true
    sleep 1.2
    pgrep -f "$HOST_PATTERN" >/dev/null 2>&1 && pkill -TERM -f "$HOST_PATTERN" 2>/dev/null || true
fi

if command -v adb >/dev/null 2>&1; then
    for serial in $(adb devices 2>/dev/null | awk 'NR>1 && $2=="device" {print $1}'); do
        adb -s "$serial" shell am force-stop dev.jandmac >/dev/null 2>&1 || true
        adb -s "$serial" reverse --remove tcp:27183 >/dev/null 2>&1 || true
    done
fi
echo "清理完成。"
