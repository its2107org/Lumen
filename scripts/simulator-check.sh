#!/bin/bash
# Builds Lumen for the iPhone simulator, checks it against a pretend WiZ light running on this
# machine, and takes screenshots of the main screens in light and dark mode.
set -eo pipefail

UDID=$(xcrun simctl list devices available -j | python3 -c '
import json,sys
d=json.load(sys.stdin)["devices"]
c=[x for r,l in d.items() if "iOS" in r for x in l if x["name"].startswith("iPhone") and "Pro" in x["name"] and "Max" not in x["name"]]
c.sort(key=lambda x:x["name"])
print(c[-1]["udid"])')
echo "Using simulator $UDID"

xcodebuild -project Lumen.xcodeproj -scheme Lumen -configuration Debug -sdk iphonesimulator \
  -destination "id=$UDID" -derivedDataPath build CODE_SIGNING_ALLOWED=NO build 2>&1 | tee build.log | grep -E "error:|warning: unre|BUILD (SUCCEEDED|FAILED)" || true
grep -q "BUILD SUCCEEDED" build.log || { echo "::error::Build failed"; grep -E "error:" build.log | sort -u | head -80; exit 1; }

APP=build/Build/Products/Debug-iphonesimulator/Lumen.app
BID=$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" "$APP/Info.plist")

xcrun simctl boot "$UDID" || true
xcrun simctl bootstatus "$UDID" -b
xcrun simctl status_bar "$UDID" override --time "9:41" --batteryState charged --batteryLevel 100 --cellularBars 4 --wifiBars 3 || true
xcrun simctl install "$UDID" "$APP"
# Allow Apple Home up front, so its permission prompt never covers a screenshot.
xcrun simctl privacy "$UDID" grant homekit "$BID" || true
mkdir -p shots

# 1. End-to-end check against a pretend light.
python3 scripts/fake_bulb.py shots/fake_bulb.log &
BULB=$!
# Four more pretend lights that ignore a third of what they're sent, to test finding and control
# when Wi-Fi is unreliable.
EXTRA=""
for n in 2 3 4 5; do
  sudo ifconfig lo0 alias 127.0.0.$n up
  python3 scripts/fake_bulb.py shots/flaky_bulbs.log 127.0.0.$n a8bb50ffff0$n 0.35 &
  EXTRA="$EXTRA $!"
done
# A light on new firmware (only obeys signed changes) and one that loses half its answers.
sudo ifconfig lo0 alias 127.0.0.6 up
sudo ifconfig lo0 alias 127.0.0.7 up
sudo ifconfig lo0 alias 127.0.0.8 up
python3 scripts/fake_govee.py shots/fake_govee.log 127.0.0.8 &
python3 scripts/fake_bulb.py shots/new_firmware.log 127.0.0.6 a8bb50eeee06 0 00112233445566778899aabbccddeeff 0 &
EXTRA="$EXTRA $!"
python3 scripts/fake_bulb.py shots/new_firmware.log 127.0.0.7 a8bb50eeee07 0.2 00112233445566778899aabbccddeeff 0.5 &
EXTRA="$EXTRA $!"
trap 'kill $BULB $EXTRA 2>/dev/null || true' EXIT
sleep 1
ifconfig | grep "inet " || true
xcrun simctl launch --terminate-running-process "$UDID" "$BID" -LumenSelfTest
for i in $(seq 1 120); do
  DATA=$(xcrun simctl get_app_container "$UDID" "$BID" data)
  [ -f "$DATA/Documents/selftest.json" ] && break
  sleep 2
done
echo "--- What the pretend light was asked ---"
head -40 shots/fake_bulb.log || true
if [ -f "$DATA/Documents/selftest.json" ]; then
  cp "$DATA/Documents/selftest.json" shots/selftest.json
  python3 -m json.tool shots/selftest.json
  python3 -c 'import json,sys
d=json.load(open("shots/selftest.json"))
for p in d.get("problems",[]): print("::error::" + str(p)[:900])
print("::notice::" + json.dumps({k:v for k,v in d.items() if k not in ("problems","found","after")})[:900])' || true
  grep -q '"all passed"' shots/selftest.json || { head -c 3000 shots/fake_bulb.log | tr '\n' '|' | sed 's/^/::notice::bulb log /'; echo; }
  grep -q '"all passed"' shots/selftest.json || { echo "::error::Self-check against the pretend light failed"; exit 1; }
else
  echo "::error::Self-check produced no result"
  exit 1
fi
xcrun simctl terminate "$UDID" "$BID" || true
kill $BULB $EXTRA 2>/dev/null || true

# 2. Screenshots with a pretend home.
shoot() { # name, extra args
  local name=$1; shift
  xcrun simctl launch --terminate-running-process "$UDID" "$BID" "$@"
  sleep 6
  xcrun simctl io "$UDID" screenshot "shots/$name.png"
}
for mode in light dark; do
  xcrun simctl ui "$UDID" appearance $mode
  shoot "home-$mode" -LumenDemo
  shoot "room-$mode" -LumenDemo -LumenDemoRoom
  shoot "colour-$mode" -LumenDemo -LumenDemoColour
  shoot "scenes-$mode" -LumenDemo -LumenDemoScenes
  shoot "mood-$mode" -LumenDemo -LumenDemoMood
  shoot "settings-$mode" -LumenDemo -LumenDemoSettings
  shoot "automations-$mode" -LumenDemo -LumenDemoAutomations
  shoot "check-$mode" -LumenDemo -LumenDemoCheck
  shoot "welcome-$mode" -LumenDemoWelcome
  shoot "widgets-$mode" -LumenDemo -LumenDemoWidgets
  shoot "lightswidget-$mode" -LumenDemo -LumenDemoWidgets -LumenDemoLightsWidget
  shoot "tiles-$mode" -LumenDemo -LumenDemoWidgets -LumenDemoTiles
  shoot "combine-$mode" -LumenDemo -LumenDemoCombine
done
ls -la shots
