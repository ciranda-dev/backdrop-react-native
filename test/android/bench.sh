#!/bin/sh
# Builds test/android/bench.c with the NDK and runs it on the connected device or emulator:
# the Android engine's milliseconds per frame on synthetic frames, no app needed.
# Needs ANDROID_HOME (an NDK r27 under it) and the LiteRT AAR's arm64 library (unpacked by
# android/build.gradle into android/build, or pass LITERT_DIR=<an unpacked litert-1.4.2.aar>).
set -e
cd "$(dirname "$0")/../.."
NDK=${ANDROID_NDK:-$(ls -d "$ANDROID_HOME"/ndk/* | tail -1)}
HOST=$(ls "$NDK/toolchains/llvm/prebuilt")
LITERT_DIR=${LITERT_DIR:?set LITERT_DIR to an unpacked litert-1.4.2.aar}
OUT=$(mktemp -d)
"$NDK/toolchains/llvm/prebuilt/$HOST/bin/aarch64-linux-android24-clang" -O3 -std=c11 -fPIE -pie \
  -I"$LITERT_DIR/headers" -o "$OUT/bench" test/android/bench.c android/src/main/cpp/backdrop.c \
  -ljnigraphics -ldl -lm -Wl,-z,max-page-size=16384
adb shell mkdir -p /data/local/tmp/backdrop
adb push "$OUT/bench" "$LITERT_DIR/jni/arm64-v8a/libtensorflowlite_jni.so" assets/models/selfie_segmentation.tflite /data/local/tmp/backdrop/
adb shell "cd /data/local/tmp/backdrop && chmod +x bench && LD_LIBRARY_PATH=. ./bench selfie_segmentation.tflite ${WIDTH:-360} ${HEIGHT:-640} ${FRAMES:-100}"
