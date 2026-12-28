# 台灣離線圖檔（白牌機車）
資料來源：© OpenStreetMap contributors（ODbL 1.0），由 Geofabrik 提供台灣區檔案。GitHub Actions 的 `map` 會自動產生圖檔並檢查。

| 檔案 | 用途 |
|---|---|
| `tw_rules.lua` | 白牌機車規則：國道、快速道路、限 250cc 以上、禁行機車都擋；認得機車道 |
| `extract.py` | 抽出離線搜尋資料（地點、路名、門牌），找出旁邊有機車道的主線 |
| `fixes.tsv` | 自己修正圖上的錯誤：道路編號＋標籤，下次產生圖檔就生效 |
| `fix.py`、`tiles.py` | 套用修正、把有號誌的禁止左轉路口改成兩段式左轉、產生 Valhalla 圖檔 |
| `draw.py` | 產生 `draw.sqlite`：道路、水域、綠地、海岸線切成小格，App 的 `Painter.swift` 用它畫儀表路線圖。改這個檔只會跑 `draw` 工作（約 2 分鐘），不動路線和搜尋 |
| `meta.py` | 產生 `map.json`（日期、大小、檢查碼），App 下載時用 |
| `plan.py` | 算路線和整理轉彎的參考寫法：避開迴轉、併掉快慢車道互換、標出兩段式左轉（App 的 `Router.swift` 照這份寫，兩邊一起改） |
| `lab.py` | 選路試驗：在電腦上比較現在的選路和 1.0.10 要用的選路 B（短程、沒照轉、長途、固定路線）。準備和用法寫在檔案開頭 |
| `show.py` | 畫一張簡單的路線圖（只有線、起終點、路名）。用法寫在檔案開頭 |
| `search.py` | 離線搜尋的參考寫法（App 的 `OfflineSearch.swift` 照這份寫） |
| `check.py` | 檢查固定路線、大橋、全台隨機抽查和搜尋（`routes.tsv`、`search.tsv`） |
| `official.py` | 印出政府的禁行機車、兩段式左轉開放資料，拿來對照 |
