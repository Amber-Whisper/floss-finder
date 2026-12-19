#!/usr/bin/env python3
"""Fetch and validate public colour charts, then write the bundled offline JSON."""
import csv, html, io, json, re, urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DMC_URL = 'https://raw.githubusercontent.com/makebead/craft-color-codes/main/data/csv/dmc-floss.csv'
REPO_CSV_API = 'https://api.github.com/repos/makebead/craft-color-codes/contents/data/csv'
ANCHOR_URL = 'https://patternhoop.com/en/tools/anchor-color-chart'
UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36'

def get(url):
    req = urllib.request.Request(url, headers={'User-Agent': UA, 'Accept': '*/*'})
    with urllib.request.urlopen(req, timeout=40) as r:
        return r.read()

def load_dmc():
    raw = get(DMC_URL).decode('utf-8-sig')
    reader = csv.DictReader(io.StringIO(raw))
    dmc = []
    for row in reader:
        disc = (row.get('discontinued') or '').strip().lower()
        if disc in ('1', 'true', 'yes', 'y'):
            continue
        code = (row.get('code') or '').strip()
        name = (row.get('name') or '').strip()
        hx = (row.get('hex') or '').strip().lstrip('#')
        if not code or not name or not re.fullmatch(r'[0-9a-fA-F]{6}', hx):
            continue
        dmc.append({'brand': 'DMC', 'code': code, 'name': name, 'hex': '#' + hx.upper()})
    return dmc

def try_anchor_from_repo():
    files_info = []
    try:
        data = json.loads(get(REPO_CSV_API).decode('utf-8'))
        files_info = [f.get('name', '') for f in data if isinstance(f, dict)]
        for f in data:
            name = (f.get('name') or '').lower()
            dl = f.get('download_url') or ''
            if 'anchor' in name and dl:
                raw = get(dl).decode('utf-8-sig')
                reader = csv.DictReader(io.StringIO(raw))
                out = []
                for row in reader:
                    disc = (row.get('discontinued') or '').strip().lower()
                    if disc in ('1', 'true', 'yes', 'y'):
                        continue
                    code = (row.get('code') or row.get('number') or '').strip()
                    cname = (row.get('name') or row.get('description') or '').strip()
                    hx = (row.get('hex') or '').strip().lstrip('#')
                    if code and cname and re.fullmatch(r'[0-9a-fA-F]{6}', hx):
                        out.append({'brand': 'Anchor', 'code': code, 'name': cname, 'hex': '#' + hx.upper()})
                if out:
                    return out, files_info
    except Exception as e:
        files_info.append(f'api_err:{e}')
    return [], files_info

def load_anchor_from_patternhoop():
    raw_html = get(ANCHOR_URL).decode('utf-8', errors='replace')
    no_script = re.sub(r'<(script|style)\b[^>]*>.*?</\1>', '\n', raw_html, flags=re.S | re.I)
    text = html.unescape(re.sub(r'<[^>]+>', '\n', no_script))
    lines = [' '.join(ln.split()) for ln in text.splitlines()]
    lines = [ln for ln in lines if ln]

    records = []
    current = None
    for ln in lines:
        m = re.search(r'\bAnchor\s+#?(\d+)\b', ln, re.I)
        if m:
            current = {'brand': 'Anchor', 'code': m.group(1), 'name': '', 'hex': ''}
            records.append(current)
            continue
        if current is None:
            continue
        mh = re.search(r'#([0-9a-fA-F]{6})\b', ln)
        if mh and not current['hex']:
            current['hex'] = '#' + mh.group(1).upper()
        elif not current['name'] and not re.search(r'^(hex|rgb|color)', ln, re.I):
            current['name'] = ln

    clean = []
    seen = set()
    for r in records:
        if r['name'] and r['hex'] and r['code'] not in seen:
            seen.add(r['code'])
            clean.append(r)
    return clean, raw_html, lines[:25]

def main():
    dmc = load_dmc()
    if len(dmc) < 450:
        raise SystemExit(f'DMC catalogue validation failed: got {len(dmc)}')

    clean, files_info = try_anchor_from_repo()
    raw_html = ''
    sample_lines = []
    if len(clean) < 400:
        clean, raw_html, sample_lines = load_anchor_from_patternhoop()

    if len(clean) < 400:
        print('Repo CSV files:', files_info)
        print('PatternHoop HTML len:', len(raw_html), 'lines sample:', sample_lines)
        idx = raw_html.lower().find('anchor ')
        if idx != -1:
            print('HTML around Anchor:', raw_html[max(0, idx - 100):idx + 600])
        raise SystemExit(f'Anchor catalogue validation failed: expected >=400 rows, got {len(clean)}.')

    all_rows = dmc + clean
    keys = [(x['brand'], x['code']) for x in all_rows]
    if len(keys) != len(set(keys)):
        raise SystemExit('Duplicate brand/code key found')
    out = ROOT / 'assets' / 'colors.json'
    out.write_text(json.dumps(all_rows, ensure_ascii=False, separators=(',', ':')), encoding='utf-8')
    print(f'Wrote {len(dmc)} DMC + {len(clean)} Anchor records to {out}')

if __name__ == '__main__':
    main()
