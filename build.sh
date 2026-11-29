#!/bin/bash

# Builds the MamboSU manager APK with ksud packed in as lib/<abi>/libksud.so.
#
# Usage:
#   ./build.sh            # manager APK only (packs ksud if target/<triple>/release/ksud exists)
#   ./build.sh ksud       # build ksud for arm64/armv7/x86_64 first, then manager + pack
#   ./build.sh clean
#
# Requirements: JDK 21, Android SDK + NDK (ANDROID_HOME / ANDROID_NDK_HOME).
#               `ksud` additionally needs Rust (rustup) and the Android targets.
# Optional: out/sign.properties (see manager/sign.example.properties); packing needs it.

set -e

_cleanup() {
    local exit_code=$?
    trap - EXIT SIGINT SIGTERM
    if [ $exit_code -ne 0 ]; then
        echo -e "\n\033[31mBuild failed or interrupted, cleaning up background tasks...\033[0m"
        local pids=$(jobs -p)
        if [ -n "$pids" ]; then
            kill $pids 2>/dev/null || true
        fi
        pkill -P $$ 2>/dev/null || true
    fi
    exit $exit_code
}
trap _cleanup EXIT SIGINT SIGTERM

DIR="$(pwd)"
TARGETS="aarch64-linux-android armv7-linux-androideabi x86_64-linux-android"
# Must match manager/app/build.gradle.kts applicationId
export KSU_PACKAGE_NAME="com.rapli.mambosu"

if [ ! -d "out" ]; then
    mkdir out
    echo "*" > out/.gitignore
fi

usage() {
    echo "Usage: $0 [ksud] | [clean]"
    echo "  (no argument)  Build the manager APK; ksud is packed when available"
    echo "  ksud           Build ksud for arm64/armv7/x86_64, then manager + pack"
    echo "  clean          Clean build outputs"
}

BUILD_KSUD=0
case "${1:-}" in
    -h|--help) usage; exit 0;;
    clean)
        rm -rf out/*.apk dist/
        cd manager && ./gradlew clean
        cd "$DIR"
        exit 0
        ;;
    "") ;;
    manager) ;;
    ksud) BUILD_KSUD=1;;
    *)
        echo "Error: unknown argument '$1'"
        usage
        exit 1
        ;;
esac

# Signing key for the manager, optional: without it the APK cannot be packed
if [ -f "out/sign.properties" ]; then
    . out/sign.properties
    export ORG_GRADLE_PROJECT_KEYSTORE_FILE="$KEYSTORE_FILE"
    export ORG_GRADLE_PROJECT_KEYSTORE_PASSWORD="$KEYSTORE_PASSWORD"
    export ORG_GRADLE_PROJECT_KEY_ALIAS="$KEY_ALIAS"
    export ORG_GRADLE_PROJECT_KEY_PASSWORD="$KEY_PASSWORD"
else
    echo "Warning: out/sign.properties not found, the APK will be built unsigned and cannot be packed with ksud"
fi

# Find ndk
if [ -z "$ANDROID_NDK_HOME" ]; then
    SDK_PATH="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
    [ -z "$SDK_PATH" ] && [ -d "$HOME/Library/Android/sdk" ] && SDK_PATH="$HOME/Library/Android/sdk"
    [ -z "$SDK_PATH" ] && [ -d "$HOME/Android/Sdk" ] && SDK_PATH="$HOME/Android/Sdk"
    if [ -z "$SDK_PATH" ]; then
        echo "Error: ANDROID_HOME is not set, please set it to your Android SDK path"
        exit 1
    fi

    if [ ! -d "$SDK_PATH/ndk" ]; then
        echo "Error: NDK not found in $SDK_PATH"
        exit 1
    fi
    LATEST_NDK="$(ls -1 "$SDK_PATH/ndk" | sort -V | tail -n 1)"
    if [ -z "$LATEST_NDK" ]; then
        echo "Error: No NDK found in $SDK_PATH"
        exit 1
    fi
    export ANDROID_NDK_HOME="$SDK_PATH/ndk/$LATEST_NDK"
fi

# ksud
if [ "$BUILD_KSUD" == "1" ]; then
    echo "=== Building ksud ==="
    for triple in $TARGETS; do
        echo "--- $triple"
        rustup target add "$triple"
        (
            source .github/scripts/setup-rust-build.sh "$triple" 26
            cargo build --target "$triple" --release --manifest-path ./userspace/ksud/Cargo.toml
        ) > "out/ksud-${triple}.log" 2>&1 || {
            echo "FAILED: ksud $triple" >&2
            cat "out/ksud-${triple}.log" >&2
            exit 1
        }
    done
fi

echo "=== Building manager ==="
cd "$DIR/manager"
./gradlew assembleRelease
cd "$DIR"

APK_DIR="$DIR/manager/app/build/outputs/apk/release"
rm -f out/*.apk dist/*.apk
mkdir -p dist

MISSING_KSUD=""
for triple in $TARGETS; do
    [ -f "$DIR/target/$triple/release/ksud" ] || MISSING_KSUD="$MISSING_KSUD $triple"
done

if [ -f "repack_apk.py" ] && [ -f "out/sign.properties" ] && [ -z "$MISSING_KSUD" ]; then
    echo "=== Packing ksud into the APK ==="
    python3 repack_apk.py repack \
        -b release \
        -t release \
        -a arm64-v8a \
        -a armeabi-v7a \
        -a x86_64 \
        -K "$KEYSTORE_FILE" \
        -A "$KEY_ALIAS" \
        -P "$KEYSTORE_PASSWORD" \
        -S "$KEY_PASSWORD"
    cp -f dist/*.apk out/
else
    if [ -n "$MISSING_KSUD" ]; then
        echo "Warning: ksud missing for:$MISSING_KSUD, APK will not contain libksud.so"
        echo "         Run './build.sh ksud' to build it, otherwise root features will not work."
    else
        echo "Warning: repack_apk.py or out/sign.properties missing, APK will not contain libksud.so"
    fi
    shopt -s nullglob
    APKS=("$APK_DIR"/*.apk)
    shopt -u nullglob
    if [ ${#APKS[@]} -eq 0 ]; then
        echo "Error: no APK found in $APK_DIR" >&2
        exit 1
    fi
    cp -f "${APKS[@]}" out/
    cp -f "${APKS[@]}" dist/
fi

for apk in out/*.apk; do
    echo "Built: $apk"
done
