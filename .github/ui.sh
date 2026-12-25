#!/bin/bash
D=$(xcrun simctl list devices available -j | python3 -c "
import json,sys
a=[(('Pro Max' in d['name']),r,d['name'],d['udid']) for r,l in json.load(sys.stdin)['devices'].items() if 'iOS' in r for d in l if 'iPhone' in d['name']]
x=sorted(a)[-1]; print(x[3]); print('模擬器',x[1],x[2],file=sys.stderr)")
X=(-project NoodoeTest.xcodeproj -scheme Taps -configuration Release -derivedDataPath build -skipPackagePluginValidation ARCHS=$(uname -m) CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=- AD_HOC_CODE_SIGNING_ALLOWED=YES)
xcodebuild "${X[@]}" -destination "id=$D" -quiet build-for-testing 2>&1 | grep -E 'error:|warning: unre|FAILED' | head -30
xcrun simctl boot "$D" 2>/dev/null; xcrun simctl bootstatus "$D" -b >/dev/null 2>&1
xcrun simctl location "$D" set 25.0360,121.4500; xcrun simctl status_bar "$D" override --time 9:41
for k in DidShowContinuousPathIntroduction DidShowGestureKeyboardIntroduction; do xcrun simctl spawn "$D" defaults write com.apple.keyboard.preferences $k -bool true; done
rm -rf /tmp/ui; mkdir -p /tmp/ui; touch /tmp/ui/log.txt; chmod -R 777 /tmp/ui
( while [ ! -f /tmp/ui/go ]; do sleep 1; done; sleep 3; echo "開始餵定位，路線 $(wc -l < /tmp/ui/line.txt) 點"; xcrun simctl location "$D" start --speed=13 --interval=1 - < /tmp/ui/line.txt; echo "定位指令代碼 $?" ) &
B=$!
export TEST_RUNNER_NT_OUT=/tmp/ui
( tail -n +1 -F /tmp/ui/log.txt 2>/dev/null | while IFS= read -r l; do echo "$(date +%T) $l"; done ) & Q=$!
xcodebuild "${X[@]}" -destination "id=$D" -parallel-testing-enabled NO -resultBundlePath /tmp/r.xcresult ${TEST:+-only-testing:UITests/Taps/$TEST} test-without-building > /tmp/x.log 2>&1; C=$?
kill $B $Q 2>/dev/null; pkill -f "tail -n +1 -F" 2>/dev/null
echo "=== 紀錄"; cat /tmp/ui/log.txt
echo "=== xcodebuild 代碼 $C"; grep -vE '^T\| ' /tmp/x.log | grep -E "error|Test Case|Executed|failed|crash" | cut -c1-300 | tail -30
[ -f /tmp/ui/stdout.txt ] && { echo "=== App 印的"; grep -aE 'T\| |^[0-9]+ ' /tmp/ui/stdout.txt | cut -c1-170 | head -150; }
[ -f /tmp/ui/app.txt ] && { echo "=== 背景與中斷"; grep -aE '📱|更新空了|重新請系統|⚠️|❌' /tmp/ui/app.txt | cut -c1-160 | tail -40; }
[ -f /tmp/ui/app.txt ] && { echo "=== App 紀錄"; tail -60 /tmp/ui/app.txt | cut -c1-200; }
for f in /tmp/ui/*.jpg; do n=$(basename "$f" .jpg); sips -Z 900 -s formatOptions 45 "$f" --out /tmp/s.jpg >/dev/null 2>&1; base64 -i /tmp/s.jpg | tr -d '\n' | fold -w 3000 | sed "s/^/IMG $n /"; echo; done
for f in $(find ~/Library/Logs/DiagnosticReports -name 'NoodoeTest*' -type f 2>/dev/null | head -2); do echo "=== 閃退 $f"; python3 .github/crash.py "$f"; done
[ $C = 0 ] && [ -s /tmp/ui/log.txt ] && ! grep -q '✗ 找\|^T| ✗' /tmp/ui/log.txt
