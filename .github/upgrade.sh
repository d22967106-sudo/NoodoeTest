#!/bin/bash
# 照使用者的順序升級：舊版下載圖檔、導航到一半被關掉，直接蓋上新版。資料要還在、開得起來、搜尋和導航正常
ID=com.d22967106.noodoetest; OLD=$1; NEW=$2
D=$(xcrun simctl list devices available -j | python3 -c "
import json,sys
a=[(('Pro Max' in d['name']),r,d['name'],d['udid']) for r,l in json.load(sys.stdin)['devices'].items() if 'iOS' in r for d in l if 'iPhone' in d['name']]
x=sorted(a)[-1]; print(x[3]); print('模擬器',x[1],x[2],file=sys.stderr)")
xcrun simctl boot "$D"; xcrun simctl bootstatus "$D" -b >/dev/null 2>&1
xcrun simctl install "$D" "$OLD" || exit 1
xcrun simctl privacy "$D" grant location "$ID"; xcrun simctl privacy "$D" grant location-always "$ID"
xcrun simctl location "$D" set 25.0478,121.5170; xcrun simctl status_bar "$D" override --time 9:41
L=(-AppleLanguages "(zh-Hant-TW)" -AppleLocale zh_TW)
shot() { xcrun simctl io "$D" screenshot --type=jpeg "/tmp/$1.jpg" >/dev/null 2>&1 </dev/null; sips -Z 1000 -s formatOptions 50 "/tmp/$1.jpg" --out "/tmp/$1.s.jpg" >/dev/null 2>&1 </dev/null; base64 -i "/tmp/$1.s.jpg" | tr -d '\n' | fold -w 3000 | sed "s/^/IMG $1 /"; echo; }
run() {      # 最多幾秒
  rm -f map/nt_*.ok
  SIMCTL_CHILD_NT_DIR="$PWD/map" perl -e "alarm $1; exec @ARGV" xcrun simctl launch --console-pty "$D" $ID "${L[@]}" 2>&1 </dev/null | while IFS= read -r l; do
    l=${l%$'\r'}
    case "$l" in
      "T| SHOT "*) n=${l#T| SHOT }; shot "$n"; touch "map/nt_$n.ok";;
      "T|"*) echo "$l" | tee -a /tmp/t.txt | cut -c1-700;;
      [0-9]*" 0x0"*) echo "$l" | cut -c1-200;;      # 卡住或閃退時的位置
      ?*) echo "$l" | cut -c1-300 >> /tmp/other.txt;;
    esac
  done
  echo "=== 停了，代碼 ${PIPESTATUS[0]}"; date
}
look() {     # 手機裡現在有什麼
  local C A; C=$(xcrun simctl get_app_container "$D" $ID data); A=$(xcrun simctl get_app_container "$D" $ID app)
  echo "--- 版本 $(plutil -extract CFBundleShortVersionString raw "$A/Info.plist")"
  find "$C/Library/Application Support" "$C/Documents" -type f -exec stat -f '%z %Sm %N' {} + 2>/dev/null | sed "s|$C/||"
  xcrun simctl spawn "$D" defaults read $ID 2>/dev/null | grep -vE 'Apple|MapKit|GEO|PK|com\.' | cut -c1-200 | head -30
  find "$C" -name 'log*.txt' | while IFS= read -r f; do echo "· ${f#$C/}：$(grep -c . "$f") 行"; head -2 "$f" | cut -c1-140; tail -1 "$f" | cut -c1-140; done
}
echo "=== 舊版用 8 分鐘，導航到一半關掉"; run 480; xcrun simctl terminate "$D" $ID; sleep 3; look
echo "=== 直接蓋上新版"; xcrun simctl install "$D" "$NEW" || exit 1; look
mv /tmp/t.txt /tmp/old.txt; : > /tmp/t.txt
echo "=== 新版第一次打開"; export SIMCTL_CHILD_NT_FLAT=1 SIMCTL_CHILD_NT_ONLY=over;      # NT_FLAT：不畫首頁地圖，模擬器的繪圖服務會自己死掉
 run 300; look
echo "=== 新版用舊版留下的資料跑"; export SIMCTL_CHILD_NT_OVER=1 SIMCTL_CHILD_NT_ONLY=home,drive,miss,park; run 2400
echo "=== 導航中被關掉，再打開"; unset SIMCTL_CHILD_NT_OVER SIMCTL_CHILD_NT_ONLY; run 300; look
sleep 15
for f in $(find ~/Library/Logs/DiagnosticReports ~/Library/Developer/CoreSimulator/Devices/"$D"/data/Library/Logs -name 'NoodoeTest*' -type f 2>/dev/null | head -3); do echo "=== 閃退 $f"; python3 .github/crash.py "$f"; done
echo "=== 完成 $(grep -c '^T| 完成$' /tmp/t.txt) 次（要 3 次），✗ $(grep -c '✗' /tmp/t.txt)"
[ "$(grep -c '^T| 完成$' /tmp/t.txt)" = 3 ] && ! grep -q '✗' /tmp/t.txt
