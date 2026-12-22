#!/bin/bash
# 在模擬 iPhone 上實測：第一次畫面 → 下載圖檔、搜尋、算路線 → 各畫面截圖（印在紀錄，IMG 開頭）
ID=com.d22967106.noodoetest; APP=$1; U=https://github.com/$GITHUB_REPOSITORY/releases/download/map/map.json
for i in $(seq 80); do curl -fsSL -o /tmp/map.json "$U" && break; sleep 15; done; cat /tmp/map.json; echo
D=$(xcrun simctl list devices available -j | python3 -c "
import json,sys
a=[(('Pro Max' in d['name']),r,d['name'],d['udid']) for r,l in json.load(sys.stdin)['devices'].items() if 'iOS' in r for d in l if 'iPhone' in d['name']]
x=sorted(a)[-1]; print(x[3]); print('模擬器',x[1],x[2],file=sys.stderr)")
xcrun simctl boot "$D"; xcrun simctl bootstatus "$D" -b >/dev/null 2>&1
xcrun simctl install "$D" "$APP" || exit 1
xcrun simctl privacy "$D" grant location "$ID"; xcrun simctl privacy "$D" grant location-always "$ID"
xcrun simctl location "$D" set 25.0478,121.5170; xcrun simctl status_bar "$D" override --time 9:41
L=(-AppleLanguages "(zh-Hant-TW)" -AppleLocale zh_TW)
shot() { xcrun simctl io "$D" screenshot --type=jpeg "/tmp/$1.jpg" >/dev/null 2>&1; sips -Z 1000 -s formatOptions 50 "/tmp/$1.jpg" --out "/tmp/$1.s.jpg" >/dev/null 2>&1; base64 -i "/tmp/$1.s.jpg" | tr -d '\n' | fold -w 3000 | sed "s/^/IMG $1 /"; echo; }
ui() { local n=$1 s=$2; shift 2; xcrun simctl terminate "$D" $ID >/dev/null 2>&1; env "$@" xcrun simctl launch "$D" $ID "${L[@]}" >/dev/null || echo "✗ $n 打不開"; sleep "$s"; shot "$n"; }
ui 01first 8 A=1
xcrun simctl terminate "$D" $ID >/dev/null 2>&1
echo "=== 自動測試"
(sleep 7; shot 01down > /tmp/down.txt) &
SIMCTL_CHILD_NT_DIR="$PWD/map" perl -e 'alarm 1200; exec @ARGV' xcrun simctl launch --console-pty "$D" $ID "${L[@]}" 2>&1 | grep -v '^$' | tee /tmp/t.txt | cut -c1-1500
wait; cat /tmp/down.txt
echo "=== 畫面"
ui 02route 14 SIMCTL_CHILD_NT_UI=route
ui 03turn 16 SIMCTL_CHILD_NT_UI=turn
ui 04search 12 SIMCTL_CHILD_NT_UI=search SIMCTL_CHILD_NT_Q=民權西路站
ui 05offline 10 SIMCTL_CHILD_NT_UI=search SIMCTL_CHILD_NT_Q=加油站 SIMCTL_CHILD_NT_OFFLINE=1
ui 06home 8 A=1
ui 07long 14 SIMCTL_CHILD_NT_UI=long
ui 08pick 9 SIMCTL_CHILD_NT_UI=pick
ui 09bridge 12 SIMCTL_CHILD_NT_UI=bridge
ui 10sea 9 SIMCTL_CHILD_NT_UI=sea
for f in $(ls -t ~/Library/Logs/DiagnosticReports/NoodoeTest* 2>/dev/null | head -2); do echo "=== 閃退 $f"; head -c 6000 "$f"; done
sleep 1; grep -q '完成' /tmp/t.txt && ! grep -q '✗' /tmp/t.txt
