#!/bin/bash
# Checks the local build / runtime environment and prints a compact report.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=env.sh
source "$ROOT/scripts/env.sh"

FAIL=0
WARN=0
ok()   { printf '  [ OK ] %s\n' "$1"; }
warn() { printf '  [WARN] %s\n' "$1"; WARN=$((WARN + 1)); }
bad()  { printf '  [FAIL] %s\n' "$1"; FAIL=$((FAIL + 1)); }

echo "JAndMac 环境检查"
echo "项目目录: $ROOT"

echo
echo "macOS 与编译工具"
MACOS_VER="$(sw_vers -productVersion 2>/dev/null || echo 0)"
MACOS_MAJOR="${MACOS_VER%%.*}"
if [ "${MACOS_MAJOR:-0}" -ge 14 ] 2>/dev/null; then
    ok "macOS ${MACOS_VER}（需要 14+）"
else
    bad "macOS ${MACOS_VER}（需要 14+）"
fi

if command -v swift >/dev/null 2>&1; then
    ok "Swift: $(swift --version 2>&1 | head -1)"
else
    bad "未找到 swift（请安装 Xcode 或 Command Line Tools）"
fi

if command -v xcodebuild >/dev/null 2>&1; then
    DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
    ok "Xcode 工具链: $DEV_DIR"
else
    warn "未找到 xcodebuild（仅有 Command Line Tools 时 SwiftPM 通常仍可构建）"
fi

echo
echo "JDK 与 Android SDK"
if [ -n "${JAVA_HOME:-}" ] && [ -x "$JAVA_HOME/bin/javac" ]; then
    ok "JAVA_HOME=${JAVA_HOME}（$("$JAVA_HOME/bin/java" -version 2>&1 | head -1)）"
else
    bad "未找到 JDK 17（设置 JAVA_HOME，或安装到 ~/Library/Android/jdk/）"
fi

if [ -d "$ANDROID_HOME" ]; then
    ok "ANDROID_HOME=$ANDROID_HOME"
else
    bad "ANDROID_HOME 不存在: $ANDROID_HOME"
fi

if [ -x "$ANDROID_HOME/platform-tools/adb" ] || command -v adb >/dev/null 2>&1; then
    ADB_BIN="$(command -v adb 2>/dev/null || echo "$ANDROID_HOME/platform-tools/adb")"
    ok "adb: $ADB_BIN"
else
    bad "未找到 adb（安装 platform-tools）"
fi

for pkg in "platforms;android-35" "build-tools;35.0.0" "platform-tools"; do
    if [ -d "$ANDROID_HOME/${pkg//;//}" ]; then
        ok "SDK 组件: $pkg"
    else
        warn "SDK 组件可能缺失: ${pkg}（可用 sdkmanager 安装）"
    fi
done

echo
echo "签名证书"
if security find-identity -p codesigning 2>/dev/null | grep -q '"JAndMac Local"'; then
    ok "JAndMac Local 已存在（重建后权限不会丢失）"
else
    warn "尚未创建 JAndMac Local；可运行 scripts/make-signing-cert.sh（否则使用 ad-hoc 签名）"
fi

echo
echo "构建产物"
HOST_APP="$ROOT/host-mac/build/JAndMacHost.app"
APK="$ROOT/client-android/app/build/outputs/apk/release/app-release.apk"
GUI_APP="$ROOT/gui-mac/build/JAndMac.app"
[ -d "$HOST_APP" ] && ok "Host: $HOST_APP" || warn "Host 尚未构建: $HOST_APP"
[ -f "$APK" ]      && ok "APK: $APK"             || warn "APK 尚未构建: $APK"
[ -d "$GUI_APP" ]  && ok "GUI: $GUI_APP"         || warn "GUI 尚未打包: $GUI_APP"

echo
echo "权限与编码器（通过 Host 的 doctor 检查）"
HOST_BIN="$HOST_APP/Contents/MacOS/jandmac"
if [ -x "$HOST_BIN" ]; then
    DOCTOR="$("$HOST_BIN" doctor 2>&1 || true)"
    printf '%s\n' "$DOCTOR" | sed 's/^/  /'
    if ! printf '%s\n' "$DOCTOR" | grep -q '^Screen Recording OK'; then
        warn "尚未授予 JAndMac Host 屏幕录制权限"
    fi
    if ! printf '%s\n' "$DOCTOR" | grep -q '^Accessibility    OK'; then
        warn "尚未授予 JAndMac Host 辅助功能权限（触摸/鼠标注入需要）"
    fi
elif [ -x "$ROOT/host-mac/.build/release/jandmac" ]; then
    "$ROOT/host-mac/.build/release/jandmac" doctor 2>&1 | sed 's/^/  /' || true
else
    warn "Host 尚未构建，跳过 doctor 检查"
fi

echo
echo "连接的 Android 设备"
if command -v adb >/dev/null 2>&1; then
    adb devices 2>&1 | sed 's/^/  /'
fi

echo
if [ "$FAIL" -eq 0 ]; then
    echo "结论：必需项通过（警告 $WARN 项）。"
    exit 0
else
    echo "结论：有 $FAIL 项必需环境缺失（警告 $WARN 项）。"
    exit 1
fi
