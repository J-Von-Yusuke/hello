#!/usr/bin/env python3
"""eval6.py - the planner / monitor / budget / summary half of eval6.sh (run eval6.sh -h).

  plan    : 6 conditions x configs -> run directories (config.json, cmd.sh), CPU sets,
            static memory check, the safety checks; writes OUT/plan.json and OUT/runs.tsv
  mon     : samples the running cachebench processes (RSS, threads, CPU, cgroup memory,
            device bytes) and the whole system; enforces the log-size / free-disk guards
  budget  : calibration results -> one memory limit per process (OUT/budget.json)
  summary : bytes.log of every finished run -> OUT/summary.tsv
"""
import glob
import argparse, copy, hashlib, json, os, re, shlex, shutil, signal, stat, subprocess, sys, time

MiB, GiB, TiB = 1 << 20, 1 << 30, 1 << 40
MAIN = ["base", "norein", "sr", "sr_norein", "prop", "prop_nocap", "base_end"]   # the evaluation: 6 conditions + the drift check
EXTRA = ["orig", "base_cr16", "base_nobh"]       # one question each, only for the configs it applies to (why_skip)
CONDS = MAIN + EXTRA
CR_EXTRA = 16                                    # base_cr16: navyCleanRegions
DESC = {
    "base": "the config, NVM eviction Region-unit LRU in every condition (original CacheLib)",
    "base_cr16": "base with 16 clean Regions (configs with reinsertion): its reinsertions find a free Region, as in the SR mode",
    "base_nobh": "base without BigHash (KV configs with BigHash only): what dropping BigHash alone does",
    "norein": "the config, reinsertion off (Region-unit management only)",
    "sr": "the config + SR-unit eviction (SR = RU), its reinsertions to their own placement (--reinsert-placement)",
    "sr_norein": "the config + SR-unit eviction, reinsertion off",
    "prop": "the config + proposed method, Region LRU",
    "prop_nocap": "prop without the capacity allocation (no BMR protection)",
    "orig": "the config as it is, its own NVM eviction algorithm (FIFO / segmented FIFO kept)",
    "base_end": "base again after the other conditions (order / SSD-state drift check)",
}
DRIFT = ("kops_s_warm", "hit_pct_warm", "nvm_hit_pct_warm", "byte_miss_pct_warm", "app_waf", "dev_waf_warm")
DRIFT_WARN = 0.25   # base_end - base (order + noise) above this share of the largest condition effect: not separable
# keys of the patch: they must come from the conditions, never from the source config
OURS = re.compile(r"^(proposed|navySuperRegion\w*|navyCleanSuperRegions|navyAdoptSR|navyRuhUpdate|navyTrimOnReclaim|"
                  r"navyPlacement\w*|navyUseSplitThreshold|navyMaxPlacementIds|navyOtsu\w*|navyCapacity\w*|navyGhostFrac|"
                  r"navyReinsertionCb|navyReinsertPlacement|navyBigHashMode|navyBigHashCb|navyNemo\w*|navySfifo\w*|"
                  r"navySimFdp\w*|nvmAdmissionDram\w*)$")
PERSIST = ("cacheDir", "usePosixShm")   # persistence is not used in these experiments
KV_GENERATORS = ("replay", "binary-replay")
NAME_OK = re.compile(r"[A-Za-z0-9_.+-]+$")   # COMPANY / TYPE: they become part of directory names
LISTS = {"M": "COMPANIES", "T": "TYPES"}


def die(msg):
    print("ERROR: " + msg, file=sys.stderr)
    sys.exit(2)


def tob(s):
    """'15TiB' -> 15*2^40, '30GB' -> 30e9, '1000' -> 1000"""
    m = re.fullmatch(r"([0-9.]+)\s*([KMGT]?)(i?)B?", str(s))
    if not m:
        die("bad size: %s" % s)
    k = "KMGT".find(m.group(2)) + 1
    return int(float(m.group(1)) * ((1024 if m.group(3) else 1000) ** k))


def hum(b):
    for u in ("B", "KiB", "MiB", "GiB", "TiB", "PiB"):
        if abs(b) < 1024 or u == "PiB":
            return "%.1f%s" % (b, u)
        b /= 1024.0


def rd(p, d=None):
    try:
        with open(p) as f:
            return f.read().strip()
    except OSError:
        return d


def cpulist(s):
    out = []
    for part in filter(None, s.replace(" ", "").split(",")):
        a, _, b = part.partition("-")
        out += range(int(a), int(b or a) + 1)
    return out


def cpustr(cpus):
    cpus, out, i = sorted(cpus), [], 0
    while i < len(cpus):
        j = i
        while j + 1 < len(cpus) and cpus[j + 1] == cpus[j] + 1:
            j += 1
        out.append(str(cpus[i]) if i == j else "%d-%d" % (cpus[i], cpus[j]))
        i = j + 1
    return ",".join(out)


def kvparse(s):
    """'a=1/b=x' -> {'a': 1, 'b': 'x'} (typed)"""
    d = {}
    for item in filter(None, s.split("/")):
        k, _, v = item.partition("=")
        for cast in (int, float, str):
            try:
                d[k] = cast(v)
                break
            except ValueError:
                pass
    return d


# ------------------------------------------------------------------ machine
def cores():
    """physical cores of the online CPUs, as [(numa node, [cpus])] in node/package/core order.
    SMT siblings stay together: two runs never share a physical core."""
    by = {}
    for c in cpulist(rd("/sys/devices/system/cpu/online", "0")):
        base = "/sys/devices/system/cpu/cpu%d" % c
        node = next((int(n[4:]) for n in os.listdir(base) if re.fullmatch(r"node\d+", n)), 0)
        t = base + "/topology/"
        key = (node, int(rd(t + "physical_package_id", 0) or 0), int(rd(t + "die_id", 0) or 0), int(rd(t + "core_id", c) or c))
        by.setdefault(key, []).append(c)
    return [(k[0], v) for k, v in sorted(by.items())]


def cpusets(n, reserve, explicit, devnodes):
    """n equal CPU sets of whole physical cores + the rest (reserved: OS, monitors)"""
    cs = cores()
    allc = sorted(c for _, cp in cs for c in cp)
    if explicit:
        sets = [cpulist(x) for x in explicit.split(";")]
        if len(sets) != n:
            die("--cpusets gives %d sets for %d devices" % (len(sets), n))
        used = set(c for s in sets for c in s)
        bad = used - set(allc)
        if bad:
            die("--cpusets: CPUs %s are not online" % cpustr(bad))
        return sets, [c for c in allc if c not in used], ["?"] * n
    per = (len(cs) - reserve) // n
    if per < 1:
        die("%d online physical cores: too few for %d runs + %d reserved" % (len(cs), n, reserve))
    r = reserve + (len(cs) - reserve) % n          # leftover cores join the reserve
    groups = [cs[r + i * per: r + (i + 1) * per] for i in range(n)]
    nodes = [sorted(set(nd for nd, _ in g)) for g in groups]
    # a device gets the set on its own NUMA node when there is one (IRQs and DMA stay local)
    order, free = [], list(range(n))
    for dn in devnodes:
        pick = next((i for i in free if dn >= 0 and nodes[i] == [dn]), free[0])
        free.remove(pick)
        order.append(pick)
    sets = [[c for _, cp in groups[i] for c in cp] for i in order]
    res = [c for _, cp in cs[:r] for c in cp]
    return sets, res, ["+".join(map(str, nodes[i])) for i in order]


def meminfo():
    m = {}
    for line in (rd("/proc/meminfo", "") or "").splitlines():
        k, _, v = line.partition(":")
        m[k] = int(v.split()[0]) * 1024 if v.split() else 0
    return m


def mounted_sources():
    src = set()
    for f, col in (("/proc/mounts", 0), ("/proc/swaps", 0)):
        for line in (rd(f, "") or "").splitlines()[(1 if "swaps" in f else 0):]:
            p = line.split()[col] if line.split() else ""
            if p.startswith("/dev/"):
                src.add(os.path.basename(os.path.realpath(p)))
    return src


def blkname_of_path(p):
    """block device name a file lives on (sda1, nvme0n1p2, dm-0, ...) or None"""
    try:
        st = os.stat(p)
    except OSError:
        return None
    link = "/sys/dev/block/%d:%d" % (os.major(st.st_dev), os.minor(st.st_dev))
    return os.path.basename(os.path.realpath(link)) if os.path.exists(link) else None


def fs_type(p):
    best, typ = "", "?"
    for line in (rd("/proc/mounts", "") or "").splitlines():
        f = line.split()
        if len(f) > 2 and (p == f[1] or p.startswith(f[1].rstrip("/") + "/")) and len(f[1]) > len(best):
            best, typ = f[1], f[2]
    return typ


def devinfo(path):
    d = {"path": path, "blk": False, "name": os.path.basename(path), "size": 0, "lba": 512,
         "serial": "", "model": "", "fw": "", "numa": -1, "link": "", "partition": False}
    try:
        d["blk"] = stat.S_ISBLK(os.stat(path).st_mode)
    except OSError:   # a file device (tests) is created by cachebench: its directory must exist
        dd = os.path.dirname(path) or "."
        d["missing"] = dd == "/dev" or not os.path.isdir(dd)   # /dev/nvme*: a real device that is not there
        return d
    if not d["blk"]:
        return d
    name = os.path.basename(os.path.realpath(path))
    sb = "/sys/class/block/" + name
    d.update(name=name, size=int(rd(sb + "/size", 0)) * 512, lba=int(rd(sb + "/queue/logical_block_size", 512)),
             partition=os.path.exists(sb + "/partition"))
    dv = os.path.realpath(sb + "/device")
    d.update(serial=rd(dv + "/serial", ""), model=rd(dv + "/model", ""), fw=rd(dv + "/firmware_rev", ""))
    for cand in [dv + "/device"] + [os.path.join(dv, x, "device") for x in sorted(os.listdir(dv)) if re.fullmatch(r"nvme\d+", x)] if os.path.isdir(dv) else []:
        if os.path.exists(cand + "/numa_node"):
            d["numa"] = int(rd(cand + "/numa_node", -1))
            d["link"] = "%s x%s" % (rd(cand + "/current_link_speed", "?"), rd(cand + "/current_link_width", "?"))
            break
    return d


def fdp_ru_bytes(path):
    """nominal size of a reclaim unit of the FDP namespace (nvme fdp configs: runs); 0 = unknown"""
    try:
        eg = re.search(r"endgid\s*:\s*(\d+)", subprocess.check_output(["nvme", "id-ns", path], stderr=subprocess.DEVNULL, timeout=20).decode()).group(1)
        out = subprocess.check_output(["nvme", "fdp", "configs", path, "-e", eg], stderr=subprocess.DEVNULL, timeout=20).decode()
        return int(re.search(r"(?im)^\s*(?:reclaim unit nominal size|runs)\s*:\s*(0x[0-9a-f]+|\d+)", out).group(1), 0)
    except (OSError, subprocess.SubprocessError, AttributeError, ValueError):
        return 0


def ru_divisor(ru, unit, want, lo=16 * MiB, hi=256 * MiB):
    """as ruDivisor() of NavySetup.cpp: the multiple of unit dividing ru, in [lo, hi], nearest to want"""
    if not unit or ru % unit:
        return 0
    n, best = ru // unit, 0
    for d in range(1, int(n ** 0.5) + 1):
        if n % d == 0:
            for c in (d, n // d):
                v = c * unit
                if lo <= v <= hi and (not best or abs(v - want) < abs(best - want)):
                    best = v
    return best


# ------------------------------------------------------------------ plan
SRC = ("sr", "sr_norein", "prop", "prop_nocap")    # the conditions in SR mode


def why_skip(c, src, cond):
    """an extra condition that would repeat base for this config -> the reason, else "" """
    cc = src["cache_config"]
    if cond == "orig" and not cc.get("navySegmentedFifoSegmentRatio"):
        return "no navySegmentedFifoSegmentRatio, the config is LRU already"
    if cond == "base_nobh" and not (c["kv"] and int(cc.get("navyBigHashSizePct", 0)) > 0):
        return "no BigHash in the config" if c["kv"] else "not a KV config"
    if cond == "base_cr16" and not (cc.get("navyHitsReinsertionThreshold") or cc.get("navyProbabilityReinsertionThreshold")):
        return "no reinsertion in the config"
    if cond == "base_cr16" and c["clean_regions"] >= CR_EXTRA:
        return "base has %d clean Regions" % c["clean_regions"]
    return ""


def gen(src, srcdir, cond, dev, a, info):
    """one condition of one config -> (config dict, notes)"""
    c, t = copy.deepcopy(src["cache_config"]), copy.deepcopy(src["test_config"])
    for k in list(c):
        if k in PERSIST or OURS.match(k):
            del c[k]
    t["numOps"] = 10 ** 12                      # the run ends by the byte axis or at the end of the trace
    t["repeatTraceReplay"] = False
    if not t.get("configPath"):
        t["configPath"] = srcdir                # relative trace names
    c.update({"nvmCachePaths": [dev["path"]], "truncateNvmFile": not dev["blk"], "printNvmCounters": True,
              "navyBlockSize": max(int(c.get("navyBlockSize", 4096)), dev["lba"]),
              "navyNumInmemBuffers": info["bufs"], "navyParcelMemoryMB": info["parcel_mb"],
              "nvmCacheSizeMB": info["nvm_mb"]})
    if dev["blk"]:
        c["writeAmpDeviceList"] = [dev["name"]]
    else:
        c.pop("writeAmpDeviceList", None)
    if info.get("region_mb") and cond in SRC:    # SR mode: a divisor of the RU; the others keep the config's Region
        c["navyRegionSizeMB"] = info["region_mb"]
    if "clean_regions" in info:  # the config's, capped (plan)
        c["navyCleanRegions"] = info["clean_regions"]
        c["navyCleanRegionThreads"] = info["clean_threads"]      # common to every condition (--clean-threads)
    if cond == "base_cr16":
        c.update({"navyCleanRegions": CR_EXTRA, "navyNumInmemBuffers": max(info["bufs"], 2 * CR_EXTRA)})
    if info["kv"] and cond in SRC + ("base_nobh",):   # KV: no BigHash in base_nobh and the SR conditions; base / norein keep the config's
        c["navyBigHashSizePct"] = 0
    if a.fdp == "on":
        c.update({"navyEnableIoUring": True, "deviceEnableFDP": True, "navyQDepth": max(int(c.get("navyQDepth", 0)), 1)})
    else:
        c.pop("deviceEnableFDP", None)
    if cond in ("norein", "sr_norein"):
        c.pop("navyHitsReinsertionThreshold", None)
        c.pop("navyProbabilityReinsertionThreshold", None)
    p = {}
    if cond in SRC:
        p["superRegion"] = {"sizeMB": a.sr_mb, "clean": a.clean_sr}   # FDP on: the RU size (RUAMW) replaces sizeMB
        if a.fdp == "sim":
            c.update({"navySimFdpPlacementHandles": 8, "navySimFdpRuSizeMB": a.sr_mb})
    if cond == "sr" and (c.get("navyHitsReinsertionThreshold") or c.get("navyProbabilityReinsertionThreshold")):
        # the config's own reinsertion policy decides (no cb); the kept objects go where prop's go
        p["reinsertion"] = {"placement": a.reinsert_placement, "cb": False}
    if cond in ("prop", "prop_nocap"):
        p["classifier"] = dict({"type": "otsu"}, **kvparse(a.otsu))
        cb = (True if a.reinsert == "on" else kvparse(a.reinsert)) if a.reinsert else False
        p["reinsertion"] = {"placement": a.reinsert_placement, "cb": cb}
        if cb:   # CbReinsert decides instead of the hits / probability policy, which is never called
            c.pop("navyHitsReinsertionThreshold", None)
            c.pop("navyProbabilityReinsertionThreshold", None)
        if cond == "prop":
            p["capacity"] = dict({"policy": a.cap_policy}, **kvparse(a.cap_params))
    if cond != "orig":   # one eviction algorithm in every condition: Region-unit LRU (the SR conditions: per SR)
        c.pop("navySegmentedFifoSegmentRatio", None)
    if p:
        c["proposed"] = p
    return {"cache_config": c, "test_config": t}


def mem_static(c):
    """bytes a process needs for sure (DRAM cache, buffers, parcels, hash tables); index, trace
    replay, ghost and stacks are measured by the calibration"""
    region = int(c.get("navyRegionSizeMB", 16)) * MiB
    bufs = max(int(c.get("navyNumInmemBuffers", 30)), 2 * int(c.get("navyCleanRegions", 1)))
    ht = (4 << int(c.get("htBucketPower", 22))) + (4 << int(c.get("chainedItemHtBucketPower", 22)))
    return {"dram": int(c.get("cacheSizeMB", 0)) * MiB, "buffers": bufs * region,
            "parcel": int(c.get("navyParcelMemoryMB", 1024)) * MiB, "hashtable": ht, "misc": GiB}


def static_max(src, c, dev, a, conds=("base", "prop")):
    """mem_static of the condition that needs the most (the Region, so the buffers, differ between base and prop)"""
    return max((mem_static(gen(src, c["srcdir"], x, dev, a, c)["cache_config"]) for x in conds), key=lambda m: sum(m.values()))


def load_list(path, W, X):
    """the config list (a bash file: CONFIG_DIR, COMPANIES, TYPES, CONFIGS) -> rows for the plan,
    and [(path, company, type)] of the entries that run: entry on, its company on and its type on"""
    sh = ('CONFIG_DIR="${CONFIG_DIR:-}"; COMPANIES=(); TYPES=(); CONFIGS=(); . <(tr -d "\\r" < "$1") >&2 || exit 3; '
          'printf "D\\t%s\\n" "$CONFIG_DIR"; '
          'for x in ${COMPANIES[@]+"${COMPANIES[@]}"}; do printf "M\\t%s\\n" "$x"; done; '
          'for x in ${TYPES[@]+"${TYPES[@]}"}; do printf "T\\t%s\\n" "$x"; done; '
          'for x in ${CONFIGS[@]+"${CONFIGS[@]}"}; do printf "C\\t%s\\n" "$x"; done')
    if not os.path.isfile(path):
        die("config list %s not found" % path)
    r = subprocess.run(["bash", "-c", sh, "eval6-list", path], stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True)
    if r.returncode:
        die("config list %s: %s" % (path, r.stderr.strip() or "bash rc %d" % r.returncode))
    sw, cdir, ents = {"M": {}, "T": {}}, "", []
    for line in r.stdout.splitlines():
        k, _, v = line.partition("\t")
        v = v.strip()
        if k == "D":
            cdir = v
        elif k in sw:
            f = [x.strip() for x in v.split("|")]
            if len(f) != 2 or f[0] not in ("0", "1") or not NAME_OK.match(f[1]):
                X.append('config list: %s entry %r is not "1|NAME" or "0|NAME" (NAME: letters, digits, _ . + -)' % (LISTS[k], v))
            elif f[1] in sw[k]:
                X.append("config list: %s has %s twice" % (LISTS[k], f[1]))
            else:
                sw[k][f[1]] = f[0] == "1"
        elif k == "C" and v:
            ents.append(v)
    cdir = os.path.abspath(cdir or os.path.dirname(os.path.abspath(path)))
    rows, on = [], []
    for v in ents:
        f = [x.strip() for x in v.split("|")]
        if len(f) != 4 or f[0] not in ("0", "1") or not NAME_OK.match(f[1]) or not NAME_OK.match(f[2]) or not f[3]:
            X.append('config list: CONFIGS entry %r is not "on|COMPANY|TYPE|path" (on: 1 or 0)' % v)
            continue
        e, co, ty, rel = f
        p = os.path.normpath(os.path.join(cdir, rel))
        off = [] if e == "1" else ["entry off"]
        for k, nm in (("M", co), ("T", ty)):
            what = "company" if k == "M" else "type"
            if sw[k] and nm not in sw[k]:      # a name that is not in the switch list: a typo
                (X if e == "1" else W).append("config list: %s %r (%s) is not in %s: %s" % (what, nm, rel, LISTS[k], " ".join(sw[k])))
                off.append("%s %s unknown" % (what, nm))
            elif sw[k] and not sw[k][nm]:
                off.append("%s %s off" % (what, nm))
        if not os.path.isfile(p):
            (X if not off else W).append("config list: %s not found (%s)" % (rel, p))
            off.append("file missing")
        rows.append({"on": not off, "company": co, "type": ty, "rel": rel, "why": ", ".join(off)})
        if not off:
            if any(p == x[0] for x in on):
                X.append("config list: %s is on twice" % rel)
                rows[-1]["why"] = "twice"
                rows[-1]["on"] = False
                continue
            on.append((p, co, ty))
    return {"file": os.path.abspath(path), "dir": cdir, "companies": sw["M"], "types": sw["T"], "rows": rows}, on


def follow_ssds(O, devs):
    """the records of an earlier plan name SSDs by /dev path, which a reboot may give to another SSD: find them
    again by serial number (+ namespace). -> ({name in the records: name now}, {serial/ns: name}) for this plan.
    An SSD that is not given now and whose old name went to another one is recorded as gone:<serial/ns>"""
    key = lambda serial, name: "%s/%s" % (serial, (re.search(r"n\d+$", name) or [""])[0])
    known = dict(O.get("ssd") or dict((key(d["serial"], d["name"]), d["path"]) for d in O.get("devices", []) if d.get("serial")))
    now = dict((key(d["serial"], d["name"]), d["path"]) for d in devs if d["serial"])
    move = {}
    for k, old in known.items():
        new = now.get(k) or ("gone:" + k if old in now.values() else old)
        if new != old:
            move[old] = new
    return move, dict(((k, move.get(v, v)) for k, v in known.items()), **now)


def plan(a):
    out = os.path.abspath(a.out)
    os.makedirs(out, exist_ok=True)
    W, X = [], []                                 # warnings, errors (errors stop a real run)
    devs = [devinfo(p) for p in a.devices]
    mnt = mounted_sources()
    for d in devs:
        if d.get("missing"):
            (W if a.dry_run else X).append("device %s does not exist" % d["path"])
        elif d["blk"]:
            if d["partition"]:
                X.append("%s is a partition: give the namespace (/dev/nvmeXnY), the Trim covers the whole namespace" % d["path"])
            if any(m == d["name"] or m.startswith(d["name"] + "p") for m in mnt):
                X.append("%s (or a partition of it) is mounted or used as swap" % d["path"])
        elif a.fdp == "on":
            X.append("%s is not a block device: --fdp on needs NVMe FDP namespaces" % d["path"])
    prev = os.path.abspath(a.prev or out)      # the experiment (a dry run of it writes elsewhere and only reads it)
    old = os.path.join(prev, "plan.json")    # resume: an SSD is its serial number, whatever /dev name it has now
    O = json.load(open(old)) if os.path.exists(old) else {}
    move, ssds = follow_ssds(O, devs)
    for x, y in sorted(move.items()):
        W.append("%s is now %s (same serial number): the records of the earlier runs follow" % (x, y))
    moved = lambda x: move.get(x, x)
    names = [d["name"] for d in devs]
    if len(set(names)) != len(names):
        X.append("a device is given twice")
    ser = [d["serial"] for d in devs if d["serial"]]
    if len(set(ser)) != len(ser):
        W.append("two devices report the same serial (namespaces of one SSD?): they share the controller")

    sets, res, setnodes = cpusets(len(devs), a.reserve_cores, a.cpusets, [d["numa"] for d in devs])
    mi = meminfo()
    memtotal = mi.get("MemTotal", 0)
    reserve = min(16 * GiB, memtotal // 8) if a.mem_reserve == "auto" else tob(a.mem_reserve)
    # order: every condition that sends no RU Update (extra ones included), then the SR conditions, base_end last (drift)
    cl = [x for x in (a.conds or ",".join(MAIN)).split(",") if x]
    ex = a.extra if a.extra != "auto" else ("none" if a.conds else ",".join(EXTRA))
    ex = [x for x in ex.split(",") if x and x != "none"]
    for x in cl + ex + ([] if a.calib_conds == "all" else a.calib_conds.split(",")):
        if x not in CONDS:
            die("unknown condition %s (%s)" % (x, " ".join(CONDS)))
    for x in ex:
        if x not in EXTRA:
            die("--extra takes %s (not %s)" % (" ".join(EXTRA), x))
    ex = list(dict.fromkeys([x for x in cl if x in EXTRA] + ex))
    cl = list(dict.fromkeys(x for x in cl if x not in EXTRA))
    if "base_end" in cl and "base" not in cl:
        W.append("--conds has base_end without base: the drift check has nothing to compare")
    # RU Updates (I/O Management Send) go to a real device only in the SR conditions, and only when they are allowed
    if a.fdp == "on" and a.ruh_update == "no":
        sr = [x for x in cl if x in SRC]
        if sr and a.conds:
            X.append("--conds has %s: they send RU Updates to the device, and --ruh-update is no" % ",".join(sr))
        elif sr:
            W.append("%s are left out: they send RU Updates to the device (--ruh-update no)" % ", ".join(sr))
            cl = [x for x in cl if x not in SRC]
        if a.calib:
            a.calib_conds = ",".join([x for x in (CONDS if a.calib_conds == "all" else a.calib_conds.split(",")) if x not in SRC + ("base_end",)] or ["base"])
    sr = [x for x in cl if x in SRC]
    a.conds = ",".join([x for x in cl if x not in SRC + ("base_end",)] + ex + sr + (["base_end"] if "base_end" in cl else []))
    if a.fdp == "on" and a.calib and any(x in SRC for x in a.calib_conds.split(",")):
        W.append("calib runs SR conditions (RU Updates) before the main runs; --calib-conds base avoids it")
    has_sr = any(x in SRC for x in a.conds.split(",") + (a.calib_conds.split(",") if a.calib else []))

    # configs -> batches of len(devs): config i of a batch runs on device i
    cfgs, seen, lst = [], {}, None
    srcs = [(os.path.abspath(x), "", "") for x in a.configs]
    if a.list:
        lst, on = load_list(a.list, W, X)
        srcs = on + srcs
    for path, co, ty in srcs:
        try:
            src = json.load(open(path))
        except (OSError, ValueError) as e:
            die("config %s: %s" % (path, e))
        if "cache_config" not in src or "test_config" not in src:
            die("config %s: needs cache_config and test_config" % path)
        nm = re.sub(r"\.json$", "", os.path.basename(path))
        if co:
            nm = "%s-%s-%s" % (co, ty, nm)
        seen[nm] = seen.get(nm, 0) + 1
        if seen[nm] > 1:
            nm += "_%d" % seen[nm]
        cc, tc = src["cache_config"], src["test_config"]
        gen_ = tc.get("generator", "")
        kv = {"yes": True, "no": False}.get(a.kv, gen_ in KV_GENERATORS)
        c = {"name": nm, "company": co, "type": ty, "src": path, "srcdir": os.path.dirname(path), "generator": gen_, "kv": kv,
             "dram_mb": int(cc.get("cacheSizeMB", 0)), "parcel_mb": a.parcel_mb or int(cc.get("navyParcelMemoryMB", 1024)),
             "bufs": a.bufs or int(cc.get("navyNumInmemBuffers", 30)), "notes": []}
        for k in PERSIST:
            if k in cc:
                W.append("%s: %s=%r removed (persistence is not used)" % (nm, k, cc[k]))
        dropped = [k for k in cc if OURS.match(k)]
        if dropped:
            W.append("%s: proposed-method keys in the source config removed (the conditions set them): %s" % (nm, ", ".join(dropped)))
        if "navySegmentedFifoSegmentRatio" in cc:
            c["notes"].append("navySegmentedFifoSegmentRatio %s removed: LRU in every condition but orig" % cc["navySegmentedFifoSegmentRatio"])
        if tc.get("repeatTraceReplay"):
            c["notes"].append("repeatTraceReplay true -> false")
        if not cc.get("navyHitsReinsertionThreshold") and not cc.get("navyProbabilityReinsertionThreshold"):
            W.append("%s: no reinsertion in the config: norein = base and sr_norein = sr (identical runs)" % nm)
        if kv and int(cc.get("navyBigHashSizePct", 0)) > 0:
            c["notes"].append("KV: BigHash %s%% -> 0 in base_nobh / sr / sr_norein / prop / prop_nocap (base / norein keep it)" % cc["navyBigHashSizePct"])
        if int(cc.get("navyQDepth", 0)) > 1 and not cc.get("navyMaxNumReads"):
            c["notes"].append("navyQDepth %s without navyMaxNumReads: the reader / writer threads fall back to sync IO (a depth of 1 each, "
                              "BigHash writes without an FDP placement); only the Region flushes use the depth" % cc["navyQDepth"])
        if a.fdp == "on" and not int(cc.get("navyQDepth", 0)):
            c["notes"].append("navyQDepth 0 -> 1 (FDP needs async IO)")
        # traces: where they live
        names_ = tc.get("traceFileNames") or ([tc["traceFileName"]] if tc.get("traceFileName") else [])
        base = tc.get("configPath") or c["srcdir"]
        c["traces"] = []
        for tn in names_:
            tp = tn if os.path.isabs(tn) else os.path.join(base, tn)
            sz = os.path.getsize(tp) if os.path.exists(tp) else -1
            c["traces"].append({"path": tp, "size": sz, "fs": fs_type(tp), "on": blkname_of_path(tp)})
            if sz < 0:
                (W if a.dry_run else X).append("%s: trace not found: %s" % (nm, tp))
        cfgs.append((c, src))
    if not cfgs:
        die("no config is on (-c FILE, -C LIST)" + "".join("\n  FAIL  " + x for x in X))
    nd = len(devs)
    # resume: what is finished stays valid wherever it ran. A config keeps the parcel size of its finished runs
    # (the batch no longer decides it); the devices and the parallel partners may change (degraded devices, other on/off)
    ostat = {}
    for r in O.get("runs", []):
        ostat.setdefault(r["cfg"], []).append(os.path.exists(r["dir"] + "/done"))
    oparcel = dict((oc["src"], oc["parcel_mb"]) for oc in O.get("configs", []) if any(ostat.get(oc["name"], [])))
    for c, _ in cfgs:
        c["parcel_fixed"] = c["src"] in oparcel and not a.parcel_mb
        if c["parcel_fixed"] and oparcel[c["src"]] != c["parcel_mb"]:
            c["notes"].append("navyParcelMemoryMB %d -> %d (as in its finished runs)" % (c["parcel_mb"], oparcel[c["src"]]))
            c["parcel_mb"] = oparcel[c["src"]]
    chunk = lambda ids: [ids[i:i + nd] for i in range(0, len(ids), nd)]
    batches = chunk(list(range(len(cfgs))))        # calibration (all devices at once)
    if a.calib and len(cfgs) % nd:
        W.append("%d configs on %d devices: the last calibration batch runs %d at once (the other devices wait)" % (len(cfgs), nd, len(cfgs) % nd))

    # Region and clean regions: the SR mode takes its Region from the RU (the divisor nearest to the config's); the
    # other conditions keep the config's, and without an SR condition the RU size is not even read. navyCleanRegions stays as in the config unless it is above --clean-regions (4 = 8 in-memory buffers:
    # navyCleanRegions x 2 is the lowest buffer count). navyCleanRegionThreads is --clean-threads in every condition;
    # NavyConfig needs threads <= navyCleanRegions + 1, so navyCleanRegions is raised to threads - 1 where it is below
    ru_b = int(a.ru_mb) * MiB if a.ru_mb else (next((fdp_ru_bytes(d["path"]) for d in devs if d["blk"]), 0) if a.fdp == "on" and has_sr else 0) or a.sr_mb * MiB
    for c, src in cfgs:
        want = int(src["cache_config"].get("navyRegionSizeMB", 16)) * MiB
        ocr = int(src["cache_config"].get("navyCleanRegions", 1))
        c["clean_regions"] = cr = max(min(ocr, a.clean_regions), a.clean_threads - 1)
        c["clean_threads"] = a.clean_threads
        if cr != ocr:
            c["notes"].append("navyCleanRegions %d -> %d (cap --clean-regions %d, at least --clean-threads - 1; bufs >= %d)" % (ocr, cr, a.clean_regions, 2 * cr))
        oct_ = int(src["cache_config"].get("navyCleanRegionThreads", 1))
        if oct_ != a.clean_threads:
            c["notes"].append("navyCleanRegionThreads %d -> %d (--clean-threads, every condition)" % (oct_, a.clean_threads))
        for x in (x for x in EXTRA if x in a.conds.split(",") and why_skip(c, src, x)):
            c["notes"].append("%s skipped: %s (it would be the same run as base)" % (x, why_skip(c, src, x)))
        if not has_sr:
            continue
        rg = ru_divisor(ru_b, max(max(d["lba"] for d in devs), 4096), want)
        if not rg:
            W.append("%s: RU %s has no divisor in [16, 256] MiB: the Region of the SR conditions stays %s" % (c["name"], hum(ru_b), hum(want)))
            continue
        c["region_mb"], c["ru_b"] = rg // MiB, ru_b
        if rg != want:
            c["notes"].append("SR conditions: Region %s -> %d MiB (a divisor of the RU %s); the others keep the config's" % (want // MiB, rg // MiB, hum(ru_b)))

    # sizes per config (NVM fits every device it may run on)
    for i, (c, src) in enumerate(cfgs):
        d = min(devs, key=lambda x: x["size"])          # any device may run any config (degraded devices)
        nvm = int(src["cache_config"].get("nvmCacheSizeMB", 0))
        if not nvm:
            nvm = d["size"] // GiB * 1024 if d["blk"] else 0
            c["notes"].append("nvmCacheSizeMB not set: whole device (%s)" % hum(nvm * MiB))
            if not nvm:
                X.append("%s: nvmCacheSizeMB not set and %s is not a block device" % (c["name"], d["path"]))
        c["nvm_mb"] = nvm
        # SuperRegion mode refuses to start below placements + clean SRs + 1 (prop: 2 otsu classes; ii adds 1, ii_per_hint 2)
        srb = c.get("ru_b") or a.sr_mb * MiB
        npl = {"ii": 3, "ii_per_hint": 4}.get(a.reinsert_placement, 2)
        if nvm and nvm * MiB // srb - 1 < npl + a.clean_sr + 1 and any(x in SRC for x in a.conds.split(",")):
            X.append("%s: NVM %s holds %d SRs of %s (one is metadata), the SR conditions need %d (placements %d + --clean-sr %d + 1)" % (
                c["name"], hum(nvm * MiB), nvm * MiB // srb, hum(srb), npl + a.clean_sr + 2, npl, a.clean_sr))
        if d["blk"] and nvm * MiB > d["size"]:
            X.append("%s: nvmCacheSizeMB %s > device %s (%s)" % (c["name"], hum(nvm * MiB), d["path"], hum(d["size"])))
        if d["blk"] and nvm * MiB < 0.9 * d["size"]:
            W.append("%s: NVM %s is %.0f%% of %s: the unused %s is spare area for the device GC, so the device WAF "
                     "stays near 1 in every condition" % (c["name"], hum(nvm * MiB), 100.0 * nvm * MiB / d["size"], d["name"], hum(d["size"] - nvm * MiB)))
        if tob(a.warmup) < nvm * MiB:
            W.append("%s: warmup %s does not write the NVM (%s) even once" % (c["name"], a.warmup, hum(nvm * MiB)))
        for tr in c["traces"]:
            if tr["on"] and any(tr["on"] == x["name"] or tr["on"].startswith(x["name"] + "p") for x in devs):
                X.append("%s: trace %s is on a test device" % (c["name"], tr["path"]))
            if tr["fs"] in ("tmpfs", "ramfs") and tr["size"] > 0:
                W.append("%s: trace %s is on %s: its %s comes out of the RAM" % (c["name"], tr["path"], tr["fs"], hum(tr["size"])))

    need = {}
    for i, (c, _) in enumerate(cfgs[:nd]):     # file devices (tests): the files of one batch exist at once
        d = devs[i]
        if not d["blk"] and not d.get("missing"):
            dd = os.path.dirname(d["path"]) or "."
            need[dd] = need.get(dd, 0) + c["nvm_mb"] * MiB
    for dd, b in need.items():
        st = os.statvfs(dd)
        if st.f_bavail * st.f_frsize < b:
            X.append("%s has %s free, the file devices need %s" % (dd, hum(st.f_bavail * st.f_frsize), hum(b)))
    # static memory: the parcels of a batch shrink when the batch would not fit
    budget_line = memtotal - reserve
    for b in batches:
        fixed = sum(sum(v for k, v in static_max(src, c, devs[0], a).items() if k != "parcel")
                    + (c["parcel_mb"] * MiB if c["parcel_fixed"] else 0) for c, src in (cfgs[i] for i in b))
        parcels = sum(cfgs[i][0]["parcel_mb"] * MiB for i in b if not cfgs[i][0]["parcel_fixed"])
        room = budget_line - fixed
        if room >= 256 * MiB * len(b) and parcels > room and not a.parcel_mb:   # only when lowering the parcels is enough
            f = max(room, 0) / float(parcels)
            for i in (i for i in b if not cfgs[i][0]["parcel_fixed"]):
                c = cfgs[i][0]
                new = max(256, int(c["parcel_mb"] * f) // 64 * 64)
                c["notes"].append("navyParcelMemoryMB %d -> %d (the %d runs of the batch would not fit in the RAM)" % (c["parcel_mb"], new, len(b)))
                c["parcel_mb"] = new
            parcels = sum(cfgs[i][0]["parcel_mb"] * MiB for i in b if not cfgs[i][0]["parcel_fixed"])
        if fixed + parcels > budget_line:
            X.append("batch %s: DRAM caches + buffers + parcels + hash tables = %s > RAM %s - reserve %s: lower cacheSizeMB "
                     "or give fewer devices" % ([cfgs[i][0]["name"] for i in b], hum(fixed + parcels), hum(memtotal), hum(reserve)))

    # runs
    runs, waves = [], []
    warm, stop = tob(a.warmup), tob(a.stop)
    if warm >= stop:
        die("warmup must be below stop")

    writes = []

    tmpl = dict(devs[0], path="@DEV@", name="@DEVNAME@", lba=max(d["lba"] for d in devs))   # main: the device is chosen at the start

    def add(phase, wave, ci, cond, d, stop_b, warm_b, pbytes, pos, pin=""):
        c, src = cfgs[ci]
        dev = devs[pos] if pos is not None else tmpl
        cfg = gen(src, c["srcdir"], cond, dev, a, c)
        rd_ = os.path.join(out, d)
        cb = os.path.join(a.cachelib, "build-cachelib/cachebench/cachebench")
        lib = "%s/opt/cachelib/lib:%s/opt/cachelib/lib64" % (a.cachelib, a.cachelib)
        args = ["--json_test_config", rd_ + "/config.json",
                "--progress", str(a.progress_sec), "--progress_stats_file", rd_ + "/time.log",
                "--progress_bytes", str(pbytes), "--warmup_bytes", str(warm_b), "--stop_bytes", str(stop_b),
                "--byte_axis_" + a.byte_axis, "--progress_bytes_stats_file", rd_ + "/bytes.log",
                "--progress_ops", str(a.progress_ops), "--progress_ops_stats_file", rd_ + "/ops.log",
                "--progress_poll_ms", "500", "--logtostderr"]   # every log line in out.log (no glog files in /tmp)
        if a.max_hours:
            args += ["--stop_seconds", str(int(a.max_hours * 3600))]
        cmd = "#!/bin/bash\n# %s / %s / %s: %s\ncd %s || exit 97\nexport LD_LIBRARY_PATH=%s${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}\nexec %s %s\n" % (
            phase, c["name"], cond, DESC[cond], shlex.quote(c["srcdir"]), shlex.quote(lib), shlex.quote(cb), " ".join(map(shlex.quote, args)))
        hs = lambda js: hashlib.sha1((js + cmd.replace(rd_, "@RUN@")).encode()).hexdigest()[:12]
        js = json.dumps(cfg, sort_keys=True)
        h = hs(js.replace(dev["path"], "@DEV@"))         # the device is a placement, not a setting: a run may move
        pp = os.path.join(prev, d)
        pd = rd(os.path.join(pp, "done"), "")
        rp = moved(rd(os.path.join(pp, "dev"), "")) or odev.get(pp, "")      # where a finished run ran
        alts = set()
        for x in ([rp] if rp else []) + ([dev["path"]] if pos is not None else []):
            jr = js.replace("@DEV@", x).replace("@DEVNAME@", os.path.basename(os.path.realpath(x)))
            alts |= {hs(jr), hs(jr.replace(x, "@DEV@"))}               # made before the hash ignored the device
        if pd and pd != h and pd in alts:
            if not a.dry_run:
                open(os.path.join(pp, "done"), "w").write(h)
            pd = h
        if pd and pd != h and phase == "main":   # finished with other settings (e.g. clean regions): kept aside, run again
            W.append("%s was finished with other settings: %s, run again" % (pp, "moved to %s.stale-%s" % (d, pd) if not a.dry_run else "will be moved aside"))
            if not a.dry_run:
                os.rename(pp, "%s.stale-%s" % (pp, pd))
            pd = ""
        if pd and pd != h:
            X.append("%s holds results of other settings (done %s != %s): use a new -o, or go back to the settings of that run" % (pp, pd, h))
        if not os.path.exists(os.path.join(rd_, "done")):    # never touch the files a finished run was made with
            writes.append((rd_, cfg, cmd))
        runs.append({"phase": phase, "wave": wave, "dir": rd_, "dev": dev["path"] if pos is not None else pin,
                     "set": pos if pos is not None else next((i for i, x in enumerate(devs) if x["path"] == pin), -1),
                     "cfg": c["name"], "cond": cond, "stop": stop_b, "hash": h})
        if wave not in waves:
            waves.append(wave)

    odev = dict((r["dir"], moved(r["dev"])) for r in O.get("runs", []))
    calib_conds = [x for x in ([x for x in CONDS if x != "base_end"] if a.calib_conds == "all" else a.calib_conds.split(","))]
    for c, src in cfgs:      # main: any nd configs may run at once, each in RAM / devices
        fx = sum(static_max(src, c, devs[0], a, ["base", "prop"] + [x for x in a.conds.split(",") if x == "base_cr16" and not why_skip(c, src, x)]).values())   # (more buffers)
        if fx > budget_line // nd:
            X.append("%s: DRAM cache + buffers + parcel + hash tables = %s > (RAM %s - reserve %s) / %d devices" % (
                c["name"], hum(fx), hum(memtotal), hum(reserve), nd))
    for ci, (c, _) in enumerate(cfgs if a.calib else []):    # calibration only with --phase calib
        cal = tob(a.calib_bytes) if a.calib_bytes != "auto" else min(max(int(1.25 * c["nvm_mb"] * MiB), 64 * GiB), warm)
        c["calib_b"] = cal
        for cond in calib_conds:          # alone on the machine: the memory of one process
            if why_skip(c, cfgs[ci][1], cond):
                continue
            add("calib", "cs-%s-%s" % (c["name"], cond), ci, cond, "calib/single/%s/%s" % (c["name"], cond), cal, cal // 2, max(cal // 8, GiB), ci % nd)
    pc = "prop" if "prop" in calib_conds else calib_conds[-1]
    for bi, b in enumerate(batches if a.calib else []):      # all devices at once: the whole system (the heaviest condition)
        for pos, ci in enumerate(b):
            c = cfgs[ci][0]
            old = glob.glob(os.path.join(prev, "calib", "par*", c["name"], pc, "done"))   # a finished one, from whatever batch
            dd = os.path.relpath(os.path.dirname(old[0]), prev).replace(os.sep, "/") if old else "calib/par/%s/%s" % (c["name"], pc)
            add("calib", "cp-b%d" % bi, ci, pc, dd, c["calib_b"], c["calib_b"] // 2, max(c["calib_b"] // 8, GiB), pos)
    # main: one queue, condition by condition (base of every config first); a run starts on the first free device;
    # a config stays on the SSD of its first run (the pin): its conditions are compared on one SSD
    alive = [x["path"] for x in devs]
    pins = {}
    for c, _ in cfgs:
        for cond in a.conds.split(","):
            pp = os.path.join(prev, "main", c["name"], cond)
            x = moved(rd(pp + "/dev", "")) or odev.get(pp, "")
            if x and os.path.exists(pp + "/done") and c["name"] not in pins:
                pins[c["name"]] = x
        if c["name"] in pins and pins[c["name"]] not in alive:
            W.append("%s: its finished runs are on %s, which is not given: the rest runs on another SSD" % (c["name"], pins.pop(c["name"])))
    # the longest first (LPT): the configs with the most trace bytes take the devices first (e.g. 3 CDN configs -> one per
    # SSD, side by side); the smaller ones go to whichever device frees first
    sz = lambda ci: sum(t["size"] for t in cfgs[ci][0]["traces"] if t["size"] > 0)
    order = sorted(range(len(cfgs)), key=lambda ci: -sz(ci)) if a.order == "size" else list(range(len(cfgs)))
    for cond in a.conds.split(","):
        for ci in order:
            c = cfgs[ci][0]
            if why_skip(c, cfgs[ci][1], cond):
                continue
            add("main", "q", ci, cond, "main/%s/%s" % (c["name"], cond), stop, warm, tob(a.progress_bytes), None, pins.get(c["name"], ""))

    for c, src in cfgs:       # DRAM a process needs for sure: the weight of its share while calibrating, the floor of its limit
        c["static"] = sum(static_max(src, c, devs[0], a).values())
    P = {"out": out, "created": time.strftime("%Y-%m-%d %H:%M:%S"), "args": vars(a), "devices": devs, "ssd": ssds,
         "sets": [cpustr(s) for s in sets], "set_nodes": setnodes, "reserved": cpustr(res), "memtotal": memtotal,
         "mem_reserve": reserve, "configs": [c for c, _ in cfgs], "batches": batches, "pins": pins, "order": [cfgs[ci][0]["name"] for ci in order], "runs": runs, "waves": waves,
         "calib_par_cond": pc, "config_list": lst, "warnings": W, "errors": X}
    if X and not a.dry_run:     # a real run stops: keep plan.json and the run files of the experiment as they are
        json.dump(P, open(os.path.join(out, "plan.failed.json"), "w"), indent=1)
    else:
        if move and not a.dry_run:      # the dev file of every earlier run (dev_renamed.txt keeps what changed)
            for f in glob.glob(os.path.join(prev, "**", "dev"), recursive=True):
                x = rd(f, "")
                if x in move:
                    open(f, "w").write(move[x] + "\n")
            with open(os.path.join(prev, "dev_renamed.txt"), "a") as f:
                f.write("".join("%s\t%s -> %s\n" % (time.strftime("%F %T"), x, y) for x, y in sorted(move.items())))
        for rd_, cfg, cmd in writes:
            os.makedirs(rd_, exist_ok=True)
            js = json.dumps(cfg, indent=2)       # @DEV@: the runner writes config.json when it knows the device
            open(os.path.join(rd_, "config.json.in" if "@DEV@" in js else "config.json"), "w").write(js)
            open(os.path.join(rd_, "cmd.sh"), "w").write(cmd)
        json.dump(P, open(os.path.join(out, "plan.json"), "w"), indent=1)
        if os.path.exists(os.path.join(out, "plan.failed.json")):
            os.remove(os.path.join(out, "plan.failed.json"))
        with open(os.path.join(out, "runs.tsv"), "w") as f:
            for r in runs:
                f.write("\t".join([r["phase"], r["wave"], r["dir"], r["dev"] or "-", P["sets"][r["set"]] if r["set"] >= 0 else "-", r["cfg"], r["cond"], r["hash"]]) + "\n")
    show(P, a, cfgs)
    return 1 if X else 0


def show(P, a, cfgs):
    p = print
    p("== machine")
    nc = len(cores())
    p(" online CPUs %s (%d physical cores), RAM %s, reserve %s for the OS" % (rd("/sys/devices/system/cpu/online", "?"), nc, hum(P["memtotal"]), hum(P["mem_reserve"])))
    off = rd("/sys/devices/system/cpu/offline", "")
    if off:
        p(" offline CPUs %s are not used" % off)
    p(" reserved CPUs %s: OS, monitors, iostat" % P["reserved"])
    p("== devices (a run on device i gets CPU set i)")
    for i, d in enumerate(P["devices"]):
        p(" %d %-14s %s %s %s fw %s, %s, LBA %d, NUMA %s, PCIe %s -> CPUs %s (node %s)" % (
            i, d["path"], "block" if d["blk"] else ("MISSING" if d.get("missing") else "file"), d["model"], d["serial"],
            d["fw"], hum(d["size"]), d["lba"], d["numa"], d["link"] or "-", P["sets"][i], P["set_nodes"][i]))
    L = P.get("config_list")
    if L:
        p("== config list %s" % L["file"])
        p(" CONFIG_DIR %s" % L["dir"])
        for k, nm in (("companies", "COMPANIES"), ("types", "TYPES")):
            p(" %-9s %s" % (nm, " ".join("%s=%s" % (x, "on" if v else "off") for x, v in L[k].items()) or "(none: all on)"))
        for r in L["rows"]:
            p("  %-3s %-12s %-10s %s%s" % ("on" if r["on"] else "off", r["company"], r["type"], r["rel"], "" if r["on"] else "   (%s)" % r["why"]))
        p(" %d of %d entries on" % (sum(r["on"] for r in L["rows"]), len(L["rows"])))
    p("== configs")
    for i, c in enumerate(P["configs"]):
        pos = 0
        cc = gen(cfgs[i][1], c["srcdir"], "base", P["devices"][pos], a, c)["cache_config"]
        tc = cfgs[i][1]["test_config"]
        m = mem_static(cc)
        thr = int(tc.get("numThreads", 0)) + int(cc.get("navyReaderThreads", 32)) + int(cc.get("navyWriterThreads", 32)) + int(cc.get("navyCleanRegionThreads", 1))
        p(" %s  (%s, %s; %s)" % (c["name"], c["generator"] or "?", "KV: BigHash off in the SR conditions" if c["kv"] else "not KV",
                                 "pinned to " + P["pins"][c["name"]] if c["name"] in P["pins"] else "on the first free device"))
        p("    DRAM %s  NVM %s  buffers %d x %dMiB  parcel %dMiB  hash tables %s  -> fixed %s / process" % (
            hum(m["dram"]), hum(c["nvm_mb"] * MiB), c["bufs"], int(cc.get("navyRegionSizeMB", 16)), c["parcel_mb"], hum(m["hashtable"]), hum(sum(m.values()))))
        p("    threads ~%d (numThreads %s + navy readers %s + writers %s + clean %s) on %d CPUs; fibers stack %sKB" % (
            thr, tc.get("numThreads", "?"), cc.get("navyReaderThreads", 32), cc.get("navyWriterThreads", 32),
            cc.get("navyCleanRegionThreads", 1), len(cpulist(P["sets"][pos])), cc.get("navyStackSizeKB", 16)))
        for tr in c["traces"]:
            p("    trace %s (%s, %s on %s)" % (tr["path"], hum(tr["size"]) if tr["size"] >= 0 else "missing", tr["fs"], tr["on"] or "?"))
        for n in c["notes"]:
            p("    note: " + n)
    p("== conditions (all: FDP %s, the same buffers / parcels / DRAM / threads)" % a.fdp)
    for x in a.conds.split(","):
        k = [r["cfg"] for r in P["runs"] if r["phase"] == "main" and r["cond"] == x]
        p(" %-10s %s%s" % (x, DESC[x], "  [extra: %s]" % (", ".join(k) or "no config needs it") if x in EXTRA else ""))
    pr = gen(cfgs[0][1], P["configs"][0]["srcdir"], "prop", P["devices"][0], a, P["configs"][0])["cache_config"].get("proposed") if any(
        r["cond"] == "prop" for r in P["runs"]) else None
    if pr:
        p(" prop = %s" % json.dumps(pr))
    p("== measurement")
    p(" warmup %s, stop %s (%s bytes), stats every %s / %d ops / %ds" % (a.warmup, a.stop, "logical, user inserts only (no reinsertions)" if a.byte_axis == "user" else "device", a.progress_bytes, a.progress_ops, a.progress_sec))
    if a.calib:
        cal = sorted(set(hum(c["calib_b"]) for c in P["configs"]))
        p(" calibration: every config alone (conditions %s), then all devices at once (%s); %s written per run" % (
            a.calib_conds, P["calib_par_cond"], " / ".join(cal)))
    mr = [r for r in P["runs"] if r["phase"] == "main"]
    left = sum(1 for r in mr if not os.path.exists(os.path.join(a.prev or P["out"], "main", r["cfg"], r["cond"], "done")))
    p(" main order (%s): %s" % ("trace bytes, the largest first" if a.order == "size" else "as listed", " > ".join(P["order"])))
    p(" main: %d runs, %d left, in one queue (condition by condition, base of every config first); a free device takes the"
      " next run of an unpinned config or of a config pinned to it; no wave: the devices do not wait for each other" % (len(mr), left))
    for w in P["warnings"]:
        p("  WARN  " + w)
    for x in P["errors"]:
        p("  FAIL  " + x)


# ------------------------------------------------------------------ monitor
def cg_dir(pid):
    for line in (rd("/proc/%d/cgroup" % pid, "") or "").splitlines():
        if line.startswith("0::"):
            return "/sys/fs/cgroup" + line[3:]
    return None


def stacks(pid, path):
    """every thread's stack of a stuck run, before it is stopped (gdb if there, else the kernel's view)"""
    out = ""
    if shutil.which("gdb"):
        try:
            out = subprocess.run(["gdb", "-p", str(pid), "-batch", "-ex", "thread apply all bt"], stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT, timeout=300).stdout.decode("utf-8", "replace")
        except (OSError, subprocess.SubprocessError) as e:
            out = "gdb: %s\n" % e
    for t in sorted(glob.glob("/proc/%d/task/*" % pid)):
        out += "\n== task %s %s wchan=%s\n%s" % (os.path.basename(t), (rd(t + "/comm", "") or "").strip(),
                                                rd(t + "/wchan", ""), rd(t + "/stack", "") or "")
    open(path, "w").write(out)


def watch(r, now, dw, a):
    """watchdog of one run -> (mark, why) to stop it, or None.
    FINAL in bytes.log and still alive after --exit-grace: stuck at exit; the data is complete
    (mark hung_at_exit, the run stays valid). bytes.log, ops.log and the device writes all still for
    --stall: stuck while running (mark killed: FAIL, measured again on resume). time.log / out.log do
    not count: the time tracker writes on even when no op moves"""
    b = r["dir"] + "/bytes.log"
    n = 0
    try:
        n = os.path.getsize(b)
        if n > r["boff"]:
            with open(b, "rb") as f:
                f.seek(max(0, r["boff"] - 16))
                if b"[byte:FINAL]" in f.read() and r["final"] is None:
                    r["final"] = now
            r["boff"] = n
    except OSError:
        pass
    sz = lambda x: os.path.getsize(r["dir"] + "/" + x) if os.path.exists(r["dir"] + "/" + x) else 0
    prog = (n, sz("ops.log"), dw)
    if prog != r["prog"]:
        r["prog"], r["moved"] = prog, now
    if r["final"] is not None and now - r["final"] > a.exit_grace:
        return "hung_at_exit", "alive %.0fs after FINAL (> --exit-grace %.0fs)" % (now - r["final"], a.exit_grace)
    if r["final"] is None and now - r["moved"] > a.stall:
        return "killed", "stalled: no bytes.log / ops.log / device write for %.0fs (> --stall %.0fs)" % (now - r["moved"], a.stall)
    return None


def mon(a):
    runs = []
    for d in a.dirs:
        pid = int(rd(d + "/pid", "0") or 0)
        dev = os.path.basename(os.path.realpath(rd(d + "/dev", "") or ""))
        f = open(d + "/mon.csv", "a")
        if f.tell() == 0:
            f.write("t_s,rss_kb,hwm_kb,threads,cpu_s,cg_mem_kb,cg_peak_kb,cg_oom_kills,dev_read_b,dev_write_b,logs_b\n")
        runs.append({"dir": d, "pid": pid, "dev": dev, "f": f, "cg": None, "dead": not pid,
                     "boff": 0, "final": None, "prog": None, "moved": 0.0, "term": None})
    sets = [(s.split("=")[0], cpulist(s.split("=")[1])) for s in a.sets.split(";") if "=" in s]
    sf = open(a.sys, "a")
    if sf.tell() == 0:
        sf.write("t_s,mem_avail_kb,cached_kb,dirty_kb,swap_used_kb," + ",".join("busy_%s_pct" % n for n, _ in sets) + "\n")
    tck, t0, prev = os.sysconf("SC_CLK_TCK"), time.time(), None
    out_dir = os.path.dirname(a.sys)
    while not all(r["dead"] for r in runs):
        now = time.time() - t0
        disk = {}
        for line in (rd("/proc/diskstats", "") or "").splitlines():
            f = line.split()
            if len(f) > 9:
                disk[f[2]] = (int(f[5]) * 512, int(f[9]) * 512)
        free = os.statvfs(out_dir)
        free_b = free.f_bavail * free.f_frsize
        for r in runs:
            if r["dead"]:
                continue
            st = rd("/proc/%d/status" % r["pid"])
            if st is None:
                r["dead"] = True
                continue
            g = lambda k: int((re.search(k + r":\s*(\d+)", st) or [0, 0])[1])
            # the scope is set up while systemd-run starts: read the cgroup and the CPU list again until they settle
            if not r["cg"] or "/eval6-" not in r["cg"]:
                r["cg"] = cg_dir(r["pid"])
            ca = re.search(r"Cpus_allowed_list:\s*(\S+)", st)
            if ca and ca.group(1) != r.get("ca"):
                r["ca"] = ca.group(1)
                open(r["dir"] + "/cpus_allowed", "w").write(ca.group(1) + "\n")
            s = (rd("/proc/%d/stat" % r["pid"], "") or ")").rsplit(")", 1)[1].split()
            cpu = (int(s[11]) + int(s[12])) / float(tck) if len(s) > 12 else 0
            cg = r["cg"] if r["cg"] and "/eval6-" in r["cg"] else None   # only the run's own scope (not its parent)
            cm = int(rd(cg + "/memory.current", 0) or 0) // 1024 if cg else 0
            cp = int(rd(cg + "/memory.peak", 0) or 0) // 1024 if cg else 0
            oom = int((re.search(r"oom_kill (\d+)", rd(cg + "/memory.events", "") or "") or [0, 0])[1]) if cg else 0
            logs = sum(os.path.getsize(os.path.join(r["dir"], x)) for x in ("out.log", "bytes.log", "ops.log", "time.log")
                       if os.path.exists(os.path.join(r["dir"], x)))
            dr, dw = disk.get(r["dev"], (0, 0))
            r["f"].write("%.0f,%d,%d,%d,%.1f,%d,%d,%d,%d,%d,%d\n" % (now, g("VmRSS"), g("VmHWM"), g("Threads"), cpu, cm, cp, oom, dr, dw, logs))
            r["f"].flush()
            if r["term"] is not None:   # stopped by the watchdog: SIGKILL if SIGTERM is not enough
                if now - r["term"] > 30:
                    try:
                        os.kill(r["pid"], signal.SIGKILL)
                    except OSError:
                        pass
                continue
            w = watch(r, now, dw, a)
            if w:
                mark, why = w
                print("   WATCHDOG %s: %s -> stacks in hang_bt.txt, SIGTERM" % (r["dir"], why), flush=True)
                stacks(r["pid"], r["dir"] + "/hang_bt.txt")
                open(r["dir"] + "/" + mark, "w").write(why + "\n")
                r["term"] = time.time() - t0
                try:
                    os.kill(r["pid"], signal.SIGTERM)
                except OSError:
                    pass
                continue
            why = None
            if logs > a.log_cap:
                why = "log files %s > --log-cap %s" % (hum(logs), hum(a.log_cap))
            elif free_b < a.min_free:
                why = "free space of %s %s < --min-free %s" % (out_dir, hum(free_b), hum(a.min_free))
            if why and not os.path.exists(r["dir"] + "/killed"):
                open(r["dir"] + "/killed", "w").write(why + "\n")
                print("   GUARD %s: %s -> SIGTERM" % (r["dir"], why), flush=True)
                try:
                    os.kill(r["pid"], signal.SIGTERM)
                except OSError:
                    pass
        # system: memory and the busy share of every CPU set
        mi = meminfo()
        cur = {}
        for line in (rd("/proc/stat", "") or "").splitlines():
            m = re.match(r"cpu(\d+)\s+(.*)", line)
            if m:
                v = list(map(int, m.group(2).split()))
                cur[int(m.group(1))] = (sum(v), v[3] + (v[4] if len(v) > 4 else 0))
        busy = []
        for _, cpus in sets:
            if prev:
                dt = sum(cur[c][0] - prev[c][0] for c in cpus if c in cur and c in prev)
                di = sum(cur[c][1] - prev[c][1] for c in cpus if c in cur and c in prev)
                busy.append("%.1f" % (100.0 * (dt - di) / dt if dt else 0))
            else:
                busy.append("")
        prev = cur
        sf.write("%.0f,%d,%d,%d,%d,%s\n" % (now, mi.get("MemAvailable", 0) // 1024, mi.get("Cached", 0) // 1024, mi.get("Dirty", 0) // 1024,
                                           (mi.get("SwapTotal", 0) - mi.get("SwapFree", 0)) // 1024, ",".join(busy)))
        sf.flush()
        time.sleep(a.interval)


# ------------------------------------------------------------------ calibration -> budget
def csv_rows(p):
    try:
        lines = open(p).read().splitlines()
    except OSError:
        return []
    h = lines[0].split(",") if lines else []
    return [dict(zip(h, l.split(","))) for l in lines[1:] if l]


GROW_TAIL, GROW_WARN, GROW_MIN = 0.2, 0.02, 3   # last 20% of a calibration run, +2% of the peak, >= 3 samples per part


def tail_growth(m):
    """is the memory still rising at the end of a run? median RSS of the last GROW_TAIL minus that of the
    GROW_TAIL before it, over the peak (VmHWM). Medians, not the peak: a short spike (parcels, a burst of
    allocations) sets the peak but is not growth. Axis: device bytes written (the index and the ghost grow
    with what was written), else time (file devices). None: too few samples"""
    w0 = int(m[0]["dev_write_b"] or 0) if m else 0
    xs, ax = [int(x["dev_write_b"] or 0) - w0 for x in m], "bytes"
    if not xs or xs[-1] <= 0:
        xs, ax = [float(x["t_s"] or 0) for x in m], "time"
    if not xs or xs[-1] <= xs[0]:
        return None, "-"
    span = xs[-1] - xs[0]
    part = lambda lo, hi: sorted(int(x["rss_kb"] or 0) for x, v in zip(m, xs) if xs[0] + lo * span < v <= xs[0] + hi * span)
    a, b = part(1 - 2 * GROW_TAIL, 1 - GROW_TAIL), part(1 - GROW_TAIL, 1)
    peak = max(int(x["hwm_kb"] or 0) for x in m)
    if len(a) < GROW_MIN or len(b) < GROW_MIN or not peak:
        return None, ax
    med = lambda v: v[len(v) // 2] if len(v) % 2 else (v[len(v) // 2 - 1] + v[len(v) // 2]) / 2.0
    return (med(b) - med(a)) / float(peak), ax


def budget(a):
    P = json.load(open(os.path.join(a.out, "plan.json")))
    memtotal, reserve, n = P["memtotal"], P["mem_reserve"], len(P["devices"])
    rows, peak, bad, pk = [], 0, [], {}
    for r in P["runs"]:
        if r["phase"] != "calib":
            continue
        m = csv_rows(r["dir"] + "/mon.csv")
        if not m or not os.path.exists(r["dir"] + "/done"):
            bad.append(r["dir"])
            continue
        hwm = max(int(x["hwm_kb"] or 0) for x in m) * 1024
        cgp = max(int(x["cg_peak_kb"] or 0) for x in m) * 1024
        thr = max(int(x["threads"] or 0) for x in m)
        el = float(m[-1]["t_s"] or 1) or 1
        wb = int(m[-1]["dev_write_b"] or 0) - int(m[0]["dev_write_b"] or 0)
        peak = max(peak, hwm)
        pk[r["cfg"]] = max(pk.get(r["cfg"], 0), hwm)
        rows.append((r, hwm, cgp, thr, wb / el) + tail_growth(m))
    print("== calibration (peak RSS = VmHWM; cgroup peak also counts the page cache of the traces;"
          " last %d%% = median RSS of the last %d%% of the run minus the %d%% before, over the peak)" % (100 * GROW_TAIL, 100 * GROW_TAIL, 100 * GROW_TAIL))
    print(" %-28s %-11s %10s %12s %8s %10s %15s" % ("config", "condition", "peak RSS", "cgroup peak", "threads", "dev MB/s", "last %d%%" % (100 * GROW_TAIL)))
    growing = []
    for r, hwm, cgp, thr, rate, g, ax in rows:
        print(" %-28s %-11s %10s %12s %8d %10.0f %15s  %s" % (r["cfg"], r["cond"], hum(hwm), hum(cgp) if cgp else "-", thr, rate / 1e6,
                                                          "too short" if g is None else "%+.1f%% (%s)" % (100 * g, ax), r["wave"]))
        if g is not None and g > GROW_WARN:
            growing.append(r["dir"])
            print("  WARN  %s/%s (%s): RSS still rising at the end (%+.1f%% of the peak over the last %d%% of the %s): the NVM index / ghost "
                  "may not have reached their size and the limit may be too small for main; calibrate longer (--calib-bytes, e.g. 2 x NVM; "
                  "new -o or remove %s/calib)" % (r["cfg"], r["cond"], r["wave"], 100 * g, 100 * GROW_TAIL, "device bytes" if ax == "bytes" else "time", a.out))
    if bad:
        print("  WARN  not finished (ignored): " + ", ".join(bad))
    if not rows:
        die("no finished calibration run")
    minav = min((int(x["mem_avail_kb"] or 0) * 1024 for w in P["waves"] if w.startswith("cp-")
                 for x in csv_rows(os.path.join(P["out"], "calib", "waves", w, "sys.csv"))), default=0)
    # one limit per config (its own peak x margin + 2GiB), not one for all: the DRAM is not split equally.
    # The n runs of a batch must fit in the RAM together: the worst batch is the n largest limits; when they
    # do not fit, the margins (not the peaks) shrink by one factor
    room = memtotal - reserve
    want = dict((c, int(v * a.mem_margin) + 2 * GiB) for c, v in pk.items())
    worst = sorted(pk, key=lambda c: -want[c])[:n]
    sp, sx = sum(pk[c] for c in worst), sum(want[c] - pk[c] for c in worst)
    f = 1.0 if sp + sx <= room else max(0.0, (room - sp) / float(sx))
    by = dict((c, int(pk[c] + (want[c] - pk[c]) * f)) for c in pk)
    lim = max(by.values())
    print("== budget")
    print(" per config: peak RSS x margin %.2f + 2GiB; RAM %s - reserve %s = %s for the %d largest runs together" % (
        a.mem_margin, hum(memtotal), hum(reserve), hum(room), n))
    for c in sorted(pk, key=lambda c: -pk[c]):
        print("  %-28s peak %10s -> MemoryMax %10s" % (c, hum(pk[c]), hum(by[c])))
    if minav:
        print(" lowest MemAvailable while all devices ran: %s" % hum(minav))
    ok = sp < room
    if not ok:
        print("  FAIL  the %d largest processes (%s) do not fit in %s together: lower cacheSizeMB / navyParcelMemoryMB (--parcel-mb) or use fewer devices" % (n, hum(sp), hum(room)))
    elif f < 1:
        print("  WARN  margins cut to %.0f%% of the wanted (the %d largest limits would be %s > %s)" % (100 * f, n, hum(sp + sx), hum(room)))
    print(" -> MemoryMax per config as above (a run that grows past it is OOM-killed alone)")
    # time / log estimate of the main runs from the device write rate
    stop = tob(P["args"]["stop"])
    for c in P["configs"]:
        rates = [x[4] for x in rows if x[0]["cfg"] == c["name"] and x[4] > 0]
        if rates:
            h = stop / min(rates) / 3600
            print(" %-28s main run ~%.1f h at %.0f MB/s (slowest calibration), %d conditions ~%.0f h" % (
                c["name"], h, min(rates) / 1e6, len(P["args"]["conds"].split(",")), h * len(P["args"]["conds"].split(","))))
    json.dump({"mem_max": lim, "by_cfg": by, "peak_by_cfg": pk, "peak": peak, "margin": a.mem_margin, "room": room, "ok": ok, "growing": growing,
               "created": time.strftime("%Y-%m-%d %H:%M:%S")}, open(os.path.join(a.out, "budget.json"), "w"), indent=1)
    return 0 if ok else 1


def memlim(a):
    """MemoryMax of the runs of one wave: 'cfg<TAB>bytes' lines. main: the limit of each config (budget.json),
    a config without one gets the largest; the wave's limits are scaled down above the peaks when they exceed
    the room. calib (all devices at once): the room shared by the peaks of the single runs, so a process that
    needs more gets more. --uniform: the same for all"""
    P = json.load(open(os.path.join(a.out, "plan.json")))
    cf = dict((c["name"], c) for c in P["configs"])
    if a.uniform:
        lim, pk = dict((c, a.uniform) for c in a.cfgs), {}
    elif a.mode == "calib":
        pk = {}
        for r in P["runs"]:
            m = csv_rows(r["dir"] + "/mon.csv") if r["wave"].startswith("cs-") and os.path.exists(r["dir"] + "/done") else []
            if m:
                pk[r["cfg"]] = max(pk.get(r["cfg"], 0), max(int(x["hwm_kb"] or 0) for x in m) * 1024)
        w = dict((c, pk.get(c) or cf[c]["static"]) for c in a.cfgs)
        lim = dict((c, int(a.room * w[c] / float(sum(w.values())))) for c in a.cfgs)
        pk = {}
    else:
        b = json.load(open(os.path.join(a.out, "budget.json")))
        pk = b.get("peak_by_cfg", {})
        lim = dict((c, b.get("by_cfg", {}).get(c, b["mem_max"])) for c in a.cfgs)
        tot = sum(lim.values())
        if tot > a.room:                      # a batch of unequal limits: shrink the margins, keep the peaks
            base = sum(min(pk.get(c, lim[c]), lim[c]) for c in a.cfgs)
            f = max(0.0, (a.room - base) / float(tot - base)) if tot > base else 0.0
            lim = dict((c, int(min(pk.get(c, lim[c]), lim[c]) + (lim[c] - min(pk.get(c, lim[c]), lim[c])) * f)) for c in a.cfgs)
            print("WARN\tlimits of this wave scaled to fit %s (margins x%.2f)" % (hum(a.room), f))
    for c in a.cfgs:
        print("%s\t%d" % (c, lim[c]))
    return 0


# ------------------------------------------------------------------ summary
def blocks(path):
    """bytes.log -> {tag: (header dict, lines)} for WARMUP / STOP / FINAL (last of each)"""
    out, cur = {}, None
    try:
        f = open(path, errors="replace")
    except OSError:
        return out
    for line in f:
        m = re.match(r"^[0-9:]+ \[byte:(\w+)\] (.*)", line)
        if m:
            cur = None
            if m.group(1) in ("WARMUP", "STOP", "FINAL"):
                h = dict(re.findall(r"(\w+)=([0-9.]+)", m.group(2)))
                cur = out[m.group(1)] = (h, [])
            continue
        if cur is not None:
            cur[1].append(line.rstrip("\n"))
    return out


def val(lines, label, sect=None):
    on = sect is None
    for l in lines:
        if sect and l.startswith("=="):
            on = sect in l
            continue
        if on and re.match(re.escape(label) + r"\s*:", l):
            m = re.search(r":\s*([0-9.,]+)", l)
            return float(m.group(1).replace(",", "")) if m else None
    return None


def summary(a):
    P = json.load(open(os.path.join(a.out, "plan.json")))
    cols = ["phase", "company", "type", "config", "cond", "device", "state", "elapsed_h", "user_TiB", "dev_TiB", "Mops", "kops_s_warm", "hit_pct_warm",
            "nvm_hit_pct_warm", "byte_miss_pct_warm", "hit_pct_cum", "app_waf", "dev_waf_cum", "dev_waf_warm",
            "rss_peak_GiB", "cpu_cores_avg", "threads_max", "reinsertions", "sr_reclaims", "reinsert_fail", "dev_B_per_op_warm", "app_waf_user_warm"]
    rows, wr = [], []
    for r in P["runs"]:
        if r["phase"] not in a.phase.split(","):
            continue
        d = r["dir"]
        B = blocks(d + "/bytes.log")
        state = "done" if os.path.exists(d + "/done") else ("killed: " + rd(d + "/killed", "") if os.path.exists(d + "/killed") else (
            "rc %s" % rd(d + "/rc", "?") if os.path.exists(d + "/rc") else "not run"))
        if "FINAL" in B and "STOP" not in B and state == "done":
            state = "done (trace ended before stop)"
        if "FINAL" in B and "WARMUP" not in B:
            state += ", no WARMUP"
        if os.path.exists(d + "/hung_at_exit"):
            state += ", hung at exit"
        F = B.get("FINAL", ({}, []))
        Wb = B.get("WARMUP", ({}, []))
        h = F[0]
        g = lambda k: float(h.get(k, 0) or 0)
        phys, nand, logi = (val(F[1], "NVM bytes written (%s)" % k) for k in ("physical", "nand", "logical"))
        wphys, wnand = val(Wb[1], "NVM bytes written (physical)"), val(Wb[1], "NVM bytes written (nand)")
        m = csv_rows(d + "/mon.csv")
        el = float(m[-1]["t_s"]) if m else g("elapsed")
        cpu = float(m[-1]["cpu_s"]) / el if m and el else 0
        ow = next((float(l.split("==")[2].replace(",", "")) for l in F[1] if l.startswith("== Ops Since Warmup ==")), None)
        dtw = g("elapsed") - float(Wb[0].get("elapsed", 0) or 0) if Wb[0] else 0
        bm = next((re.search(r"byteMiss ([0-9.]+)%", l).group(1) for l in
                   _section(F[1], "Request Stats Since Warmup") if "byteMiss" in l), "")
        f2 = lambda x: "" if x is None else "%.2f" % x
        f3 = lambda x: "" if x is None else "%.3f" % x
        cf = next((c for c in P["configs"] if c["name"] == r["cfg"]), {})
        if r["phase"] == "main" and state.startswith("done") and Wb[0]:
            dv = lambda k: (g(k) - float(Wb[0].get(k, 0) or 0)) / GiB
            dc = lambda k: None if val(F[1], k) is None else (val(F[1], k) - (val(Wb[1], k) or 0)) / GiB
            wr.append([r["cfg"], r["cond"], (g("ops") - float(Wb[0].get("ops", 0) or 0)), dv("nvmUserB"),
                       dc("navy_bc_reinsertion_bytes"), dc("navy_bc_reinsert_dropped_bytes"), dv("nvmDeviceB")])
        rows.append([r["phase"], cf.get("company") or "-", cf.get("type") or "-", r["cfg"], r["cond"], os.path.basename(rd(d + "/dev", "") or r["dev"]), state, "%.2f" % (g("elapsed") / 3600),
                     "%.3f" % (g("nvmUserB") / TiB), "%.3f" % (g("nvmDeviceB") / TiB), "%.1f" % g("ops"),
                     "%.1f" % (ow / dtw / 1e3) if ow and dtw > 0 else "",
                     f2(val(F[1], "Hit Ratio", "Since Warmup")), f2(val(F[1], "NVM Hit Ratio", "Since Warmup")), bm,
                     f2(val(F[1], "Hit Ratio")), f3(phys / logi if phys and logi else None), f3(nand / phys if nand and phys else None),
                     f3((nand - wnand) / (phys - wphys) if nand and wnand is not None and phys and wphys is not None and phys > wphys else None),
                     "%.1f" % (max(int(x["hwm_kb"] or 0) for x in m) / 1048576.0) if m else "", "%.1f" % cpu,
                     str(max(int(x["threads"] or 0) for x in m)) if m else "",
                     "%d" % (val(F[1], "navy_bc_reinsertions") or 0), "%d" % (val(F[1], "navy_bc_sr_reclaims") or 0),
                     "%d" % (val(F[1], "navy_bc_reinsertion_errors") or 0),
                     "%.0f" % ((g("nvmDeviceB") - float(Wb[0].get("nvmDeviceB", 0) or 0)) / ow) if ow and Wb[0] else "",
                     f3((g("nvmDeviceB") - float(Wb[0].get("nvmDeviceB", 0) or 0)) / (g("nvmUserB") - float(Wb[0].get("nvmUserB", 0) or 0)))
                     if Wb[0] and g("nvmUserB") > float(Wb[0].get("nvmUserB", 0) or 0) else ""])
    with open(os.path.join(a.out, "summary.tsv"), "w") as f:
        f.write("\t".join(cols) + "\n")
        for x in rows:
            f.write("\t".join(x) + "\n")
    w = [max(len(str(x[i])) for x in rows + [cols]) for i in range(len(cols))]
    for x in [cols] + rows:
        print("  ".join(str(v).ljust(w[i]) for i, v in enumerate(x)))
    # writes.tsv: where the bytes above base's come from, over the same user bytes (all since the warmup)
    if wr:
        bw = dict((x[0], x) for x in wr if x[1] == "base")
        print("== writes since the warmup (GiB). dropped = kept by the reinsertion policy, evicted because no Region / SR was free")
        print("   explained = base's dropped bytes / (reinserted - base's reinserted): the share of the extra rewrites that base also decided to write")
        hd = ["config", "cond", "Mops", "user_GiB", "reinserted_GiB", "dropped_GiB", "dev_GiB", "dev_minus_base_GiB", "reins_minus_base_GiB", "explained_pct"]
        with open(os.path.join(a.out, "writes.tsv"), "w") as f:
            f.write("\t".join(hd) + "\n")
            print("   " + "  ".join(hd))
            for x in wr:
                b = bw.get(x[0]) if x[1] != "base" else None
                gap = x[4] - b[4] if b and None not in (x[4], b[4]) else None
                y = x[2:] + [x[6] - b[6] if b else None, gap, 100 * b[5] / gap if gap and gap > 0 and b[5] is not None else None]
                y = x[:2] + ["" if v is None else "%.2f" % v for v in y]
                f.write("\t".join(y) + "\n")
                print("   " + "  ".join(v.rjust(len(h)) for v, h in zip(y, hd)))
    # drift: base again after the other conditions, same config / SSD / partners -> what the order alone changed
    ix = {c: i for i, c in enumerate(cols)}
    num = lambda x, k: float(x[ix[k]]) if x[ix[k]] != "" else None
    by = {(x[ix["config"]], x[ix["cond"]]): x for x in rows if x[ix["phase"]] == "main" and x[ix["state"]].startswith("done")}
    dr = []
    for cfg in sorted(set(k[0] for k in by)):
        b, e = by.get((cfg, "base")), by.get((cfg, "base_end"))
        for k in DRIFT if b and e else ():
            vb, ve = num(b, k), num(e, k)
            if vb is None or ve is None:
                continue
            eff = max((abs(num(x, k) - vb) for (c2, cd), x in by.items()
                       if c2 == cfg and cd not in ("base", "base_end") and num(x, k) is not None), default=0)
            dr.append([cfg, k, vb, ve, ve - vb, eff, abs(ve - vb) / eff if eff else None])
    if dr:
        print("== drift: base_end - base (same settings, SSD, CPUs, partners: the order + run-to-run noise)")
        print("   effect = the largest |condition - base|; LARGE: drift > %d%% of it: condition differences of this size"
              " are not separable from order + noise" % (100 * DRIFT_WARN))
        with open(os.path.join(a.out, "drift.tsv"), "w") as f:
            f.write("config\tmetric\tbase\tbase_end\tdrift\teffect\tdrift_per_effect\n")
            for cfg, k, vb, ve, d, eff, r in dr:
                f.write("%s\t%s\t%g\t%g\t%g\t%g\t%s\n" % (cfg, k, vb, ve, d, eff, "" if r is None else "%.3f" % r))
                print("   %-24s %-20s base %9.3f  base_end %9.3f  drift %+9.3f  effect %8.3f  %s" % (
                    cfg, k, vb, ve, d, eff, "-" if r is None else "%5.1f%%%s" % (100 * r, "  LARGE" if r > DRIFT_WARN else "")))


def _section(lines, name):
    on = False
    for l in lines:
        if l.startswith("=="):
            on = name in l
            continue
        if on:
            yield l


# ------------------------------------------------------------------ main
def main():
    ap = argparse.ArgumentParser(prog="eval6.py")
    sp = ap.add_subparsers(dest="cmd")
    p = sp.add_parser("plan")
    p.add_argument("-c", "--config", dest="configs", action="append", default=[])
    p.add_argument("-C", "--list", default="")
    p.add_argument("--prev", default="")
    p.add_argument("--devices", nargs="+", required=True)
    p.add_argument("-o", "--out", required=True)
    p.add_argument("-L", "--cachelib", required=True)
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--fdp", choices=["on", "off", "sim"], default="on")
    p.add_argument("--conds", default="")
    p.add_argument("--ruh-update", choices=["yes", "no"], default="yes")
    p.add_argument("--extra", default="auto")
    p.add_argument("--calib-conds", default="base,prop")
    p.add_argument("--calib-bytes", default="auto")
    p.add_argument("--warmup", default="1TiB")
    p.add_argument("--stop", default="15TiB")
    p.add_argument("--progress-bytes", default="50GiB")
    p.add_argument("--progress-ops", type=int, default=1000000)
    p.add_argument("--progress-sec", type=int, default=600)
    p.add_argument("--max-hours", type=float, default=0)
    p.add_argument("--bufs", type=int, default=16)
    p.add_argument("--parcel-mb", type=int, default=0)
    p.add_argument("--kv", choices=["auto", "yes", "no"], default="auto")
    p.add_argument("--sr-mb", type=int, default=1024)
    p.add_argument("--clean-sr", type=int, default=4)
    p.add_argument("--ru-mb", type=int, default=0)
    p.add_argument("--clean-regions", type=int, default=4)
    p.add_argument("--clean-threads", type=int, default=4)
    p.add_argument("--byte-axis", choices=["user", "device"], default="user")
    p.add_argument("--calib", action="store_true")
    p.add_argument("--order", choices=["size", "list"], default="size")
    p.add_argument("--otsu", default="bins=1/hold=4/band=2")
    p.add_argument("--cap-policy", default="ghost_gradient")
    p.add_argument("--cap-params", default="w=0/ff=0/move=4")
    p.add_argument("--reinsert", default="lambda=0/base=marg")
    p.add_argument("--reinsert-placement", default="ii_per_hint")
    p.add_argument("--reserve-cores", type=int, default=1)
    p.add_argument("--cpusets", default="")
    p.add_argument("--mem-reserve", default="auto")
    p = sp.add_parser("mon")
    p.add_argument("--interval", type=float, default=10)
    p.add_argument("--log-cap", type=int, default=30 * GiB)
    p.add_argument("--min-free", type=int, default=20 * GiB)
    p.add_argument("--exit-grace", type=float, default=600)
    p.add_argument("--stall", type=float, default=2400)
    p.add_argument("--sets", default="")
    p.add_argument("--sys", required=True)
    p.add_argument("dirs", nargs="+")
    p = sp.add_parser("budget")
    p.add_argument("-o", "--out", required=True)
    p.add_argument("--mem-margin", type=float, default=1.2)
    p = sp.add_parser("memlim")
    p.add_argument("-o", "--out", required=True)
    p.add_argument("--mode", choices=["main", "calib"], default="main")
    p.add_argument("--room", type=int, required=True)
    p.add_argument("--uniform", type=int, default=0)
    p.add_argument("cfgs", nargs="+")
    p = sp.add_parser("summary")
    p.add_argument("-o", "--out", required=True)
    p.add_argument("--phase", default="main")
    a = ap.parse_args()
    if a.cmd == "plan":
        return plan(a)
    if a.cmd == "mon":
        return mon(a)
    if a.cmd == "budget":
        return budget(a)
    if a.cmd == "memlim":
        return memlim(a)
    if a.cmd == "summary":
        return summary(a)
    ap.print_help()
    return 2


if __name__ == "__main__":
    sys.exit(main() or 0)
