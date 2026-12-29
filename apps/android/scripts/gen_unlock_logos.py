#!/usr/bin/env python3
"""解锁检测服务 Logo（角色 C，copy-3.0 §24）：把 contract/unlock-logos 里的 SVG 转成 Android VectorDrawable。

输出：
  app/src/main/res/drawable/unlock_logo_*.xml        每个可转换的 SVG 一个
  app/src/main/kotlin/com/zephyr/app/ui/nodes/UnlockLogos.kt   服务 id → mark / hue / fit / 浅深 drawable

只转 VectorDrawable 能原样表达的子集：path / rect / circle / ellipse / polygon / polyline、g（transform 烘进坐标）、
clip-path、纯色 fill（含 fill-opacity / opacity / fill-rule）。渐变、mask、filter、内嵌位图、stroke、use、text 等
一律不转（不近似、不压平：品牌规范禁止改色或去效果），该服务走 mark 字母 + hue 回退；PNG 不入库，同样回退。
路径一律重写为绝对坐标的 M/L/C/Q/Z（弧线转三次贝塞尔），避开各平台路径解析器对紧凑写法的差异。

不加运行时依赖（不用 coil-svg）。用法（仓库根目录或任意位置）：
  python3 apps/android/scripts/gen_unlock_logos.py [--check]
"""
import json
import math
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

APP = Path(__file__).resolve().parent.parent  # apps/android
ROOT = APP.parent.parent
SRC = ROOT / "contract/unlock-logos"
RES = APP / "app/src/main/res/drawable"
KT = APP / "app/src/main/kotlin/com/zephyr/app/ui/nodes/UnlockLogos.kt"
NS = "{http://www.w3.org/2000/svg}"
PREFIX = "unlock_logo_"


class Unsupported(Exception):
    pass


# ---------- 几何 ----------

def mul(a, b):
    """仿射矩阵 (a,b,c,d,e,f) 相乘：先 b 后 a。"""
    return (
        a[0] * b[0] + a[2] * b[1], a[1] * b[0] + a[3] * b[1],
        a[0] * b[2] + a[2] * b[3], a[1] * b[2] + a[3] * b[3],
        a[0] * b[4] + a[2] * b[5] + a[4], a[1] * b[4] + a[3] * b[5] + a[5],
    )


IDENT = (1.0, 0.0, 0.0, 1.0, 0.0, 0.0)
NUM = r"[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?"


def parse_transform(s):
    m = IDENT
    for name, args in re.findall(r"(\w+)\s*\(([^)]*)\)", s or ""):
        v = [float(x) for x in re.findall(NUM, args)]
        if name == "matrix" and len(v) == 6:
            t = tuple(v)
        elif name == "translate":
            t = (1, 0, 0, 1, v[0], v[1] if len(v) > 1 else 0)
        elif name == "scale":
            t = (v[0], 0, 0, v[1] if len(v) > 1 else v[0], 0, 0)
        elif name == "rotate":
            a = math.radians(v[0])
            t = (math.cos(a), math.sin(a), -math.sin(a), math.cos(a), 0, 0)
            if len(v) == 3:
                t = mul(mul((1, 0, 0, 1, v[1], v[2]), t), (1, 0, 0, 1, -v[1], -v[2]))
        elif name == "skewX":
            t = (1, 0, math.tan(math.radians(v[0])), 1, 0, 0)
        elif name == "skewY":
            t = (1, math.tan(math.radians(v[0])), 0, 1, 0, 0)
        else:
            raise Unsupported(f"transform {name}")
        m = mul(m, t)
    return m


def tokenize_path(d):
    """命令与数字分开；弧线的两个标志位按单个字符取（svgo 会写成 "a1 1 0 011 1"）。"""
    i, n = 0, len(d)
    out = []
    cmd = None
    argi = 0
    num = re.compile(NUM)
    while i < n:
        ch = d[i]
        if ch in " ,\t\r\n":
            i += 1
        elif ch.isalpha():
            out.append(ch)
            cmd = ch
            argi = 0
            i += 1
        else:
            if cmd in ("A", "a") and argi % 7 in (3, 4):
                if ch not in "01":
                    raise Unsupported("bad arc flag")
                out.append(float(ch))
                i += 1
            else:
                mt = num.match(d, i)
                if not mt:
                    raise Unsupported(f"path token at {i}: {d[i:i + 10]!r}")
                out.append(float(mt.group()))
                i = mt.end()
            argi += 1
    return out


def arc_to_cubics(x1, y1, rx, ry, phi, fa, fs, x2, y2):
    """SVG 端点式弧线 → 三次贝塞尔段（每段 ≤ 90°），返回 [(c1, c2, p)]。"""
    if (x1, y1) == (x2, y2):
        return []
    if rx == 0 or ry == 0:
        return [((x1, y1), (x2, y2), (x2, y2))]
    rx, ry = abs(rx), abs(ry)
    cp, sp = math.cos(math.radians(phi)), math.sin(math.radians(phi))
    dx, dy = (x1 - x2) / 2, (y1 - y2) / 2
    x1p, y1p = cp * dx + sp * dy, -sp * dx + cp * dy
    lam = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
    if lam > 1:
        s = math.sqrt(lam)
        rx, ry = rx * s, ry * s
    num = rx * rx * ry * ry - rx * rx * y1p * y1p - ry * ry * x1p * x1p
    den = rx * rx * y1p * y1p + ry * ry * x1p * x1p
    co = math.sqrt(max(0.0, num / den)) if den else 0.0
    if fa == fs:
        co = -co
    cxp, cyp = co * rx * y1p / ry, -co * ry * x1p / rx
    cx = cp * cxp - sp * cyp + (x1 + x2) / 2
    cy = sp * cxp + cp * cyp + (y1 + y2) / 2

    def ang(ux, uy, vx, vy):
        a = math.atan2(ux * vy - uy * vx, ux * vx + uy * vy)
        return a

    t1 = ang(1, 0, (x1p - cxp) / rx, (y1p - cyp) / ry)
    dt = ang((x1p - cxp) / rx, (y1p - cyp) / ry, (-x1p - cxp) / rx, (-y1p - cyp) / ry)
    if not fs and dt > 0:
        dt -= 2 * math.pi
    elif fs and dt < 0:
        dt += 2 * math.pi
    segs = max(1, int(math.ceil(abs(dt) / (math.pi / 2) - 1e-9)))
    delta = dt / segs
    k = 4 / 3 * math.tan(delta / 4)
    res = []
    t = t1

    def pt(a):
        ex, ey = rx * math.cos(a), ry * math.sin(a)
        return (cp * ex - sp * ey + cx, sp * ex + cp * ey + cy)

    def der(a):
        ex, ey = -rx * math.sin(a), ry * math.cos(a)
        return (cp * ex - sp * ey, sp * ex + cp * ey)

    for _ in range(segs):
        a, b = t, t + delta
        p0, p3 = pt(a), pt(b)
        d0, d3 = der(a), der(b)
        c1 = (p0[0] + k * d0[0], p0[1] + k * d0[1])
        c2 = (p3[0] - k * d3[0], p3[1] - k * d3[1])
        res.append((c1, c2, p3))
        t = b
    res[-1] = (res[-1][0], res[-1][1], (x2, y2))
    return res


def normalize_path(d):
    """→ [(cmd, [points])]，cmd ∈ M L C Q Z，坐标绝对。"""
    toks = tokenize_path(d)
    out = []
    i = 0
    cmd = None
    cx = cy = sx = sy = 0.0
    last_c = last_q = None

    def nums(k):
        nonlocal i
        v = toks[i:i + k]
        if len(v) < k or any(isinstance(x, str) for x in v):
            raise Unsupported("bad path arguments")
        i += k
        return v

    while i < len(toks):
        if isinstance(toks[i], str):
            cmd = toks[i]
            i += 1
        elif cmd is None:
            raise Unsupported("path must start with a command")
        rel = cmd.islower()
        C = cmd.upper()
        prev_c, prev_q = last_c, last_q
        last_c = last_q = None
        if C == "Z":
            out.append(("Z", []))
            cx, cy = sx, sy
            continue
        if C == "M":
            x, y = nums(2)
            if rel:
                x, y = x + cx, y + cy
            out.append(("M", [(x, y)]))
            cx, cy, sx, sy = x, y, x, y
            cmd = "l" if rel else "L"
        elif C == "L":
            x, y = nums(2)
            if rel:
                x, y = x + cx, y + cy
            out.append(("L", [(x, y)]))
            cx, cy = x, y
        elif C == "H":
            (x,) = nums(1)
            x = x + cx if rel else x
            out.append(("L", [(x, cy)]))
            cx = x
        elif C == "V":
            (y,) = nums(1)
            y = y + cy if rel else y
            out.append(("L", [(cx, y)]))
            cy = y
        elif C in "CS":
            if C == "C":
                x1, y1, x2, y2, x, y = nums(6)
                if rel:
                    x1, y1, x2, y2, x, y = x1 + cx, y1 + cy, x2 + cx, y2 + cy, x + cx, y + cy
            else:
                x2, y2, x, y = nums(4)
                if rel:
                    x2, y2, x, y = x2 + cx, y2 + cy, x + cx, y + cy
                x1, y1 = (2 * cx - prev_c[0], 2 * cy - prev_c[1]) if prev_c else (cx, cy)
            out.append(("C", [(x1, y1), (x2, y2), (x, y)]))
            last_c = (x2, y2)
            cx, cy = x, y
        elif C in "QT":
            if C == "Q":
                x1, y1, x, y = nums(4)
                if rel:
                    x1, y1, x, y = x1 + cx, y1 + cy, x + cx, y + cy
            else:
                x, y = nums(2)
                if rel:
                    x, y = x + cx, y + cy
                x1, y1 = (2 * cx - prev_q[0], 2 * cy - prev_q[1]) if prev_q else (cx, cy)
            out.append(("Q", [(x1, y1), (x, y)]))
            last_q = (x1, y1)
            cx, cy = x, y
        elif C == "A":
            rx, ry, phi, fa, fs = nums(5)
            flags = (int(fa), int(fs))
            x, y = nums(2)
            if rel:
                x, y = x + cx, y + cy
            for c1, c2, p in arc_to_cubics(cx, cy, rx, ry, phi, flags[0], flags[1], x, y):
                out.append(("C", [c1, c2, p]))
            cx, cy = x, y
        else:
            raise Unsupported(f"path command {cmd}")
    return out


def fmt(v):
    s = f"{v:.3f}".rstrip("0").rstrip(".")
    return "0" if s in ("-0", "") else s


def emit(segs, m):
    parts = []
    for c, pts in segs:
        if c == "Z":
            parts.append("Z")
            continue
        xs = []
        for x, y in pts:
            xs.append(fmt(m[0] * x + m[2] * y + m[4]) + "," + fmt(m[1] * x + m[3] * y + m[5]))
        parts.append(c + " ".join(xs))
    return " ".join(parts)


def shape_path(el):
    tag = el.tag.replace(NS, "")
    g = lambda k, dv=0.0: float(el.get(k, dv))
    if tag == "path":
        return el.get("d", "")
    if tag == "rect":
        x, y, w, h = g("x"), g("y"), g("width"), g("height")
        rx = el.get("rx")
        ry = el.get("ry")
        rx = float(rx) if rx is not None else (float(ry) if ry is not None else 0.0)
        ry = float(ry) if ry is not None else rx
        rx, ry = min(rx, w / 2), min(ry, h / 2)
        if rx == 0 or ry == 0:
            return f"M{x} {y}H{x + w}V{y + h}H{x}Z"
        return (f"M{x + rx} {y}H{x + w - rx}A{rx} {ry} 0 0 1 {x + w} {y + ry}V{y + h - ry}"
                f"A{rx} {ry} 0 0 1 {x + w - rx} {y + h}H{x + rx}A{rx} {ry} 0 0 1 {x} {y + h - ry}"
                f"V{y + ry}A{rx} {ry} 0 0 1 {x + rx} {y}Z")
    if tag in ("circle", "ellipse"):
        cx, cy = g("cx"), g("cy")
        rx = g("r") if tag == "circle" else g("rx")
        ry = g("r") if tag == "circle" else g("ry")
        return (f"M{cx - rx} {cy}A{rx} {ry} 0 1 0 {cx + rx} {cy}A{rx} {ry} 0 1 0 {cx - rx} {cy}Z")
    if tag in ("polygon", "polyline"):
        v = re.findall(NUM, el.get("points", ""))
        pts = [f"{v[k]} {v[k + 1]}" for k in range(0, len(v) - 1, 2)]
        return "M" + " L".join(pts) + ("Z" if tag == "polygon" else "")
    raise Unsupported(f"<{tag}>")


# ---------- 颜色 / 样式 ----------

NAMED = {"black": "000000", "white": "ffffff", "red": "ff0000", "green": "008000", "blue": "0000ff",
         "yellow": "ffff00", "gray": "808080", "grey": "808080", "orange": "ffa500"}


def color(v):
    v = v.strip()
    if v.startswith("#"):
        h = v[1:]
        if len(h) == 3:
            h = "".join(c * 2 for c in h)
        if len(h) != 6 or not re.fullmatch(r"[0-9a-fA-F]{6}", h):
            raise Unsupported(f"colour {v}")
        return h.upper()
    if v.lower() in NAMED:
        return NAMED[v.lower()].upper()
    raise Unsupported(f"colour {v}")


INHERITED = ("fill", "fill-rule", "fill-opacity", "stroke")


def style_of(el, parent):
    st = dict(parent)
    attrs = dict(el.attrib)
    for decl in (el.get("style") or "").split(";"):
        if ":" in decl:
            k, v = decl.split(":", 1)
            attrs[k.strip()] = v.strip()
    for k in INHERITED:
        if k in attrs:
            st[k] = attrs[k]
    st["opacity"] = float(attrs.get("opacity", 1))
    for k in ("mask", "filter"):
        if attrs.get(k) not in (None, "none"):
            raise Unsupported(k)
    return st, attrs


def convert(svg_path):
    """→ (viewport w, h, xml 片段)。不能原样表达时抛 Unsupported。"""
    root = ET.parse(svg_path).getroot()
    vb = [float(x) for x in re.findall(NUM, root.get("viewBox", ""))]
    if len(vb) != 4:
        raise Unsupported("no viewBox")
    minx, miny, w, h = vb
    defs = {e.get("id"): e for e in root.iter() if e.get("id")}
    base = (1, 0, 0, 1, -minx, -miny)
    lines = []

    def clip_data(ref, m):
        mt = re.fullmatch(r"url\(#([^)]+)\)", ref.strip())
        if not mt or mt.group(1) not in defs:
            raise Unsupported(f"clip-path {ref}")
        cp = defs[mt.group(1)]
        if cp.tag.replace(NS, "") != "clipPath" or cp.get("clipPathUnits") == "objectBoundingBox":
            raise Unsupported("clipPath units")
        cm = mul(m, parse_transform(cp.get("transform")))
        parts = []
        for ch in cp:
            parts.append(emit(normalize_path(shape_path(ch)), mul(cm, parse_transform(ch.get("transform")))))
        if not parts:
            raise Unsupported("empty clipPath")
        return " ".join(parts)

    def walk(el, m, st, depth):
        tag = el.tag.replace(NS, "")
        if tag in ("defs", "clipPath", "title", "desc", "metadata"):
            return
        st, attrs = style_of(el, st)
        m = mul(m, parse_transform(attrs.get("transform")))
        ind = "    " * depth
        clip = attrs.get("clip-path")
        if tag in ("g", "svg"):
            kids = list(el)
            if st["opacity"] != 1 and len([k for k in kids if k.tag.replace(NS, "") not in ("defs",)]) > 1:
                raise Unsupported("group opacity")
            if st["opacity"] != 1:
                st["fill-opacity"] = str(float(st.get("fill-opacity", 1)) * st["opacity"])
            if clip and clip != "none":
                lines.append(f"{ind}<group>")
                lines.append(f'{ind}    <clip-path android:pathData="{clip_data(clip, m)}" />')
                for k in kids:
                    walk(k, m, st, depth + 1)
                lines.append(f"{ind}</group>")
            else:
                for k in kids:
                    walk(k, m, st, depth)
            return
        if tag not in ("path", "rect", "circle", "ellipse", "polygon", "polyline"):
            raise Unsupported(f"<{tag}>")
        if st.get("stroke", "none") != "none":
            raise Unsupported("stroke")
        fill = st.get("fill", "#000")
        if fill == "none":
            return
        if fill.startswith("url("):
            raise Unsupported("gradient/pattern fill")
        alpha = float(st.get("fill-opacity", 1)) * st["opacity"]
        if alpha <= 0:
            return
        data = emit(normalize_path(shape_path(el)), m)
        a = [f'android:fillColor="#FF{color(fill)}"']
        if alpha < 1:
            a.append(f'android:fillAlpha="{fmt(alpha)}"')
        if st.get("fill-rule") == "evenodd":
            a.append('android:fillType="evenOdd"')
        a.append(f'android:pathData="{data}"')
        if clip and clip != "none":
            lines.append(f"{ind}<group>")
            lines.append(f'{ind}    <clip-path android:pathData="{clip_data(clip, m)}" />')
            lines.append(f"{ind}    <path " + f"\n{ind}        ".join(a) + " />")
            lines.append(f"{ind}</group>")
        else:
            lines.append(f"{ind}<path " + f"\n{ind}    ".join(a) + " />")

    walk(root, base, {"fill": "#000"}, 1)
    if not any("<path" in l for l in lines):
        raise Unsupported("nothing to draw")
    return w, h, "\n".join(lines)


def drawable_xml(src_name, w, h, body):
    dh = 24.0
    dw = dh * w / h
    return (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        f"<!-- 由 apps/android/scripts/gen_unlock_logos.py 从 contract/unlock-logos/{src_name} 生成，勿手改。"
        "商标归各自所有者，来源与条款见 contract/unlock-logos/SOURCES.md。 -->\n"
        '<vector xmlns:android="http://schemas.android.com/apk/res/android"\n'
        f'    android:width="{fmt(dw)}dp"\n    android:height="{fmt(dh)}dp"\n'
        f'    android:viewportWidth="{fmt(w)}"\n    android:viewportHeight="{fmt(h)}">\n'
        f"{body}\n</vector>\n"
    )


def res_name(f):
    return PREFIX + re.sub(r"[^a-z0-9]", "_", Path(f).stem.lower())


def main():
    check = "--check" in sys.argv
    services = json.loads((SRC / "services.json").read_text("utf-8"))["services"]
    outs = {}
    converted = {}
    reasons = {}
    for f in sorted({x for s in services if s.get("logo") for x in (s["logo"]["light"], s["logo"]["dark"])}):
        if not f.endswith(".svg"):
            reasons[f] = "PNG 不入库"
            continue
        try:
            w, h, body = convert(SRC / f)
        except Unsupported as e:
            reasons[f] = f"SVG 含 {e}，VectorDrawable 不能原样表达"
            continue
        converted[f] = res_name(f)
        outs[RES / (converted[f] + ".xml")] = drawable_xml(f, w, h, body)

    rows = []
    for s in services:
        l = s.get("logo")
        fit = "MARK"
        light = dark = "0"
        why = None
        if not l:
            why = "契约无 Logo"
        elif l["light"] in converted and l["dark"] in converted:
            fit = l["fit"].upper()
            light, dark = f"R.drawable.{converted[l['light']]}", f"R.drawable.{converted[l['dark']]}"
        else:
            why = reasons.get(l["light"]) or reasons.get(l["dark"])
        mark = s["mark"].replace("\\", "\\\\").replace('"', '\\"')
        tail = f" // 字母回退：{why}" if why else ""
        rows.append(f'    "{s["id"]}" to UnlockLogo("{mark}", {s["hue"]}, UnlockLogoFit.{fit}, {light}, {dark}),{tail}')

    outs[KT] = (
        "// 由 apps/android/scripts/gen_unlock_logos.py 生成，勿手改。来源 contract/unlock-logos/services.json（copy-3.0 §24）。\n"
        "package com.zephyr.app.ui.nodes\n\n"
        "import com.zephyr.app.R\n\n"
        "/** 服务 id → Logo。fit 为 [UnlockLogoFit.MARK] 时没有矢量（PNG 不入库，或 SVG 转不成 VectorDrawable），只出字母图标。 */\n"
        "val UNLOCK_LOGOS: Map<String, UnlockLogo> = mapOf(\n"
        + "\n".join(rows) + "\n)\n"
    )

    dirty = False
    if check:
        for p in RES.glob(PREFIX + "*.xml"):
            if p not in outs:
                print(f"多余：{p.relative_to(ROOT)}", file=sys.stderr)
                dirty = True
        for p, s in outs.items():
            if not p.exists() or p.read_text("utf-8") != s:
                print(f"过期：{p.relative_to(ROOT)}", file=sys.stderr)
                dirty = True
    else:
        RES.mkdir(parents=True, exist_ok=True)
        for p in RES.glob(PREFIX + "*.xml"):
            if p not in outs:
                p.unlink()
        for p, s in outs.items():
            p.write_text(s, "utf-8")
        print(f"写出 {len(outs)} 个文件；转换 {len(converted)} 个 SVG")
        for f, r in sorted(reasons.items()):
            print(f"  回退 {f}: {r}")
    sys.exit(1 if dirty else 0)


if __name__ == "__main__":
    main()
