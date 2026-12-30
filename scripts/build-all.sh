#!/bin/bash
# Full local build: signing cert (optional) -> Mac Host -> Android APK -> JAndMac.app bundle.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=env.sh
source "$ROOT/scripts/env.sh"

step() { printf '\n==> %s\n' "$1"; }

step "检查构建工具"
if [ -z "${JAVA_HOME:-}" ] || [ ! -x "$JAVA_HOME/bin/javac" ]; then
    echo "error: JDK 17 not found. Set JAVA_HOME or install Temurin 17." >&2
    exit 1
fi
if [ ! -x "$ANDROID_HOME/platform-tools/adb" ] && ! command -v adb >/dev/null 2>&1; then
    echo "error: adb not found under ANDROID_HOME ($ANDROID_HOME) or PATH." >&2
    exit 1
fi
echo "JAVA_HOME=$JAVA_HOME"
echo "ANDROID_HOME=$ANDROID_HOME"

step "本地签名证书（首次）"
if security find-identity -p codesigning 2>/dev/null | grep -q '"JAndMac Local"'; then
    echo "已存在 JAndMac Local"
else
    if ! bash "$ROOT/scripts/make-signing-cert.sh"; then
        echo "warning: 无法创建 JAndMac Local，将继续使用 ad-hoc 签名（重建后需重新授权）" >&2
    fi
fi

step "1/3 构建 Mac Host"
make -C "$ROOT/host-mac"

step "2/3 构建 Android APK"
cd "$ROOT/client-android"
if [ ! -f local.keystore ]; then
    echo "生成本地签名密钥 local.keystore（alias/password: jandmac）"
    "$JAVA_HOME/bin/keytool" -genkeypair \
        -keystore local.keystore -storepass jandmac -keypass jandmac -alias jandmac \
        -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=JAndMac Local" >/dev/null 2>&1
fi
./gradlew --no-daemon :app:assembleRelease
APK="$ROOT/client-android/app/build/outputs/apk/release/app-release.apk"
if [ ! -f "$APK" ]; then
    echo "error: 未找到 APK 构建产物: $APK" >&2
    exit 1
fi
mkdir -p "$ROOT/build"
cp "$APK" "$ROOT/build/JAndMac.apk"

step "3/3 打包 JAndMac.app"
make -C "$ROOT/gui-mac"

APP="$ROOT/gui-mac/build/JAndMac.app"
if ! codesign --verify --deep --strict "$APP" >/dev/null 2>&1; then
    echo "warning: codesign 校验未通过，请检查签名设置" >&2
fi

# 若已安装到 /Applications，保持副本与最新构建一致（正在运行时需重新打开生效）。
if [ -d "/Applications/JAndMac.app" ]; then
    rm -rf "/Applications/JAndMac.app"
    cp -R "$APP" "/Applications/JAndMac.app"
    echo "已同步到 /Applications/JAndMac.app"
fi

printf '\n构建完成：\n'
printf '  GUI  : %s\n' "$APP"
printf '  Host : %s\n' "$ROOT/host-mac/build/JAndMacHost.app"
printf '  APK  : %s\n' "$ROOT/build/JAndMac.apk"
printf '  启动 : %s/scripts/run.sh\n' "$ROOT"
