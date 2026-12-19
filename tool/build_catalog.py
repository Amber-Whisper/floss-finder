#!/usr/bin/env python3
"""Fetch and validate public colour charts, then write the bundled offline JSON."""
import csv, io, json, re, urllib.request
from html.parser import HTMLParser
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DMC_URL = 'https://raw.githubusercontent.com/makebead/craft-color-codes/main/data/csv/dmc-floss.csv'
ANCHOR_URL = 'https://patternhoop.com/en/tools/anchor-color-chart'
UA = 'Mozilla/5.0 (compatible; FlossFinderCatalogBuilder/1.0)'

def get(url):
    req = urllib.request.Request(url, headers={'User-Agent': UA})
    with urllib.request.urlopen(req, timeout=40) as r:
        return r.read()

class AnchorParser(HTMLParser):
    def __init__(self):
        super().__init__(); self.records=[]; self.current=None; self.in_heading=False
    def handle_starttag(self, tag, attrs):
        if tag in ('h2','h3'):
            self.in_heading=True
    def handle_endtag(self, tag):
        if tag in ('h2','h3'):
            self.in_heading=False
    def handle_data(self, data):
        s=' '.join(data.split())
        if not s: return
        if self.in_heading:
            m=re.search(r'Anchor\s+(\d+)',s,re.I)
            if m:
                self.current={'brand':'Anchor','code':m.group(1),'name':'','hex':''}
                self.records.append(self.current)
            return
        if self.current is None: return
        m=re.search(r'HEX\s*color:\s*#([0-9a-fA-F]{6})',s,re.I)
        if m:
            self.current['hex']='#'+m.group(1).upper()
        elif not self.current['name'] and not s.lower().startswith('hex'):
            self.current['name']=s

def main():
    # DMC dataset is a CSV with code/name/hex/RGB/discontinued columns.
    raw=get(DMC_URL).decode('utf-8-sig')
    reader=csv.DictReader(io.StringIO(raw))
    dmc=[]
    for row in reader:
        disc=(row.get('discontinued') or '').strip().lower()
        if disc in ('1','true','yes','y'): continue
        code=(row.get('code') or '').strip()
        name=(row.get('name') or '').strip()
        hx=(row.get('hex') or '').strip().lstrip('#')
        if not code or not name or not re.fullmatch(r'[0-9a-fA-F]{6}',hx): continue
        dmc.append({'brand':'DMC','code':code,'name':name,'hex':'#'+hx.upper()})
    # Anchor catalogue page contains the complete 444-entry colour chart.
    parser=AnchorParser(); parser.feed(get(ANCHOR_URL).decode('utf-8',errors='replace'))
    anchor=[r for r in parser.records if r.get('name') and r.get('hex')]
    # Deduplicate repeated page fragments while preserving source order.
    seen=set(); clean=[]
    for r in anchor:
        k=r['code']
        if k not in seen: seen.add(k); clean.append(r)
    if len(dmc)!=454:
        raise SystemExit(f'DMC catalogue validation failed: expected 454 active rows, got {len(dmc)}')
    if len(clean)!=444:
        raise SystemExit(f'Anchor catalogue validation failed: expected 444 rows, got {len(clean)}. Upstream page structure may have changed; refusing to build a partial catalogue.')
    all_rows=dmc+clean
    keys=[(x['brand'],x['code']) for x in all_rows]
    if len(keys)!=len(set(keys)): raise SystemExit('Duplicate brand/code key found')
    out=ROOT/'assets'/'colors.json'
    out.write_text(json.dumps(all_rows,ensure_ascii=False,separators=(',',':')),encoding='utf-8')
    print(f'Wrote {len(dmc)} DMC + {len(clean)} Anchor records to {out}')

if __name__=='__main__': main()
