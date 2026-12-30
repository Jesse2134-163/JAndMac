#!/bin/bash
# Source this file before building or running adb/gradle by hand:
#   source scripts/env.sh
# It only fills in defaults; anything already exported (JAVA_HOME, ANDROID_HOME) wins.

JANDMAC_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
export JANDMAC_ROOT
export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
export ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT:-$ANDROID_HOME}"

_jandmac_find_jdk() {
    local candidate
    for candidate in \
        "${JAVA_HOME:-}" \
        "$HOME/Library/Android/jdk/"jdk-*/Contents/Home \
        "$HOME/Library/Android/jdk/"*/Contents/Home \
        "/Applications/Android Studio.app/Contents/jbr/Contents/Home" \
        "$(/usr/libexec/java_home -v 17 2>/dev/null || true)" \
        "$(/usr/libexec/java_home 2>/dev/null || true)"; do
        if [ -n "$candidate" ] && [ -x "$candidate/bin/javac" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

if _jandmac_find_jdk >/dev/null 2>&1; then
    export JAVA_HOME="$(_jandmac_find_jdk)"
else
    unset JAVA_HOME
fi
unset -f _jandmac_find_jdk

export PATH="$ANDROID_HOME/platform-tools:$ANDROID_HOME/cmdline-tools/latest/bin:${JAVA_HOME:+$JAVA_HOME/bin:}$PATH"
