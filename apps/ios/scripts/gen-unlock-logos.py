#!/usr/bin/env python3
# 解锁检测服务 Logo（copy-3.0 §24）：把 contract/unlock-logos/ 的文件原样拷进
# Packages/ZephyrKit/Sources/ZephyrDesign/Resources/UnlockLogos.xcassets（每个文件一个 imageset：SVG 单尺寸保留矢量，PNG 单尺寸），
# SOURCES.md 一并拷到 Resources/UnlockLogos-SOURCES.md，并生成 Components/ZServiceMarkTable.swift（服务 id → 浅 / 深文件、fit、mark、hue）。
# 用法：python3 apps/ios/scripts/gen-unlock-logos.py [--check]   （--check：产物与 contract 不一致时退出 1，不写文件）
import json, os, shutil, sys, filecmp

IOS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ROOT = os.path.dirname(os.path.dirname(IOS))
SRC = os.path.join(ROOT, 'contract/unlock-logos')
DESIGN = os.path.join(IOS, 'Packages/ZephyrKit/Sources/ZephyrDesign')
CAT = os.path.join(DESIGN, 'Resources/UnlockLogos.xcassets')
SOURCES = os.path.join(DESIGN, 'Resources/UnlockLogos-SOURCES.md')
TABLE = os.path.join(DESIGN, 'Components/ZServiceMarkTable.swift')
check = '--check' in sys.argv

services = json.load(open(os.path.join(SRC, 'services.json')))['services']
files = sorted({f for s in services for f in (s['logo']['light'], s['logo']['dark'])})

def asset(name):
    return 'unlock-' + os.path.splitext(name)[0]

def contents(name):
    img = {'filename': name, 'idiom': 'universal'}
    props = {'preserves-vector-representation': True} if name.endswith('.svg') else {}
    d = {'images': [img], 'info': {'author': 'xcode', 'version': 1}}
    if props: d['properties'] = props
    return json.dumps(d, indent=2) + '\n'

def swift_str(s):
    return '"' + s.replace('\\', '\\\\').replace('"', '\\"') + '"'

rows = []
for s in services:
    l = s['logo']
    rows.append(f'        {swift_str(s["id"])}: .init(mark: {swift_str(s["mark"])}, hue: {s["hue"]}, fit: .{l["fit"]}, '
                f'light: {swift_str(asset(l["light"]))}, dark: {swift_str(asset(l["dark"]))}),')
table = f'''// 由 apps/ios/scripts/gen-unlock-logos.py 生成，勿手改。来源 contract/unlock-logos/services.json（{json.load(open(os.path.join(SRC, 'services.json')))['source']}）。
// light / dark 是 Resources/UnlockLogos.xcassets 里的 imageset 名（= unlock- + 文件名去扩展名）。

extension ZServiceMark {{
    static let table: [String: Spec] = [
{chr(10).join(rows)}
    ]
}}
'''

want = {os.path.join(CAT, 'Contents.json'): json.dumps({'info': {'author': 'xcode', 'version': 1}}, indent=2) + '\n', TABLE: table}
for f in files:
    want[os.path.join(CAT, asset(f) + '.imageset', 'Contents.json')] = contents(f)
copies = {os.path.join(CAT, asset(f) + '.imageset', f): os.path.join(SRC, f) for f in files}
copies[SOURCES] = os.path.join(SRC, 'SOURCES.md')

stale = [p for p, t in want.items() if not os.path.exists(p) or open(p).read() != t]
stale += [d for d, s in copies.items() if not os.path.exists(d) or not filecmp.cmp(d, s, shallow=False)]
extra = []
if os.path.isdir(CAT):
    keep = {asset(f) + '.imageset' for f in files} | {'Contents.json'}
    extra = [os.path.join(CAT, n) for n in os.listdir(CAT) if n not in keep]
if check:
    for p in stale + extra: print('过期：' + os.path.relpath(p, ROOT))
    sys.exit(1 if stale or extra else 0)
for p in extra: shutil.rmtree(p)
for p, t in want.items():
    os.makedirs(os.path.dirname(p), exist_ok=True)
    open(p, 'w').write(t)
for d, s in copies.items():
    os.makedirs(os.path.dirname(d), exist_ok=True)
    shutil.copyfile(s, d)
print(f'{len(files)} 个文件，{len(services)} 个服务')
