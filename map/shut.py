"""封閉判斷的參考寫法，Sources/Roads.swift 照它寫，兩邊要一起改。用法：python3 map/shut.py（跑 map/pbs.json、pbs2.json、control.kml 的真實內容）
看四件事：過不過得去、每天幾點到幾點封、只封哪一個方向、哪幾天封。看不懂時段就當成整天，照舊問車主"""
import re,json,os,datetime as dt
COND='不排除|必要時|如遇|若遇|遇颱風|視現場|視邊坡|視天候|得視|除警消'
SHUT='全車道|全線封閉|全橋封閉|全橋|封閉全|封閉雙向|雙向車道封閉|南北向車道|東西向車道|雙向封閉|道路封閉|封閉道路|路段封閉|封路|夜間封閉|預警性[^,]{0,4}封閉|禁止人車通行|不開放通行|交通中斷|道路中斷|無法通行|阻斷|(?:雙向|全線|道路|交通|路段)不通|全面封閉|全封閉|暫時封閉|禁止通行|只出不進'
LANE='一車道|1車道|外車道|內車道|外側|內側|慢車道|路肩|匝道|單向|單線|入口|出口|引道|緊急車道|專用道|路口|禁止通行大|(?:大型|貨|客|聯結|砂石)車[^,]{0,4}禁止通行'
SIDE='北上|北向|西行|西向|逆向|南下|南向|東行|東向|順向'      # 里程往南、往東變大
UP='南下|南向|東行|東向|順向'
SHARE='調撥|單線雙向|雙向輪放|雙向通行|各一車道'                 # 封一邊、另一邊兩個方向輪流走
T=r'(凌晨|清晨|上午|早上|中午|下午|傍晚|晚上|晚間|夜間|每晚)?(\d{1,2})(?::(\d{2})|[時點](?:(\d{2})分?)?)'
SPAN=re.compile(T+r'起?(?:至至|至|~|-|到)(翌日|隔日|隔天|次日|當日)?'+T)
DATE=re.compile(r'(?:(\d{3})年)?(\d{1,2})月(\d{1,2})日(?:(?:至|~|-)(\d{1,2})日)?|(\d{3})/(\d{1,2})/(\d{1,2})')
OPENS=re.compile(r'^(?:\(.\))?當?日?(?:起|(?:上午|下午|晚上|晚間)?\d{1,2}(?:[時點](?:\d{1,2}分)?|:\d\d)起)')
SAMEDAY=re.compile(r'^(?:\(.\))?當?日?(?:上午|下午|晚上|晚間)?\d{1,2}(?:[時點](?:\d{1,2}分)?|:\d\d)起?(?:至|~|-)(翌日|隔日|隔天|次日)?(?:上午|下午|晚上|晚間)?\d{1,2}(?:[時點:])')
NEXT=re.compile(r'^(?:\(.\))?當?日?(?:上午|下午|晚上|晚間)?\d{1,2}(?:[時點](?:\d{1,2}分)?|:\d\d)起?(?:至|~|-)(\d{1,2})日')
OFF=re.compile(r'每[週周](?:星期)?([一二三四五六日天、及和與週周星期]+?)(?:管制)?不開放')
DAY=1440
def half(s): return re.sub(r'<br\s*/?>','\n',''.join(chr(ord(c)-0xFEE0) if 0xFF01<=ord(c)<=0xFF5E else c for c in s)).replace('\u3000',' ').strip()
def clock(w,h,a,b):
    h=int(h); m=int(a or b or 0)
    if w in('下午','傍晚','晚上','晚間','夜間','每晚') and h<12 and not(w!='下午' and h<5): h+=12
    return min(DAY,h*60+m)
def minus(l):
    """一天裡扣掉這些時段剩下的。時段可以跨過半夜"""
    on=[True]*DAY
    for a,b in l:
        for i in range(a,b if b>a else b+DAY): on[i%DAY]=False
    return on
def hours(t):
    """每天封的時段 [(幾分, 幾分)]，跨過半夜的後面比前面小；看不懂回 []"""
    shut,free,other=[],[],[]
    for s in re.split('[。;\n]',t):
        if s.startswith('放行時段'): continue
        for m in SPAN.finditer(s):
            a,b=clock(*m.groups()[:4]),clock(*m.groups()[5:9])
            if m.group(1) and not m.group(6) and not m.group(5) and b<=a and b+720<DAY: b+=720 if b+720>a else 0
            if a==b: continue
            pre=re.split('[,(]',s[:m.start()])[-1]; post=re.split('[,(]',s[m.end():].lstrip(')'))[0]; w=pre+post
            if '放行' in w or '車輛淨空' in w or '不管制' in w: continue
            if re.search('封閉|封路|關閉',w): shut.append((a,b))
            elif re.search('通行|開放|進入',w) and '管制' not in post: free.append((a,b))
            else: other.append((a,b))
    if not shut and not free: shut=other
    if not shut and not free: return []
    on=[False]*DAY
    if free: on=minus(free)
    for a,b in shut:
        for i in range(a,b if b>a else b+DAY): on[i%DAY]=True
    if all(on) or not any(on): return []
    o=[]
    for i in range(DAY):
        if on[i] and not on[i-1]:
            j=i
            while on[j%DAY]: j+=1
            o.append((i,j%DAY))
    return o
def days(t):
    """整天不開放的星期幾（一＝0）"""
    o=set()
    for m in OFF.finditer(t):
        if '至' in m.group(1): continue
        o|={'一二三四五六日'.index('日' if c=='天' else c) for c in m.group(1) if c in '一二三四五六日天'}
    return o
def dates(t,year,month):
    o=[]; y=year
    for m in DATE.finditer(t):
        g=[int(x) if x else None for x in m.groups()]
        try:
            if g[4]: y=g[4]+1911; o.append((dt.date(y,g[5],g[6]),False)); continue
            if g[0]: y=g[0]+1911
            elif not o and g[1]<month-6: y=year+1
            x=dt.date(y,g[1],g[2]); rest=t[m.end():]; z=SAMEDAY.match(rest) if not g[3] else None
            o.append((x,g[3] is None and (m.start()>0 and t[m.start()-1]=='自' or bool(OPENS.match(rest)))))
            if z: o.append((x+dt.timedelta(1 if z.group(1) else 0),False))
            z=NEXT.match(rest) if not g[3] else None
            if z: o.append((dt.date(y,g[1],int(z[1])),False))
            if g[3]: o.append((dt.date(y,g[1],g[3]),False))
        except ValueError: pass
    return o
def judge(t):
    """(2 過不去／1 等放行／0 不管, 方向 0 兩邊 1 往南往東 -1 往北往西, 封閉的那幾句)"""
    strong=timed=False; word=''; way=set()
    for s in re.split('[。;\n]',t):
        skip=False; single='單線' in s; share=bool(re.search(SHARE,s))
        for c in s.split(','):
            if re.search(COND,c): skip=True
            if skip: continue
            c1=re.sub('南北向|東西向|南北雙向|東西雙向','雙向',c); side=re.findall(SIDE,c1); one=len({bool(re.search(UP,x)) for x in side})==1 and '雙向' not in c1 and '封閉' in c
            if re.search(LANE,c): pass
            elif one and re.search('('+SIDE+').{0,3}(車道|線)?.{0,6}封閉|封閉.{0,8}('+SIDE+')',c):
                if not share: strong=True; word+=c+'|'; way.add(1 if re.search(UP,side[0]) else -1)
            elif re.search(SHUT,c):
                if re.search('管制通行|放行',c) and '道路封閉管制' not in c: timed=True
                elif '封閉' in c or not re.search('進行.{0,14}(工程|清理|作業)|於全車道',c): strong=True; word+=c+'|'; way.add(0)
            if not single and '放行' in c or '開放時段' in c or '開放通行時間' in c: timed=True
    if re.search('調撥|單線雙向',t) and not re.search('夜間|預警',word): strong=False
    return (2 if strong else 1 if timed else 0), (way.pop() if len(way)==1 else 0), word
WORK='工程|施工|作業|刨|銑|修復|修護|整修|重鋪|挖掘|管線|鋪設|封閉'
IDLE='已排除|高乘載|無佔用車道|未佔用車道'
TIDY='綠美化|路容|割草|垃圾|清洗|巡查|修剪'       # 例行整理，沒封車道就不列
NEAR='('+SIDE+')(?:車道|線)?[^,。;\n]{0,6}封閉|封閉[^,。;\n]{0,8}?('+SIDE+')'
def work(t):
    """過得去、但有施工或封一部分的，寫成一句；不用通知的回 None（12/29 他說「有封路施工，單向也通知」）"""
    if not re.search(WORK,t) or re.search(IDLE,t): return None
    side={a or b for a,b in re.findall(NEAR,t)}
    if side: return ('只封'+side.pop() if len(side)==1 else '封一邊')+('，借對向車道走' if re.search(SHARE,t) else '')
    if re.search('單線|輪放',t): return '單線輪流通行'
    if '單向' in t and re.search(SHARE,t): return '封一邊，借對向車道走'
    if re.search(TIDY,t) and '封閉' not in t: return None
    if re.search('機車道|機慢車|機踏車',t): return '機車道施工'
    if re.search('(?:外側|內側|內外|慢|外|內|一|1|單|部分|中間)車道|車道縮減|車道封閉|封閉車道',t): return '封部分車道'
    if re.search('路肩|分隔島|安全島|停靠避車彎',t): return None
    return '施工管制'
def pbs(r,today):
    t=half(r['comment']); a=b=None
    m=re.match(r'^\S{0,4}?在([\d.]+)公里(?:到([\d.]+)公里)?(?:之間)?',t)
    if m: a=float(m[1]); b=float(m[2] or a); a,b=min(a,b),max(a,b); t=t[m.end():].strip()
    lv,way,w=judge(t)
    lab=None if lv else work(t)
    if not lv and not lab: return None
    h=dt.date.fromisoformat(r['happendate']); d=dates(t,h.year,h.month); end=max((x for x,o in d if not o),default=None)
    if not d and '每日' not in t and re.search(r'今\(?\d*\)?日|翌\(?\d*\)?日上|翌\(\d+\)日|明天|今晚|傍晚',t): end=h+dt.timedelta(1)
    late=any(q<=p for p,q in hours(t))      # 封到隔天早上的，最後一天要多留一天
    if end and end+dt.timedelta(1 if late else 0)<today: return None
    if d and min(x for x,_ in d)>today+dt.timedelta(2): return None
    return dict(a=a,b=b,lv=lv,way=way,end=end,start=min((x for x,_ in d),default=None),hours=hours(t) if lv!=1 else [],days=days(t),lab=lab,t=t)
ROUTE=re.compile(r'台(\d{1,2})([甲乙丙丁戊己])?(臨\d*)?線?(\d+)K(?:\+?(\d+))?(?:~(\d+)K(?:\+?(\d+))?)?')
def control(r):
    """公路局的官方管制清單"""
    t=half(r['IMPLEMENT']); why=half(r['STATUS']); m=ROUTE.search(half(r['ROUTE']))
    if not m or r['NOTICE_CATEGORY']=='災情' or re.search('單線|1車道|一車道|引導|慢行|雙向通行',t+why): return None
    f=lambda k,p: int(k)+int(p or 0)/1000
    a=f(m[4],m[5]); b=f(m[6],m[7]) if m[6] else a
    return dict(road=m[1]+(m[2] or '')+(m[3] or ''),a=min(a,b),b=max(a,b),lv=2,way=0,hours=hours(t),days=days(t),t=t)
def busy(x,a,b):
    """a 到 b 這段時間（台北時間）會不會碰到封閉"""
    s=a
    while s<=b:
        n=s.hour*60+s.minute; own=s.date()
        for p,q in x['hours'] or [(0,DAY)]:
            on=p<=n<q if q>p else (n>=p or n<q)
            day=own-dt.timedelta(1) if q<=p and n<q else own      # 半夜過後算前一天的
            if on and (not x.get('start') or day>=x['start']) and (not x.get('end') or day<=x['end']): return True
        if s.weekday() in x['days']: return True
        s+=dt.timedelta(minutes=10)
    return False
def say(x):
    f=lambda m: f'{m//60}:{m%60:02d}'
    return '、'.join(f'{f(p)}–{"隔天 " if q<=p else ""}{f(q)}' for p,q in x['hours']) or '整天'
if __name__=='__main__':
    H=os.path.dirname(os.path.abspath(__file__))
    for n in('pbs.json','pbs2.json'):
        if not os.path.exists(H+'/'+n): continue
        d=json.load(open(H+'/'+n)); today=dt.date(2026,12,28 if n=='pbs.json' else 29); print('==',n)
        for r in d['result']:
            area=half((r.get('areaNm') or '')+' '+(r.get('road') or '')); m=re.search(r'台(\d{1,2})([甲乙丙丁戊己])?線?\s*$',area.strip())
            if not m or int(m[1]) in{61,62,63,64,65,66,68,72,74,76,78,82,84,86,88}: continue
            x=pbs(r,today); t=half(r['comment']).replace('\n',' ')
            print(f'{m[1]+(m[2] or ""):<4}', f"{x['lab'] or ('封閉' if x['lv']==2 else '等放行')} {say(x)} 週{sorted(x['days'])} 向{x['way']} {x['start']}→{x['end']}" if x else '—', '｜',t[:58])
    if os.path.exists(H+'/control.kml'):
        print('== control.kml')
        for r in [dict(re.findall(r'<SimpleData name="(\w+)">([^<]*)<',q)) for q in open(H+'/control.kml',encoding='utf-8').read().split('<Placemark')[1:]]:
            x=control(r); print(x and (x['road'],x['a'],x['b'],say(x),sorted(x['days'])),'｜',r['ROUTE'],r['IMPLEMENT'][:40])
