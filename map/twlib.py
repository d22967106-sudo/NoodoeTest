"""共用：文字正規化、機車規則（和 tw_rules.lua 相同，用來獨立檢查）、地點分類"""
import re, unicodedata
from functools import lru_cache
CC = 150
VAR = str.maketrans('臺郷恒巿', '台鄉恆市')
CN = dict(zip('123456789', '一二三四五六七八九'))

@lru_cache(1 << 19)
def norm(s):
    s = unicodedata.normalize('NFKC', s).lower().translate(VAR)
    return re.sub(r'[^0-9a-z\u3400-\u9fff\u3040-\u30ff\uac00-\ud7a3]+', '', s)

@lru_cache(1 << 19)
def norm_addr(s):
    s = unicodedata.normalize('NFKC', s).lower().replace('臺', '台')
    s = re.sub(r'\s+', '', s)
    s = re.sub(r'(?<=\d)(?:之|[‐‑–—−])(?=\d)', '-', s)
    s = re.sub(r'(?<!\d)([1-9])段', lambda m: CN[m.group(1)] + '段', s)
    return s

@lru_cache(1 << 19)
def norm_num(s):
    s = norm_addr(s)
    m = re.match(r'^([^號]+)號(?:之(\d+))?', s)
    if m: s = m.group(1) + ('-' + m.group(2) if m.group(2) else '')
    return s

def cc_rule(v):
    if not v: return None
    v = v.lower()
    if 'cc' not in v and 'displacement' not in v: return None
    m = re.search(r'([<>]=?)\s*(\d+)', v)
    if not m: return None
    n = int(m.group(2))
    hit = {'>=': CC >= n, '>': CC > n, '<=': CC <= n, '<': CC < n}[m.group(1)]
    verb = re.match(r'\s*([a-z]+)\s*@', v)
    if verb and verb.group(1) == 'no': return 'no' if hit else None
    return 'yes' if hit else 'no'

FAST = ('快速道路', '快速公路', '高架道路', '環快'); SIDE = ('側車', '平面', '便道', '輔道', '慢車')
BUS = ('公車專用', '客車專用', '客運專用', '客運車專用', '巴士專用', '計程車專用', '接客專用', '下客專用', '洗車專用')
LANE = ('機車道', '機慢車', '機車專用', '機踏車')
def banned(hw, name, motorroad, mc, cond, mp=''):
    """回傳這條路為什麼不能走；可以走回傳 None"""
    if hw in ('motorway', 'motorway_link'): return '國道'
    if '|' in mp: mp = ''
    if mp in ('designated', 'yes'): return None
    small = cc_rule(cond) or cc_rule(mc)
    if small == 'yes': return None
    if small == 'no': return '限250cc以上'
    if mp == 'no': return '禁行機車'
    if motorroad == 'yes': return '快速公路'
    if cond and re.match(r'\s*no\s*@', cond.lower()) and re.search(r'\d\d:\d\d', cond): return '分時段禁行'
    if any(w in name for w in BUS) and '機車' not in name and '機慢車' not in name: return '大客車等專用道'
    if not mc and any(w in name for w in LANE): return None
    if mc == 'no': return '禁行機車'
    if mc == 'designated': return None
    if hw in ('trunk', 'trunk_link'): return '快速道路等級'
    if any(w in name for w in FAST) and not any(w in name for w in SIDE): return '名稱是快速道路'
    return None
# 道路紀錄 w＝(等級, 名稱, 編號, motorroad, motorcycle, conditional, bridge, tunnel, lanes, 汽車, 長度, moped)
def why(w): return banned(w[0], w[1], w[3], w[4], w[5], w[11])

SKIP_HW = {'bus_stop', 'milestone', 'speed_camera', 'traffic_signals', 'crossing', 'street_lamp', 'platform', 'motorway_junction', 'stop', 'give_way', 'turning_circle', 'elevator', 'emergency_access_point'}
A = {'fuel': ('加油站', 60), 'marketplace': ('市場夜市', 78), 'hospital': ('醫院', 62), 'clinic': ('診所', 35), 'doctors': ('診所', 33), 'dentist': ('診所', 30), 'pharmacy': ('藥局', 38),
     'police': ('警察局', 48), 'fire_station': ('消防隊', 35), 'townhall': ('公所', 58), 'courthouse': ('法院', 45), 'library': ('圖書館', 45), 'university': ('學校', 62), 'college': ('學校', 55), 'school': ('學校', 50), 'kindergarten': ('學校', 28),
     'place_of_worship': ('寺廟教堂', 50), 'restaurant': ('餐廳', 42), 'fast_food': ('餐廳', 42), 'cafe': ('咖啡飲料', 40), 'bar': ('餐廳', 35), 'pub': ('餐廳', 35), 'ice_cream': ('咖啡飲料', 38), 'food_court': ('餐廳', 40),
     'parking': ('停車場', 28), 'motorcycle_parking': ('停車場', 30), 'toilets': ('廁所', 22), 'bank': ('銀行', 32), 'post_office': ('郵局', 38), 'cinema': ('電影院', 48), 'theatre': ('展演', 45), 'arts_centre': ('展演', 45), 'community_centre': ('活動中心', 35),
     'ferry_terminal': ('碼頭', 62), 'bus_station': ('轉運站', 55), 'charging_station': ('充電站', 25), 'grave_yard': ('墓園', 20), 'vehicle_inspection': ('驗車', 30)}
S = {'convenience': ('便利商店', 46), 'supermarket': ('超市', 46), 'mall': ('購物中心', 60), 'department_store': ('購物中心', 60), 'motorcycle': ('機車行', 44), 'motorcycle_repair': ('機車行', 44), 'wholesale': ('賣場', 50)}
T = {'attraction': 66, 'museum': 60, 'viewpoint': 58, 'zoo': 68, 'theme_park': 68, 'aquarium': 68, 'camp_site': 48, 'gallery': 40, 'picnic_site': 40}
P = {'city': 80, 'county': 75, 'town': 74, 'borough': 70, 'suburb': 68, 'district': 68, 'village': 56, 'quarter': 48, 'neighbourhood': 44, 'hamlet': 44, 'locality': 34, 'island': 60, 'islet': 34, 'square': 45}
UNNAMED = {'加油站', '便利商店', '廁所', '警察局', '醫院'}
def station(t):
    """車站：分出台鐵、高鐵、捷運，回傳 (顯示名稱, 搜尋字)"""
    g = t.get; n = g('name') or ''; b = re.sub(r'(火車|捷運|高鐵|臺鐵|台鐵)?車?站$', '', re.sub(r'^(捷運|高鐵|台鐵|臺鐵)', '', n)) or n
    net = ' '.join(g(k) or '' for k in ('network', 'operator', 'name', 'name:en'))
    if '高速' in net or '高鐵' in net or 'High Speed' in net or g('highspeed') == 'yes': return f'高鐵{b}站', [f'高鐵{b}站', f'{b}高鐵站', f'高鐵{b}', f'{b}高鐵']
    if g('station') in ('subway', 'light_rail', 'monorail') or g('subway') == 'yes' or g('light_rail') == 'yes' or '捷運' in net or '輕軌' in net: return f'捷運{b}站', [f'捷運{b}站', f'{b}捷運站', f'捷運{b}', f'{b}站']
    return f'{b}車站', [f'{b}車站', f'{b}火車站', f'台鐵{b}', f'{b}站', b]
def kind_of(t):
    """回傳 (分類, 重要度) 或 None"""
    g = t.get
    if g('railway') in ('station', 'halt') or (g('public_transport') == 'station' and g('train') == 'yes'): return ('車站', 82)
    if g('railway') or g('highway') in SKIP_HW or g('public_transport') or g('power') or g('barrier') or g('traffic_sign'):
        if g('amenity') not in ('bus_station', 'ferry_terminal'): return None
    if g('aeroway') in ('aerodrome', 'terminal'): return ('機場', 80)
    if g('amenity') in A: return A[g('amenity')]
    if g('shop'): return S.get(g('shop'), ('商店', 36))
    if g('tourism') in T: return ('景點', T[g('tourism')])
    if g('tourism') in ('hotel', 'hostel', 'guest_house', 'motel', 'apartment', 'chalet'): return ('住宿', 44)
    if g('natural') in ('peak', 'volcano', 'saddle', 'beach', 'hot_spring', 'cave_entrance', 'cape', 'bay', 'geyser', 'wetland') or g('waterway') in ('waterfall', 'dam'): return ('自然景點', 52)
    if g('natural') == 'water' or g('water'): return ('湖潭', 46)
    if g('leisure') in ('park', 'nature_reserve', 'stadium', 'sports_centre', 'golf_course', 'water_park', 'marina', 'garden', 'resort', 'fishing', 'bathing_place', 'swimming_pool', 'pitch', 'track', 'playground'): return ('公園運動', 46)
    if g('historic'): return ('古蹟', 54)
    if g('place') in P: return ('地名', P[g('place')])
    if g('highway') in ('services', 'rest_area'): return ('休息站', 50)
    if g('office'): return ('機關公司', 52 if g('office') == 'government' else 32)
    if g('healthcare'): return ('診所', 33)
    if g('man_made') in ('lighthouse', 'pier', 'bridge', 'tower', 'works'): return ('設施', 36)
    if g('craft') or g('club') or g('amenity') or g('leisure') or g('tourism'): return ('其他', 28)
    if g('landuse') in ('residential', 'commercial', 'retail', 'industrial', 'cemetery', 'military', 'recreation_ground', 'religious', 'education', 'harbour', 'port'): return ('園區社區', 34)
    if g('boundary') in ('national_park', 'protected_area'): return ('自然景點', 60)
    if g('building'): return ('大樓', 26)
    return None
