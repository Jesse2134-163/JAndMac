#!/bin/bash
# Opens the packaged JAndMac.app (build it first with scripts/build-all.sh).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/gui-mac/build/JAndMac.app"
if [ ! -d "$APP" ]; then
    echo "JAndMac.app 尚未构建：请先运行 $ROOT/scripts/build-all.sh" >&2
    exit 1
fi
open "$APP"
echo "已启动 JAndMac。首次使用请在窗口左侧点击“请求权限”，并为 JAndMac Host 打开屏幕录制与辅助功能。"
