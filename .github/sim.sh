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
shot() { xcrun simctl io "$D" screenshot --type=jpeg "/tmp/$1.jpg" >/dev/null 2>&1 </dev/null; sips -Z 1000 -s formatOptions 50 "/tmp/$1.jpg" --out "/tmp/$1.s.jpg" >/dev/null 2>&1 </dev/null; base64 -i "/tmp/$1.s.jpg" | tr -d '\n' | fold -w 3000 | sed "s/^/IMG $1 /"; echo; }
case "$ONLY" in *marathon*|*real=*) LIM=19000;; *) LIM=4800;; esac
case "$ONLY" in *flat*) export SIMCTL_CHILD_NT_FLAT=1;; esac      # 不畫首頁地圖：模擬器的繪圖服務偶爾會死掉，App 就整個停住
case "$ONLY" in *heap*) export SIMCTL_CHILD_MallocStackLogging=lite;; esac      # 記下每塊記憶體是誰要的
run() {
  [ -n "$QUICK" ] && export SIMCTL_CHILD_NT_QUICK=1
  [ -n "$ONLY" ] && export SIMCTL_CHILD_NT_ONLY="$ONLY"
  SIMCTL_CHILD_NT_DIR="$PWD/map" perl -e "alarm $LIM; exec @ARGV" xcrun simctl launch --console-pty "$D" $ID "${L[@]}" 2>&1 </dev/null | while IFS= read -r l; do
    l=${l%$'\r'}
    case "$l" in
      "T| HEAP "*) n=${l#T| HEAP }; P=$(pgrep -nx NoodoeTest)
        echo "--- 記憶體 $n $(date +%T)"; sudo vmmap -summary "$P" </dev/null 2>/dev/null | sed -n '/REGION TYPE/,$p' | cut -c1-150 | grep -vE '^ *$' | head -60
        sudo heap -s "$P" </dev/null 2>/dev/null | grep -vE '^ *$' | cut -c1-150 | head -60
        case "$n" in d*) sudo heap -s "$P" </dev/null > "/tmp/hp_$n.txt" 2>/dev/null;; esac
        [ "$n" = d1 ] && python3 .github/heapdiff.py /tmp/hp_d0.txt /tmp/hp_d1.txt
        case "$n" in m*) sudo malloc_history "$P" -allBySize </dev/null > "/tmp/mh_$n.txt" 2>/tmp/mh_err.txt; echo "malloc_history $n $(grep -c 'bytes:' /tmp/mh_$n.txt) 行 $(head -c 200 /tmp/mh_err.txt)";; esac
        [ "$n" = m2 ] && { python3 .github/memdiff.py /tmp/mh_m0.txt /tmp/mh_m1.txt; echo "======== 後半"; python3 .github/memdiff.py /tmp/mh_m1.txt /tmp/mh_m2.txt; sudo leaks "$P" </dev/null 2>/dev/null | cut -c1-200 | grep -vE '^Load|^Binary' | head -50; }
        touch "map/nt_$n.ok";;
      "T| SHOT "*) n=${l#T| SHOT }; shot "$n"; touch "map/nt_$n.ok";;
      "T|"*) echo "$l" | tee -a /tmp/t.txt | cut -c1-1500;;
      [0-9]*" 0x0"*) echo "$l" | cut -c1-200;;      # 卡住或閃退時的位置
      ?*) echo "$l" | cut -c1-300 >> /tmp/other.txt;;
    esac
  done
  echo "=== App 結束，代碼 ${PIPESTATUS[0]}"; date
  if ! tail -2 /tmp/t.txt | grep -q '^T| 完成$'; then   # 沒跑完就不見了：看系統怎麼說
    echo "--- App 最後印的"; tail -60 /tmp/other.txt | cut -c1-260
    echo "--- 系統紀錄"; xcrun simctl spawn "$D" log show --last 3m --style compact --predicate 'eventMessage CONTAINS[c] "noodoetest" AND (eventMessage CONTAINS[c] "exit" OR eventMessage CONTAINS[c] "terminat" OR eventMessage CONTAINS[c] "crash" OR eventMessage CONTAINS[c] "signal" OR eventMessage CONTAINS[c] "kill")' 2>/dev/null | cut -c1-600 | tail -25
    xcrun simctl spawn "$D" log show --last 3m --style compact --predicate 'process == "NoodoeTest" AND (messageType == error OR messageType == fault)' 2>/dev/null | cut -c1-400 | tail -25
  fi
}
touch /tmp/t.txt /tmp/other.txt
( n=0; while :; do sleep 15; n=$((n+1)); { date; vm_stat | head -12; sysctl -n vm.swapusage; df -h / /tmp | tail -2; uptime; ps -Amo rss,pcpu,pid,comm | head -14 | cut -c1-150; echo; tail -6 /tmp/t.txt | cut -c1-200; tail -3 /tmp/other.txt | cut -c1-200; } > /tmp/dg.txt 2>&1
  gh api -X PUT "repos/$GITHUB_REPOSITORY/contents/d/$GITHUB_RUN_ID/$(printf %03d $n).txt" -f message="diag [skip ci]" -f branch=diag-log -f content="$(base64 -i /tmp/dg.txt | tr -d '\n')" --silent >/dev/null 2>&1; done ) &
echo "=== 自動測試"; run
for f in map/out_*.jpg; do n=$(basename "$f" .jpg); base64 -i "$f" | tr -d '\n' | fold -w 3000 | sed "s/^/IMG $n /"; echo; done
echo "=== 重新打開（圖檔已在手機裡）"; LIM=600; run
sleep 3; shot 15home
echo "=== 其他輸出"; grep -vE 'INFO|ExternalAccessory|IAP|IOSurface' /tmp/other.txt | tail -60
sleep 20
for f in $(find ~/Library/Logs/DiagnosticReports ~/Library/Developer/CoreSimulator/Devices/"$D"/data/Library/Logs /Library/Logs/DiagnosticReports -name 'NoodoeTest*' -type f 2>/dev/null | head -3); do echo "=== 閃退 $f"; python3 .github/crash.py "$f"; done
[ "$(grep -c '^T| 完成$' /tmp/t.txt)" = 2 ] && ! grep -q '✗' /tmp/t.txt
