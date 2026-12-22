#!/usr/bin/env python3
"""eval6_report.py - CacheLib (cachebench) measurements -> CSV + charts (no extra packages).

  ./eval6_report.py collect OUT [OUT ...] [-o REPORT]   bytes.log of every run -> REPORT/series.csv, final.csv
  ./eval6_report.py plot REPORT [--x time|bytes]        the CSVs -> REPORT/report.html (bar + time-series charts)
  ./eval6_report.py OUT [OUT ...] [-o REPORT]           both (eval6.sh runs this after the main phase)

OUT is an eval6.sh output (plan.json: config / condition / company / type of every run) or any
directory tree with cachebench bytes.log files (.../CONFIG/COND/bytes.log[.gz]). REPORT: OUT/report.
  series.csv  one row per run x progress block x metric (long format: easy to pivot / filter)
  final.csv   one row per run: the end of the run, since the WARMUP block where there is one
Counters to add: --extra REGEX (navy_* / cachebench label names).
"""
import argparse, csv, glob, gzip, html, json, math, os, re, sys

TiB = 1 << 40
SLOTS = ["#257de0", "#f47230", "#00b894", "#f2a600", "#ee7fac", "#008a17", "#6a4ce2", "#ec4647"]
SLOTS_DK = ["#338ced", "#e76624", "#00a888", "#d28e05", "#e24d8b", "#0aac23", "#9887ef", "#eb6263"]
EXTRA = ["orig", "base_cr16", "base_nobh"]        # the extra conditions of eval6.py: charts of their own, next to base and prop
COND_ORDER = ["base", "norein", "sr", "sr_norein", "prop", "prop_nocap", "base_end"] + EXTRA
SLOT = dict(dict((c, i) for i, c in enumerate(COND_ORDER)), base_cr16=1, base_nobh=2)   # (norein / sr are never in the same chart)
RETRY = ["navy_bc_sr_no_free", "navy_bc_sr_no_buffer", "navy_bc_insert_wait_rewrite"]
SHORT = lambda k: k.replace("navy_bc_", "")       # the column names of final.csv
RETRY_COL = ["#6a4ce2", "#f2a600", "#ec4647"]       # validated as an adjacent set (light)
COUNTERS = RETRY + ["navy_bc_alloc_retries", "navy_bc_reinsertions", "navy_bc_reinsertion_bytes", "navy_bc_reinsertion_errors", "navy_bc_reinsert_dropped_bytes",
                    "navy_bc_reinsert_deferred_drop",
                    "navy_bc_sr_reclaims", "navy_bc_sr_adoptions", "navy_bc_inserts", "navy_bc_lookups"]
HDR = re.compile(r"^\S+ \[(\w+):(\w+)\] (.*)")
NUM = re.compile(r":\s*(-?[0-9][0-9,]*\.?[0-9]*)")


# ------------------------------------------------------------------ parse
def opener(p):
    return gzip.open(p, "rt", errors="replace") if p.endswith(".gz") else open(p, errors="replace")


def blocks(path):
    """bytes.log -> [(tag, header {k: float}, {key: float})]; key = navy_* name or 'Section|Label'"""
    out, cur, sect = [], None, ""
    with opener(path) as f:
        for line in f:
            m = HDR.match(line)
            if m:
                h = dict((k, float(v)) for k, v in re.findall(r"(\w+)=([0-9.]+)", m.group(3)))
                cur, sect = {}, ""
                out.append((m.group(2), h, cur))
                continue
            if cur is None:
                continue
            if line.startswith("=="):
                sect = line.strip("= \n")
                continue
            lab, _, rest = line.partition(":")
            n = NUM.search(":" + rest) if rest else None
            if n:
                lab = lab.strip()
                cur[lab if lab.startswith("navy_") else sect + "|" + lab] = float(n.group(1).replace(",", ""))
    return out


def byte_miss(path):
    """byteMiss % since the warmup, of the last block"""
    x, on = None, False
    with opener(path) as f:
        for line in f:
            if line.startswith("=="):
                on = "Request Stats Since Warmup" in line
            elif on and "byteMiss" in line:
                x = float(re.search(r"byteMiss ([0-9.]+)%", line).group(1))
    return x


def pick(v, label, sect_has):
    """value of a label in the first section whose name contains sect_has"""
    return next((x for k, x in v.items() if k.endswith("|" + label) and sect_has in k.split("|")[0]), None)


def runs_of(root):
    """[(company, type, config, cond, run dir, bytes.log)] of an eval6 output or any tree of bytes.log"""
    pj = os.path.join(root, "plan.json")
    out = []
    if os.path.exists(pj):
        P = json.load(open(pj))
        meta = dict((c["name"], c) for c in P.get("configs", []))
        for r in P.get("runs", []):
            if r.get("phase") != "main":
                continue
            d = r["dir"] if os.path.isdir(r["dir"]) else os.path.join(root, "main", r["cfg"], r["cond"])  # moved OUT
            lg = next((x for x in (d + "/bytes.log", d + "/bytes.log.gz") if os.path.exists(x)), None)
            if lg:
                c = meta.get(r["cfg"], {})
                out.append((c.get("company") or "-", c.get("type") or "-", r["cfg"], r["cond"], d, lg))
        return out
    for lg in sorted(glob.glob(os.path.join(root, "**", "bytes.log*"), recursive=True)):
        if re.search(r"bytes\.log(\.gz)?$", lg):
            d = os.path.dirname(lg)
            out.append(("-", "-", os.path.basename(os.path.dirname(d)) or "-", os.path.basename(d), d, lg))
    return out


# ------------------------------------------------------------------ collect
def collect(a):
    keys = COUNTERS + ([] if not a.extra else [a.extra])
    rx = re.compile(a.extra) if a.extra else None
    rep = a.out or os.path.join(a.dirs[0], "report")
    os.makedirs(rep, exist_ok=True)
    srows, frows, seen = [], [], set()
    for root in a.dirs:
        for co, ty, cfg, cond, d, lg in runs_of(root):
            if (cfg, cond) in seen:   # the same run name in two OUTs: tell them apart by the OUT
                cond += "@" + os.path.basename(os.path.normpath(root))
            seen.add((cfg, cond))
            B = [b for b in blocks(lg) if "elapsed" in b[1]]
            if not B:
                continue
            base = dict(company=co, type=ty, config=cfg, cond=cond)
            ts = sorted(b[1]["elapsed"] for b in B)
            dts = sorted(y - x for x, y in zip(ts, ts[1:]) if y > x)
            short = 0.2 * dts[len(dts) // 2] if dts else 0   # a stub interval (e.g. STOP -> FINAL): its rates are noise
            prev = None
            for tag, h, v in B:
                t, dev, usr = h["elapsed"], h.get("nvmDeviceB", h.get("byte", 0)), h.get("nvmUserB", 0)
                row = lambda m, x: srows.append(dict(base, tag=tag, t_h="%.4f" % (t / 3600), user_TiB="%.4f" % (usr / TiB), dev_TiB="%.4f" % (dev / TiB), metric=m, value="%.6g" % x))
                for m, lab in (("hit_pct", "Hit Ratio"), ("nvm_hit_pct", "NVM Hit Ratio")):
                    x = pick(v, lab, "Since Last")
                    if x is not None:
                        row(m, x)
                if prev and t - prev[0] > short:
                    dt = t - prev[0]
                    if "ops" in h and "ops" in prev[1]:
                        row("kops_s", (h["ops"] - prev[1]["ops"]) * 1e3 / dt)
                    n0, n1 = pick(prev[2], "NVM bytes written (nand)", "Allocator"), pick(v, "NVM bytes written (nand)", "Allocator")
                    p0, p1 = pick(prev[2], "NVM bytes written (physical)", "Allocator"), pick(v, "NVM bytes written (physical)", "Allocator")
                    if None not in (n0, n1, p0, p1) and p1 > p0 and n1 > 0:
                        row("dev_waf", (n1 - n0) / (p1 - p0))
                    for k in set(keys[:len(COUNTERS)]) | (set(x for x in v if rx.search(x)) if rx else set()):
                        if k in v and k in prev[2]:
                            row(k.replace("navy_bc_", "") + "_per_s", (v[k] - prev[2][k]) / dt)
                if not prev or t - prev[0] > short:
                    prev = (t, h, v)
            # final: the last block; "_warm" = since the WARMUP block
            tag, h, v = B[-1]
            W = next((b for b in B if b[0] == "WARMUP"), None)
            g = lambda vv, lab: pick(vv, lab, "Allocator")
            f = dict(base, state="done" if os.path.exists(d + "/done") else ("killed" if os.path.exists(d + "/killed") else "running/failed"),
                     last_block=tag, elapsed_h=h["elapsed"] / 3600, user_TiB=h.get("nvmUserB", 0) / TiB, dev_TiB=h.get("nvmDeviceB", 0) / TiB, Mops=h.get("ops", 0))
            f["hit_pct_warm"] = pick(v, "Hit Ratio", "Since Warmup")
            f["nvm_hit_pct_warm"] = pick(v, "NVM Hit Ratio", "Since Warmup")
            f["hit_pct_cum"] = g(v, "Hit Ratio")
            phys, logi, nand = g(v, "NVM bytes written (physical)"), g(v, "NVM bytes written (logical)"), g(v, "NVM bytes written (nand)")
            f["app_waf"] = phys / logi if phys and logi else None
            if W:
                dt = h["elapsed"] - W[1]["elapsed"]
                f["kops_s_warm"] = (h["ops"] - W[1]["ops"]) * 1e3 / dt if dt > 0 and "ops" in h else None
                wp, wn = g(W[2], "NVM bytes written (physical)"), g(W[2], "NVM bytes written (nand)")
                ops = (h.get("ops", 0) - W[1].get("ops", 0)) * 1e6
                f["dev_B_per_op_warm"] = (h.get("nvmDeviceB", 0) - W[1].get("nvmDeviceB", 0)) / ops if ops > 0 else None
                f["byte_miss_pct_warm"] = byte_miss(lg)
                usr = h.get("nvmUserB", 0) - W[1].get("nvmUserB", 0)
                f["app_waf_user_warm"] = (h.get("nvmDeviceB", 0) - W[1].get("nvmDeviceB", 0)) / usr if usr > 0 else None
                f["dev_waf_warm"] = (nand - wn) / (phys - wp) if None not in (nand, wn, phys, wp) and phys > wp and nand else None
            for k in keys[:len(COUNTERS)] + (sorted(x for x in v if rx.search(x)) if rx else []):
                f[k.replace("navy_bc_", "")] = v.get(k)
            frows.append(f)
    if not frows:
        sys.exit("no bytes.log under %s" % " ".join(a.dirs))
    # relative to base of the same config (the comparison the evaluation is about)
    bs = dict((r["config"], r) for r in frows if r["cond"] == "base")
    for r in frows:
        b = bs.get(r["config"])
        for k in ("elapsed_h", "kops_s_warm"):
            r[k + "_vs_base_pct"] = 100 * (r[k] / b[k] - 1) if b and r.get(k) and b.get(k) else None
    order = lambda r: (r["config"], COND_ORDER.index(r["cond"]) if r["cond"] in COND_ORDER else 99, r["cond"])
    frows.sort(key=order)
    cols = list(dict.fromkeys(k for r in frows for k in r))
    fmt = lambda x: "" if x is None else ("%.6g" % x if isinstance(x, float) else str(x))
    with open(os.path.join(rep, "final.csv"), "w", newline="") as fp:
        w = csv.writer(fp)
        w.writerow(cols)
        for r in frows:
            w.writerow([fmt(r.get(k)) for k in cols])
    with open(os.path.join(rep, "series.csv"), "w", newline="") as fp:
        w = csv.DictWriter(fp, ["company", "type", "config", "cond", "tag", "t_h", "user_TiB", "dev_TiB", "metric", "value"])
        w.writeheader()
        w.writerows(srows)
    print("collected %d runs, %d series rows -> %s/{final,series}.csv" % (len(frows), len(srows), rep))
    return rep


# ------------------------------------------------------------------ svg
def nice(lo, hi, n=4):
    if hi <= lo:
        hi = lo + 1
    st = 10 ** math.floor(math.log10((hi - lo) / n))
    st *= next(m for m in (1, 2, 5, 10) if (hi - lo) / (st * m) <= n)
    a = math.floor(lo / st) * st
    return [a + i * st for i in range(int(math.ceil((hi - a) / st)) + 1)]


def human(x):
    if x is None:
        return "-"
    ax = abs(x)
    if ax >= 1e8:
        return "%.3g億" % (x / 1e8)
    if ax >= 1e4:
        return "%.3g万" % (x / 1e4)
    return "%.3g" % x


def color(conds, c):
    i = SLOT[c] if all(x in SLOT for x in conds) else conds.index(c)
    return "var(--s%d)" % i if i < len(SLOTS) else "var(--muted)"


def bars(title, unit, cfgs, conds, val):
    """grouped bars: x = config, one bar per condition"""
    W, H, L, T, B = 760, 260, 64, 34, 70
    vs = [val(c, d) for c in cfgs for d in conds if val(c, d) is not None]
    if not vs:
        return ""
    tk = nice(min(0, min(vs)), max(vs))
    y = lambda v: T + (H - T - B) * (1 - (v - tk[0]) / (tk[-1] - tk[0]))
    gw = (W - L - 10) / len(cfgs)
    bw = max(3, min(28, (gw - 12) / len(conds) - 2))
    s = ['<svg viewBox="0 0 %d %d" role="img"><title>%s</title>' % (W, H, html.escape(title))]
    s.append('<text x="%d" y="18" class="t">%s<tspan class="u"> %s</tspan></text>' % (L, html.escape(title), html.escape(unit)))
    for v in tk:
        s.append('<line x1="%d" x2="%d" y1="%.1f" y2="%.1f" class="g"/><text x="%d" y="%.1f" class="ax" text-anchor="end">%s</text>' % (L, W - 10, y(v), y(v), L - 6, y(v) + 4, human(v)))
    for i, c in enumerate(cfgs):
        x0 = L + i * gw + (gw - len(conds) * (bw + 2)) / 2
        for j, d in enumerate(conds):
            v = val(c, d)
            if v is None:
                continue
            x, y0, y1 = x0 + j * (bw + 2), y(max(v, 0)), y(min(v, 0))
            s.append('<rect x="%.1f" y="%.1f" width="%.1f" height="%.1f" rx="2" fill="%s"><title>%s / %s: %s %s</title></rect>' % (
                x, y0, bw, max(y1 - y0, 0.5), color(conds, d), html.escape(c), d, human(v), html.escape(unit)))
        s.append('<text x="%.1f" y="%d" class="ax" text-anchor="middle">%s</text>' % (L + (i + 0.5) * gw, H - B + 16, html.escape(c[-28:])))
    return "".join(s) + "</svg>"


def stacked(cfgs, conds, val):
    """retries by reason: one horizontal stacked bar per config x condition"""
    rows = [(c, d) for c in cfgs for d in conds if any(val(c, d, k) for k in RETRY)]
    if not rows:
        return ""
    W, L, R, rh = 760, 220, 90, 20
    H = 44 + rh * len(rows) + 30
    mx = max(sum(val(c, d, k) or 0 for k in RETRY) for c, d in rows) or 1
    x = lambda v: L + (W - L - R) * v / mx
    s = ['<svg viewBox="0 0 %d %d" role="img"><title>retry reasons</title>' % (W, H),
         '<text x="10" y="18" class="t">書込の再試行の内訳<tspan class="u"> 回(全期間)</tspan></text>']
    lx = 10
    for k, col in zip(RETRY, RETRY_COL):
        nm = k.replace("navy_bc_", "")
        s.append('<rect x="%d" y="28" width="10" height="10" rx="2" fill="%s"/><text x="%d" y="37" class="ax">%s</text>' % (lx, col, lx + 14, nm))
        lx += 24 + 7 * len(nm)
    for i, (c, d) in enumerate(rows):
        yy = 48 + i * rh
        s.append('<text x="%d" y="%d" class="ax" text-anchor="end">%s / %s</text>' % (L - 6, yy + 13, html.escape(c[-20:]), d))
        acc = 0
        for k, col in zip(RETRY, RETRY_COL):
            v = val(c, d, k) or 0
            if v:
                s.append('<rect x="%.1f" y="%d" width="%.1f" height="%d" fill="%s" stroke="var(--bg)" stroke-width="2"><title>%s / %s %s: %s</title></rect>' % (
                    x(acc), yy, max(x(acc + v) - x(acc), 1), rh - 4, col, html.escape(c), d, k.replace("navy_bc_", ""), human(v)))
            acc += v
        s.append('<text x="%.1f" y="%d" class="ax">%s</text>' % (x(acc) + 4, yy + 13, human(acc)))
    return "".join(s) + "</svg>"


def lines(title, unit, xl, series, conds):
    """series: {cond: [(x, y)]}"""
    pts = [p for v in series.values() for p in v]
    if not pts:
        return ""
    W, H, L, T, B = 370, 220, 56, 30, 34
    xt, yt = nice(0, max(p[0] for p in pts)), nice(min(0, min(p[1] for p in pts)), max(p[1] for p in pts))
    X = lambda v: L + (W - L - 10) * (v - xt[0]) / (xt[-1] - xt[0])
    Y = lambda v: T + (H - T - B) * (1 - (v - yt[0]) / (yt[-1] - yt[0]))
    s = ['<svg viewBox="0 0 %d %d" role="img"><title>%s</title>' % (W, H, html.escape(title)),
         '<text x="%d" y="16" class="t">%s<tspan class="u"> %s</tspan></text>' % (L - 46, html.escape(title), html.escape(unit))]
    for v in yt:
        s.append('<line x1="%d" x2="%d" y1="%.1f" y2="%.1f" class="g"/><text x="%d" y="%.1f" class="ax" text-anchor="end">%s</text>' % (L, W - 10, Y(v), Y(v), L - 4, Y(v) + 4, human(v)))
    for v in xt:
        s.append('<text x="%.1f" y="%d" class="ax" text-anchor="middle">%s</text>' % (X(v), H - B + 14, human(v)))
    s.append('<text x="%d" y="%d" class="ax" text-anchor="end">%s</text>' % (W - 10, H - 4, xl))
    for d in conds:
        p = sorted(series.get(d, []))
        if not p:
            continue
        col = color(conds, d)
        s.append('<polyline fill="none" stroke="%s" stroke-width="2" points="%s"/>' % (col, " ".join("%.1f,%.1f" % (X(a), Y(b)) for a, b in p)))
        s.extend('<circle cx="%.1f" cy="%.1f" r="5" fill="transparent"><title>%s  %s=%s: %s</title></circle>' % (X(a), Y(b), d, xl, human(a), human(b)) for a, b in p)
    return "".join(s) + "</svg>"


# ------------------------------------------------------------------ plot
BAR_METRICS = [("elapsed_h", "実行時間", "h"), ("elapsed_h_vs_base_pct", "実行時間の base 比", "%"),
               ("kops_s_warm", "スループット(warmup 後)", "kops/s"), ("hit_pct_warm", "ヒット率(warmup 後)", "%"),
               ("nvm_hit_pct_warm", "NVM ヒット率(warmup 後)", "%"), ("byte_miss_pct_warm", "バイトミス率(warmup 後)", "%"),
               ("dev_B_per_op_warm", "1 要求あたりのデバイス書込(warmup 後)", "B"), ("dev_waf_warm", "デバイス WAF(warmup 後)", ""),
               ("app_waf_user_warm", "アプリ WAF(デバイス書込 / ユーザー挿入、warmup 後)", ""), ("reinsertions", "再挿入", "回"),
               ("reinsertion_bytes", "再挿入の書込", "B"), ("reinsert_dropped_bytes", "残すと判定したのに空きがなく捨てた量", "B"), ("reinsert_deferred_drop", "再挿入の破棄", "回")]
SERIES_METRICS = [("kops_s", "スループット", "kops/s"), ("hit_pct", "ヒット率(区間)", "%"), ("dev_waf", "デバイス WAF(区間)", ""),
                  ("sr_no_free_per_s", "sr_no_free", "回/s"), ("sr_no_buffer_per_s", "sr_no_buffer", "回/s"),
                  ("insert_wait_rewrite_per_s", "insert_wait_rewrite", "回/s"), ("reinsertions_per_s", "再挿入", "回/s")]


def plot(a):
    rep = a.report
    F = list(csv.DictReader(open(os.path.join(rep, "final.csv"))))
    S = list(csv.DictReader(open(os.path.join(rep, "series.csv"))))
    num = lambda x: float(x) if x not in (None, "") else None
    cfgs = list(dict.fromkeys(r["config"] for r in F))
    conds = sorted(set(r["cond"] for r in F), key=lambda c: (COND_ORDER.index(c) if c in COND_ORDER else 99, c))
    fx = dict(((r["config"], r["cond"]), r) for r in F)
    v = lambda c, d, k: num(fx.get((c, d), {}).get(k))
    xk, xl = {"time": ("t_h", "時間 h"), "user": ("user_TiB", "ユーザー書込(logical) TiB"), "bytes": ("dev_TiB", "デバイス書込 TiB")}[a.x]
    ext = [x for x in conds if x in EXTRA]
    groups = [("", [x for x in conds if x not in EXTRA])] + ([("追加条件: ", [x for x in conds if x in ("base", "prop") or x in EXTRA])] if ext else [])
    out = []
    for name, cs in (g for g in groups if g[1]):
        cf = [c for c in cfgs if any((c, d) in fx for d in (ext if name else cs))]
        legend = "".join('<span class="lg"><i style="background:%s"></i>%s</span>' % (color(cs, d), d) for d in cs)
        out.append('<section><h2>%s終了時点の比較</h2><div class="legend">%s</div>' % (name, legend))
        for k, t, u in BAR_METRICS:
            out.append(bars(t, u, cf, cs, lambda c, d, k=k: v(c, d, k)))
        out.append(stacked(cf, cs, lambda c, d, k: v(c, d, SHORT(k))) + "</section>")
        for c in cf:
            out.append('<section><h2>%s時間変化: %s</h2><div class="legend">%s</div><div class="grid">' % (name, html.escape(c), legend))
            for m, t, u in SERIES_METRICS:
                ser = {}
                for r in S:
                    if r["config"] == c and r["metric"] == m:
                        ser.setdefault(r["cond"], []).append((float(r[xk]), float(r["value"])))
                out.append(lines(t, u, xl, dict((d, p) for d, p in ser.items() if d in cs), cs))
            out.append("</div></section>")
    cols = [k for k in F[0].keys() if k not in ("company", "type")]
    tb = "<tr>%s</tr>" % "".join("<th>%s</th>" % html.escape(k) for k in cols)
    tb += "".join("<tr>%s</tr>" % "".join("<td>%s</td>" % (human(num(r[k])) if re.fullmatch(r"-?[0-9.e+-]+", r[k] or "x") and k not in ("config", "cond") else html.escape(r[k])) for k in cols) for r in F)
    out.append('<section><h2>表(final.csv)</h2><div class="tbl"><table>%s</table></div></section>' % tb)
    css = ":root{--bg:#fff;--fg:#191919;--muted:#666;--grid:#e6e6e6;%s}" % "".join("--s%d:%s;" % i_c for i_c in enumerate(SLOTS))
    css += "@media (prefers-color-scheme:dark){:root{--bg:#191919;--fg:#efefef;--muted:#9c9c9c;--grid:#333;%s}}" % "".join("--s%d:%s;" % i_c for i_c in enumerate(SLOTS_DK))
    css += ("body{background:var(--bg);color:var(--fg);font:14px system-ui,sans-serif;margin:24px;max-width:1180px}"
            "svg{width:100%;max-width:760px;display:block;margin:8px 0 18px}.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(360px,1fr));gap:8px}"
            ".grid svg{max-width:420px}.t{font-size:14px;font-weight:600;fill:var(--fg)}.u,.ax{font-size:11px;fill:var(--muted)}"
            ".g{stroke:var(--grid);stroke-width:1}.legend{display:flex;flex-wrap:wrap;gap:14px;margin:6px 0}"
            ".lg i{display:inline-block;width:10px;height:10px;border-radius:2px;margin-right:5px}"
            ".tbl{overflow:auto}table{border-collapse:collapse;font-size:12px}td,th{border-bottom:1px solid var(--grid);padding:3px 8px;text-align:right;white-space:nowrap}"
            "h2{font-size:17px;margin-top:28px}p{color:var(--muted)}")
    doc = ('<!DOCTYPE html><html lang="ja"><head><meta charset="utf-8"><title>CacheLib 計測レポート</title><style>%s</style></head><body>'
           '<h1>CacheLib 計測レポート</h1><p>%d 実行 / 設定 %d / 条件 %s。マウスを重ねると値が出ます。数値の一覧は最後の表と final.csv、時間変化の元データは series.csv。</p>%s</body></html>') % (
        css, len(F), len(cfgs), ", ".join(conds), "".join(out))
    p = os.path.join(rep, "report.html")
    open(p, "w", encoding="utf-8").write(doc)
    print("charts -> %s" % p)


def main():
    if len(sys.argv) > 1 and sys.argv[1] not in ("collect", "plot", "-h", "--help"):
        sys.argv.insert(1, "all")
    ap = argparse.ArgumentParser(prog="eval6_report.py", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sp = ap.add_subparsers(dest="cmd")
    for n in ("collect", "all"):
        p = sp.add_parser(n)
        p.add_argument("dirs", nargs="+")
        p.add_argument("-o", "--out", default="")
        p.add_argument("--extra", default="", help="regex of more counters to collect")
        p.add_argument("--x", choices=["time", "user", "bytes"], default="time")
    p = sp.add_parser("plot")
    p.add_argument("report")
    p.add_argument("--x", choices=["time", "user", "bytes"], default="time")
    a = ap.parse_args()
    if a.cmd == "collect":
        collect(a)
    elif a.cmd == "plot":
        plot(a)
    elif a.cmd == "all":
        a.report = collect(a)
        plot(a)
    else:
        ap.print_help()


if __name__ == "__main__":
    main()
