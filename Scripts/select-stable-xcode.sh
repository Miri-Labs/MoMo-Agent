#!/bin/bash
set -euo pipefail

SDK="${1:?usage: select-stable-xcode.sh <macosx|iphoneos> <min_sdk_major>}"
MIN_MAJOR="${2:?usage: select-stable-xcode.sh <macosx|iphoneos> <min_sdk_major>}"
APPS_DIR="${XCODE_APPS_DIR:-/Applications}"

[[ "$MIN_MAJOR" =~ ^[0-9]+$ ]] || { echo "::error::Invalid minimum SDK major: ${MIN_MAJOR}"; exit 1; }

sw_vers
ls -ld "$APPS_DIR"/Xcode*.app 2>/dev/null || true

LATEST_XCODE="$(
  for app in "$APPS_DIR"/Xcode_*.app; do
    [ -d "$app/Contents/Developer" ] && [ ! -L "$app" ] || continue
    base="${app##*/}"
    [[ "$base" =~ ^Xcode_[0-9]+(\.[0-9]+)*\.app$ ]] || continue
    printf '%s\n' "$app"
  done | LC_ALL=C sort -V | tail -n 1
)"

if [ -z "$LATEST_XCODE" ] && [ -d "$APPS_DIR/Xcode.app/Contents/Developer" ] && [ ! -L "$APPS_DIR/Xcode.app" ]; then
  LATEST_XCODE="$APPS_DIR/Xcode.app"
fi

if [ -z "$LATEST_XCODE" ]; then
  echo "::error::No stable Xcode installation found under ${APPS_DIR}."
  exit 1
fi

echo "Selecting stable Xcode: ${LATEST_XCODE}"
sudo xcode-select -s "$LATEST_XCODE/Contents/Developer"
xcodebuild -version

SDK_VERSION="$(xcodebuild -version -sdk "$SDK" SDKVersion)"
echo "Selected ${SDK} SDK: ${SDK_VERSION}"
if [[ ! "$SDK_VERSION" =~ ^[0-9]+(\.[0-9]+)*$ ]] || [ "${SDK_VERSION%%.*}" -lt "$MIN_MAJOR" ]; then
  echo "::error::${SDK} SDK ${SDK_VERSION:-<empty>} is below required ${MIN_MAJOR}.0."
  exit 1
fi
