"""抽查用：抓 Overture 最新的台灣地點，印統計，存成一行一筆的文字檔。只是評估，沒有放進 App"""
import duckdb, sys
f = sys.argv[1]; q = duckdb.connect().execute
cols = {r[0]: r[1] for r in q(f"DESCRIBE SELECT * FROM read_parquet('{f}')").fetchall()}
for k, v in cols.items(): print('欄位', k, v[:160])
kind = "coalesce(categories.primary,'')" if 'categories' in cols else "coalesce(basic_category,'')"
stat = "coalesce(operating_status,'')" if 'operating_status' in cols else "''"
q0 = f"""SELECT names.primary n, (bbox.ymin+bbox.ymax)/2 la, (bbox.xmin+bbox.xmax)/2 lo, {kind} k, round(coalesce(confidence,0),2) c, {stat} s,
 coalesce(addresses[1].freeform,'') a, coalesce(addresses[1].locality,'') t, coalesce(addresses[1].country,'') cc,
 array_to_string(list_distinct([x.dataset for x in sources]),'+') d, coalesce(max_u,'') u
 FROM (SELECT *, substr(list_max([x.update_time for x in sources]),1,10) max_u FROM read_parquet('{f}'))"""
c = duckdb.connect(); c.execute(f"CREATE TABLE p AS {q0}")
def show(t, s):
    print('==', t)
    for r in c.execute(s).fetchall(): print('  ', *r)
show('範圍內全部', 'SELECT count(*) FROM p'); show('國家', 'SELECT cc,count(*) n FROM p GROUP BY 1 ORDER BY 2 DESC LIMIT 6')
c.execute("DELETE FROM p WHERE cc<>'TW' OR n IS NULL")
show('台灣', 'SELECT count(*) FROM p'); show('來源', 'SELECT d,count(*) FROM p GROUP BY 1 ORDER BY 2 DESC LIMIT 12')
show('營業狀態', 'SELECT s,count(*) FROM p GROUP BY 1 ORDER BY 2 DESC'); show('可信度', 'SELECT floor(c*10)/10 b,count(*) FROM p GROUP BY 1 ORDER BY 1')
show('更新年份', 'SELECT substr(u,1,4) y,count(*) FROM p GROUP BY 1 ORDER BY 1'); show('種類', 'SELECT k,count(*) FROM p GROUP BY 1 ORDER BY 2 DESC LIMIT 45')
show('有地址', "SELECT count(*) FROM p WHERE length(a)>4"); show('有中文店名', "SELECT count(*) FROM p WHERE regexp_matches(n,'[一-鿿]')")
c.execute("COPY (SELECT replace(replace(n,chr(9),' '),chr(10),' ') n,round(la,6) la,round(lo,6) lo,k,c,s,replace(replace(a,chr(9),' '),chr(10),' ') a,t,d,u FROM p) TO 'tw_place.tsv.gz' (FORMAT csv, DELIMITER '\t', HEADER false, QUOTE '', ESCAPE '', COMPRESSION gzip)")
