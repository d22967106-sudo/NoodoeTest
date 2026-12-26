// 轉彎圖的畫圖核心（C++，手機和測試電腦跑同一份程式）。畫法：照原廠的比例，路形照實畫，規則見專案文件「Noodoe導航圖畫法」
#ifndef NT_TURN_H
#define NT_TURN_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/// 0.01 度一格的資料（解壓縮後）：road＝帶屬性的道路（map/road.py），area＝水域和綠地
typedef struct { const uint8_t *road; int32_t road_n; const uint8_t *area; int32_t area_n; int32_t row, col; } nt_cell;
typedef struct {
    const nt_cell *cells; int32_t cell_n;
    const double *route; int32_t route_n;   // 轉彎點前 400 公尺到後 500 公尺，緯度、經度
    double lat, lon;                        // 轉彎點
    const double *more; int32_t more_n;     // 連在一起的彎（最後一個是要指到的地方）；圓環是繞過去的幾個點和出口
    double up;                              // 圖的上方是哪個方向（度）
    int32_t ring, night, arrow;             // 圓環；晚上；要不要畫箭頭（目的地、中繼點不畫）
    double end;                             // 轉彎點之後路線還剩幾公尺（快到了就把箭頭畫完整）
} nt_turn;
enum { NT_SIDE = 265 };
/// 畫一張 265×265 RGBA。place＝轉彎點、要指到的地方、目的地在圖上的位置（x, y ×3）。回傳 0＝成功
int32_t nt_draw(const nt_turn *t, uint8_t *rgba, double *place);
/// 壓成 PNG，超過 limit 就把邊緣漸層的顏色併少一點；回傳大小，-1＝放不下
int32_t nt_png(const uint8_t *rgba, int32_t w, int32_t h, int32_t limit, uint8_t *out, int32_t cap);
/// 這張圖看得到多遠（公尺），用來決定要讀哪些格子
double nt_reach(void);
#ifdef __cplusplus
}
#endif
#endif
