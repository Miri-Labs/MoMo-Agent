#!/bin/zsh
# Stage demo files into the simulator app and launch it on a tab.
# usage: launch-phone.sh <udid> <demo-dir> <tab> [lang]
set -e
U=$1; D=$2; TAB=$3; LANGCODE=${4:-zh}
RUN=5F12C378-A804-4E20-A46D-0000000D3E50
APP=com.watchmylife.ios
C=$(xcrun simctl get_app_container $U $APP data)
mkdir -p "$C/Documents"
cp "$D/phone-pairing.json" "$C/Documents/momo-simulator-pairing.json"
cp "$D/showcase-timeline.json" "$C/Documents/momo-showcase-timeline.json"
ONB="$C/Library/Caches/MoMoAgentUITests/$RUN/Library/Application Support/MoMoAgent/MacAgent"
mkdir -p "$ONB"; printf '"completed"' > "$ONB/onboarding.json"
xcrun simctl terminate $U $APP 2>/dev/null || true
if [[ $LANGCODE == en ]]; then L="(en)"; LOC=en_US; else L="(zh-Hans)"; LOC=zh_CN; fi
SIMCTL_CHILD_MOMO_UI_TEST_RUN_ID=$RUN SIMCTL_CHILD_MOMO_UI_TEST_TIMELINE_FIXTURE=showcase \
SIMCTL_CHILD_MOMO_UI_TEST_INITIAL_TAB=$TAB SIMCTL_CHILD_MOMO_UI_TEST_APPEARANCE=light \
SIMCTL_CHILD_MOMO_UI_TEST_WATCH_STATUS=recording \
  xcrun simctl launch $U $APP -AppleLanguages "$L" -AppleLocale $LOC
