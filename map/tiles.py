"""用台灣機車規則產生 Valhalla 圖檔。用法：tiles.py 資料.osm.pbf 輸出資料夾 原版graph.lua"""
import json, os, subprocess, sys, time, valhalla
pbf, out, lua = sys.argv[1:4]; here = os.path.dirname(os.path.abspath(__file__)); os.makedirs(f'{out}/tiles', exist_ok=True)
with open(f'{out}/graph_tw.lua', 'w') as f: f.write(open(lua).read() + '\n' + open(f'{here}/tw_rules.lua').read())
cfg = valhalla.get_config(tile_extract='', tile_dir=f'{out}/tiles'); m = cfg['mjolnir']; m['tile_extract'] = os.path.abspath(f'{out}/tiles.tar')
m['graph_lua_name'] = os.path.abspath(f'{out}/graph_tw.lua'); m['concurrency'] = os.cpu_count()
m['include_pedestrian'] = m['include_bicycle'] = False; m['data_processing']['use_admin_db'] = False
for k in ('admin', 'timezone', 'landmarks', 'transit_dir'): m.pop(k, None)
sl = cfg['service_limits']; sl['trace'].update(max_distance=2000000.0, max_shape=400000); sl['motorcycle'].update(max_distance=2000000.0)
# 原本的上限在長途中段只看大路：宜蘭到台東會繞過武嶺和西部，639 公里；放寬以後 297。App 的 Resources/valhalla.json 也是這樣寫
sl['max_exclude_locations'] = 1000; sl['max_distance_disable_hierarchy_culling'] = 60000
for k in ('unidirectional_astar', 'bidirectional_astar'):
    cfg['thor'][k]['hierarchy_limits'] = {'max_up_transitions': {'1': 4000, '2': 1000}, 'expand_within_distance': {'0': 1e8, '1': 50000, '2': 20000}}
    sl['hierarchy_limits'][k] = {'max_allowed_up_transitions': {'1': 4000, '2': 1000}, 'max_expand_within_distance': {'0': 1e8, '1': 50000, '2': 20000}}
json.dump(cfg, open(f'{out}/valhalla.json', 'w'), indent=1)
def run(*a):
    t = time.time(); r = subprocess.run([sys.executable, '-m', *a], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    print(a[1] if a[0] == 'valhalla' else a[0], f'{time.time()-t:.0f}s 結束碼 {r.returncode}'); 
    if r.returncode or '-v' in sys.argv: print(r.stdout[-3000:]); 
    if r.returncode: sys.exit(1)
run('valhalla', 'valhalla_build_tiles', '-c', f'{out}/valhalla.json', pbf)
run('valhalla.valhalla_build_extract', '-c', f'{out}/valhalla.json', '-O')
print(f'圖檔 {os.path.getsize(out + "/tiles.tar")/1e6:.0f} MB')
