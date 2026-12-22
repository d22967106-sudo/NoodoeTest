# 台灣離線圖檔（白牌機車）
資料來源：© OpenStreetMap contributors（ODbL 1.0），由 Geofabrik 提供台灣區檔案。GitHub Actions 的 `map` 會自動產生圖檔並檢查。

| 檔案 | 用途 |
|---|---|
| `tw_rules.lua` | 白牌機車規則：國道、快速道路、限 250cc 以上、禁行機車都擋；認得機車道 |
| `extract.py` | 抽出離線搜尋資料（地點、路名、門牌），找出旁邊有機車道的主線 |
| `fixes.tsv` | 自己修正圖上的錯誤：道路編號＋標籤，下次產生圖檔就生效 |
| `fix.py`、`tiles.py` | 套用修正、產生 Valhalla 圖檔 |
| `search.py` | 離線搜尋的參考寫法（之後改寫成 Swift） |
| `check.py` | 檢查固定路線、大橋、全台隨機抽查和搜尋（`routes.tsv`、`search.tsv`） |
| `official.py` | 印出政府的禁行機車、兩段式左轉開放資料，拿來對照 |
