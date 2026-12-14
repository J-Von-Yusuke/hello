#!/usr/bin/env bash
. "$(cd "$(dirname "$0")" && pwd)/fdp_lib.sh" || { echo "fdp_lib.sh missing: copy the whole deploy/ directory" >&2; exit 1; }
# verify_prop.sh - check that the PROPOSED method's features actually run:
#   SR-unit eviction, size classification (otsu), ghost-cache capacity
#   allocation, reinsertion callback (thresholds), DRAM admission filter,
#   and that the in-memory buffers / clean SRs were enough (no starvation).
#
#   sudo ./verify_prop.sh -d /dev/nvme1n1 --fdp on -c 240GiB -s 300GB -b my_metakv.json
#   ./verify_prop.sh -d /dev/shm/p.dev -c 2GiB -s 4GB --fdp sim --sr-mb 256   # RAM check
#
# One cachebench run, stopped after STOP device bytes. Without -b a built-in
# mixed-size workload is used; with -b your cachebench JSON is used (its
# numOps is raised, NVM/FDP/proposed knobs are replaced). -h lists options.
set -uo pipefail
CL="$HOME/cachelib-ru"; DEV=""; BASEJ=""; REPEAT=false; NVM=15GiB; DRAM=4GiB; STOP=30GB; THREADS=16
FDP=sim; SIMH=8; SRMB=1024; CLEANSR=2; BUFS=8; CTHR=4; REGMB=16; BHPCT=0
OTSU="bins=1/hold=4/band=2"; CAP="ghost_gradient"; CAPP="w=0/ff=0/move=4"
REINS="lambda=0/base=marg"; RPL=pi; ADM=""   # ADM: the DRAM sieve is optional, off unless --admission is given
QDEPTH=""; NOADOPT=0; SFIFO=""; SRPCT=""; OUT="./verify_prop-$(date +%Y%m%d-%H%M%S)"; YES=0; DRY=0; FRESH=1; MAXSEC=0
usage() { cat <<'EOF'
usage: verify_prop.sh -d DEVICE [options]
  -d, --device PATH   NVMe block device or a file (a block device is overwritten)
  -b, --base FILE     your cachebench JSON (default: built-in mixed-size workload); same as verify.sh -W FILE.json
                      (relative traceFileNames are looked up next to FILE, as in verify.sh)
  -c, --nvm SIZE|max  NVM size (default 15GiB; max = whole device rounded down to GiB)      -m, --dram SIZE  DRAM cache (default 4GiB)
  -s, --stop SIZE     stop after SIZE device bytes (default 30GB)
  -t, --threads N     workload threads, built-in workload only (default 16)
      --fdp on|sim|off  (default sim)   --sim-handles N (8)
      --sr-mb N         SR size in MiB; with --fdp on the device RU size replaces it (default 1024)
      --clean-sr N      navyCleanSuperRegions (default 2)
      --bufs N          navyNumInmemBuffers (default 8)
      --clean-threads N navyCleanRegionThreads (default 4)
      --bighash-pct N   BigHash % (default 0 = off)
      --otsu S  --cap-policy S --cap-params S --reinsert S --reinsert-placement S --admission S
                        the proposed-method strings (defaults: the smoke-test values). --admission (the DRAM sieve)
                        is optional and off unless given: --admission on = its defaults, or e.g. min=1/ghost=1/fill=0
      --qdepth N        navyQDepth: needed for io_uring (default 1 with --fdp on; 0 = sync engine, which
                        ignores the FDP placement handle)
      --no-adopt        reinsertion never adopts the SR being reclaimed (strict SR = RU)
      --sfifo-sr-pct P,P  (needs --sfifo; needs the SFIFO appendix patch) SR segment by the % of the SR filled by
                        reinsertions: segment = number of thresholds below it (e.g. 10,30). Default: off, every SR in segment 0
      --sfifo R,R,..    SR eviction order: segmented FIFO with these segment ratios (e.g. 2,1,1; one number = plain
                        FIFO). Default: LRU. Reinsertion with --reinsert is always placement "pi", so every SR is
                        in segment 0: SFIFO then evicts like FIFO (see navy_bc_sr_segment_N_srs in the output)
      --repeat-trace    replay the trace again when it ends. Default: off; "repeatTraceReplay": true in the -b/-W JSON
                        is switched to false (the run then ends with the trace, before -s if the trace is shorter)
      --max-seconds N   also stop after N seconds     --yes  --no-fresh  -n  -L DIR  -o DIR
EOF
}
hum() { awk -v b="$1" 'BEGIN{ split("B KiB MiB GiB TiB",u," "); i=1; while (b>=1024 && i<5) { b/=1024; i++ } printf "%.1f%s", b, u[i] }'; }
die() { echo "ERROR: $*" >&2; exit 2; }
need() { [ $# -ge 2 ] || die "$1 needs a value"; }
tobytes() { echo "$1" | awk '{s=$1;m=1
  if (match(s,/[KMGT]iB$/)) {u=substr(s,RSTART,1); s=substr(s,1,RSTART-1); m=2^(10*index("KMGT",u))}
  else if (match(s,/[KMGT]B?$/)) {u=substr(s,RSTART,1); s=substr(s,1,RSTART-1); m=10^(3*index("KMGT",u))}
  if (s !~ /^[0-9.]+$/) {print "x"; exit}; printf "%.0f\n", s*m}'; }
b_or_die() { local b; b=$(tobytes "$1"); [ "$b" != x ] || die "bad size: $1"; echo "$b"; }
while [ $# -gt 0 ]; do
  case "$1" in
    -d|--device) need "$@"; DEV="$2"; shift ;;   -b|--base) need "$@"; BASEJ="$2"; shift ;;
    -W|--workload) need "$@"; case "$2" in synthetic) BASEJ="" ;; cdn|oracle|cachelib:*) die "-W $2: verify_prop.sh takes only -W synthetic or -W FILE.json" ;; *) BASEJ="$2" ;; esac; shift ;;
    -c|--nvm) need "$@"; NVM="$2"; shift ;;      -m|--dram) need "$@"; DRAM="$2"; shift ;;
    -s|--stop) need "$@"; STOP="$2"; shift ;;    -t|--threads) need "$@"; THREADS="$2"; shift ;;
    --fdp) need "$@"; FDP="$2"; shift ;;         --sim-handles) need "$@"; SIMH="$2"; shift ;;
    --sr-mb) need "$@"; SRMB="$2"; shift ;;      --clean-sr) need "$@"; CLEANSR="$2"; shift ;;
    --bufs) need "$@"; BUFS="$2"; shift ;;       --clean-threads) need "$@"; CTHR="$2"; shift ;;
    --bighash-pct) need "$@"; BHPCT="$2"; shift ;;
    --otsu) need "$@"; OTSU="$2"; shift ;;       --cap-policy) need "$@"; CAP="$2"; shift ;;
    --cap-params) need "$@"; CAPP="$2"; shift ;; --reinsert) need "$@"; REINS="$2"; shift ;;
    --reinsert-placement) need "$@"; RPL="$2"; shift ;; --admission) need "$@"; ADM="$2"; shift ;;
    --max-seconds) need "$@"; MAXSEC="$2"; shift ;;
    -L|--cachelib) need "$@"; CL="$2"; shift ;;  -o|--out) need "$@"; OUT="$2"; shift ;;
    --no-adopt) NOADOPT=1 ;; --sfifo) need "$@"; SFIFO="$2"; shift ;; --sfifo-sr-pct) need "$@"; SRPCT="$2"; shift ;; --qdepth) need "$@"; QDEPTH="$2"; shift ;; --yes) YES=1 ;; --no-fresh) FRESH=0 ;; --repeat-trace) REPEAT=true ;; -n|--dry-run) DRY=1 ;;
    -h|--help) usage; exit 0 ;; *) die "unknown option: $1 (see -h)" ;;
  esac; shift
done
[ -n "$DEV" ] || { usage; die "-d DEVICE is required"; }
PY=$(command -v python3 || command -v python) || die "python is required"
CB="$CL/build-cachelib/cachebench/cachebench"
[ -x "$CB" ] || [ "$DRY" = 1 ] || die "cachebench not found: $CB (use -L DIR)"
export LD_LIBRARY_PATH="$CL/opt/cachelib/lib:$CL/opt/cachelib/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
case "$FDP" in on|sim|off) ;; *) die "--fdp must be on, sim or off" ;; esac
[ -n "$QDEPTH" ] || { [ "$FDP" = on ] && QDEPTH=1 || QDEPTH=0; }
[ "$FDP" != on ] || [ "$QDEPTH" != 0 ] || die "--fdp on needs --qdepth >= 1 (the sync engine ignores the FDP placement handle)"
[ -z "$BASEJ" ] || [ -f "$BASEJ" ] || die "config not found: $BASEJ"
if [ "$NVM" = max ]; then NVM_B=0; else NVM_B=$(b_or_die "$NVM"); fi; DRAM_B=$(b_or_die "$DRAM"); STOP_B=$(b_or_die "$STOP")
IS_BLK=0; BS=4096; DISK=""
if [ -b "$DEV" ]; then
  IS_BLK=1; LBS=$(blockdev --getss "$DEV" 2>/dev/null || echo 512); [ "$LBS" -gt "$BS" ] && BS=$LBS
  lsblk -nro MOUNTPOINT "$DEV" 2>/dev/null | grep -q . && die "$DEV is mounted"
  [ -w "$DEV" ] || [ "$DRY" = 1 ] || die "no write permission on $DEV (sudo?)"
  DISK=$(basename "$(readlink -f "$DEV")")
  DSIZE=$(blockdev --getsize64 "$DEV" 2>/dev/null || echo 0)
  if [ "$NVM" = max ]; then   # use the device up to its limit, in whole GiB
    NVM_B=$(( DSIZE / 1073741824 * 1073741824 )); echo "NVM = max: $(hum "$NVM_B") of $(hum "$DSIZE")"
  fi
  [ "$DSIZE" -ge "$NVM_B" ] || die "$DEV is $(hum "$DSIZE"), smaller than -c"
  if [ "$YES" = 0 ] && [ "$DRY" = 0 ]; then
    read -r -p "All data on $DEV will be overwritten. Type the device path: " a; [ "$a" = "$DEV" ] || die aborted
  fi
else
  [ "$NVM" != max ] || die "-c max needs a block device"
  [ "$FDP" != on ] || die "--fdp on needs a block device"; FRESH=0
fi
mkdir -p "$OUT" && OUT=$(readlink -f "$OUT"); CFG="$OUT/config.json"

DEV="$DEV" BASEJ="$BASEJ" REPEAT="$REPEAT" NVM_B=$NVM_B DRAM_B=$DRAM_B FDP=$FDP SIMH=$SIMH SRMB=$SRMB CLEANSR=$CLEANSR BUFS=$BUFS \
CTHR=$CTHR REGMB=$REGMB BHPCT=$BHPCT OTSU="$OTSU" CAP="$CAP" CAPP="$CAPP" REINS="$REINS" RPL="$RPL" ADM="$ADM" \
NOADOPT=$NOADOPT SFIFO="$SFIFO" SRPCT="$SRPCT" QDEPTH=$QDEPTH BS=$BS IS_BLK=$IS_BLK DISK="$DISK" THREADS=$THREADS OUTF="$CFG" "$PY" - <<'PY' || die "config generation failed"
import json, os, sys
e = os.environ; MB = 1 << 20
nvm, dram = int(e["NVM_B"]), int(e["DRAM_B"])
if e["BASEJ"]:
    src = json.load(open(e["BASEJ"], encoding="utf-8")); c, t = src["cache_config"], src["test_config"]
    # relative traceFileNames / pool files are looked up in configPath, which defaults to the directory of the
    # generated config.json (OUT), not of your base config: point it back (verify.sh does the same)
    if not t.get("configPath"): t["configPath"] = os.path.dirname(os.path.realpath(e["BASEJ"]))
    if t.get("repeatTraceReplay") and e["REPEAT"] != "true":   # a trace is replayed once (the run ends with the trace)
        t["repeatTraceReplay"] = False
        print("   note: repeatTraceReplay true -> false in the base config (--repeat-trace keeps it)", file=sys.stderr)
    elif e["REPEAT"] == "true": t["repeatTraceReplay"] = True
    if "proposed" in c:
        print("   note: 'proposed' of the base config is replaced by this script's options (--otsu, --cap-policy, ...)", file=sys.stderr)
    for k in list(c):
        if k.startswith("navy") and k not in ("navyBigHashBucketSize", "navySmallItemMaxSize") or k in ("nvmCachePaths", "deviceEnableFDP", "proposed") + (("nvmAdmissionDram",) if e["ADM"] else ()):
            if k not in ("navyReaderThreads", "navyWriterThreads", "navyParcelMemoryMB", "navyBlockSize"):
                del c[k]
    dram_mb = c.get("cacheSizeMB", dram // MB)
else:
    sizes = [100, 800, 4000, 30000, 200000]; probs = [0.3, 0.35, 0.3, 0.05]
    avg = sum(p * (a + b) / 2 for p, a, b in zip(probs, sizes, sizes[1:]))
    t = {"generator": "online", "numThreads": int(e["THREADS"]), "numKeys": max(100000, int(3 * nvm / avg)),
         "keySizeRange": [16, 32], "keySizeRangeProbability": [1.0], "valSizeRange": sizes,
         "valSizeRangeProbability": probs, "getRatio": 0.8, "setRatio": 0.2, "enableLookaside": True}
    c = {"poolRebalanceIntervalSec": 0}; dram_mb = dram // MB
t["numOps"] = 10**12
c.update({"cacheSizeMB": dram_mb, "nvmCacheSizeMB": nvm // MB, "nvmCachePaths": [e["DEV"]],
          "truncateNvmFile": e["IS_BLK"] != "1", "navyBlockSize": int(e["BS"]),
          "navyBigHashSizePct": int(e["BHPCT"]), "navySmallItemMaxSize": 2048,
          "navyRegionSizeMB": int(e["REGMB"]), "printNvmCounters": True,
          "navyCleanRegionThreads": int(e["CTHR"])})
# the proposed method, as the "proposed" sub-configs (cachebench expands them to the flat navy*/nvm* keys).
# The command line takes "k=v/k=v" strings: split them into typed JSON values.
def kv(s):
    d = {}
    for item in filter(None, s.split("/")):
        k, _, v = item.partition("=")
        for cast in (int, float, str):
            try: d[k] = cast(v); break
            except ValueError: pass
    return d
# a group that is written is on, one that is left out is off ("" on the command line = left out)
c["proposed"] = {
    "superRegion": {"sizeMB": int(e["SRMB"]), "clean": int(e["CLEANSR"])},
    "classifier": {"type": "otsu", **kv(e["OTSU"])},
    "reinsertion": {"placement": e["RPL"], "cb": (True if e["REINS"] == "on" else kv(e["REINS"])) if e["REINS"] else False},
}
if e["CAP"]: c["proposed"]["capacity"] = {"policy": e["CAP"], **kv(e["CAPP"])}
if e["ADM"]: c["proposed"]["admission"] = {} if e["ADM"] == "on" else kv(e["ADM"])
if e["NOADOPT"] == "1": c["proposed"]["superRegion"]["adopt"] = False
# NavyConfig demands threads <= navyCleanRegions+1 even in SR mode (the SR free list
# does not use navyCleanRegions), and buffers >= 2*navyCleanRegions.
cr = max(1, int(e["CTHR"]) - 1)
c["navyCleanRegions"] = cr
c["navyNumInmemBuffers"] = max(int(e["BUFS"]), 2 * cr)
if e["IS_BLK"] == "1": c["writeAmpDeviceList"] = [e["DISK"]]
if e["SFIFO"]: c["navySegmentedFifoSegmentRatio"] = [int(x) for x in e["SFIFO"].split(",")]
if e["SRPCT"]: c["navySfifoSrReinsertPct"] = [int(x) for x in e["SRPCT"].split(",")]
if e["FDP"] == "on": c.update({"navyEnableIoUring": True, "deviceEnableFDP": True})
if int(e["QDEPTH"]) > 0: c["navyQDepth"] = int(e["QDEPTH"])
if e["FDP"] == "sim": c.update({"navySimFdpPlacementHandles": int(e["SIMH"]), "navySimFdpRuSizeMB": int(e["SRMB"])})
json.dump({"cache_config": c, "test_config": t}, open(e["OUTF"], "w"), indent=2)
PY

args=(--json_test_config "$CFG" --progress 60 --progress_stats_file "$OUT/time.log"
      --progress_bytes $((STOP_B / 10 > 1073741824 ? STOP_B / 10 : 1073741824)) --stop_bytes "$STOP_B"
      --byte_axis_device --progress_bytes_stats_file "$OUT/bytes.log" --progress_poll_ms 500)
[ "$MAXSEC" != 0 ] && args+=(--stop_seconds "$MAXSEC")
RUNDIR=$(dirname "$(readlink -f "${BASEJ:-$CFG}")")
echo "(cd $RUNDIR && $CB ${args[*]})" > "$OUT/cmd.sh"
[ "$DRY" = 1 ] && { cat "$OUT/cmd.sh"; echo "config: $CFG"; exit 0; }
[ "$FRESH" = 1 ] && { nvme_trim "$DEV" || die "trim failed"; }
t0=$(date +%s); (cd "$RUNDIR" && "$CB" "${args[@]}") > "$OUT/out.log" 2>&1; rc=$?; el=$(( $(date +%s) - t0 ))
[ "$IS_BLK" = 1 ] || rm -f "$DEV"

FINAL=$(awk '/\[byte:FINAL\]/{f=1} f' "$OUT/bytes.log" 2>/dev/null)
cnt() { printf '%s\n' "$FINAL" | awk -v k="$1" -F' +: +' '$1==k { gsub(/,/,"",$2); print $2+0; exit }'; }
sumc() { printf '%s\n' "$FINAL" | awk -v p="$1" -F' +: +' 'index($1,p)==1 { gsub(/,/,"",$2); s+=$2 } END{print s+0}'; }
P=0; F=0; W=0
pass() { P=$((P+1)); echo "   PASS  $*"; }; fail() { F=$((F+1)); echo "   FAIL  $*"; }; warn() { W=$((W+1)); echo "   WARN  $*"; }
gt0() { # gt0 LABEL VALUE [warn]
  awk -v v="${2:-0}" 'BEGIN{exit !(v>0)}' && pass "$1 = $2" || { [ "${3:-}" = warn ] && warn "$1 = ${2:-0} (expected > 0)" || fail "$1 = ${2:-0} (expected > 0)"; }; }
eq0() { awk -v v="${2:-0}" 'BEGIN{exit !(v==0)}' && pass "$1 = ${2:-0}" || { [ "${3:-}" = warn ] && warn "$1 = $2 (expected 0)" || fail "$1 = $2 (expected 0)"; }; }

echo "== proposed-method checks (${el}s)"
[ "$rc" = 0 ] && pass "cachebench exit 0" || fail "cachebench exit $rc (see $OUT/out.log)"
[ -n "$FINAL" ] && pass "byte axis FINAL block" || fail "no FINAL block in bytes.log"
grep -aq '\[byte:STOP\]' "$OUT/bytes.log" 2>/dev/null && pass "byte axis STOP reached" || {
  fail "STOP not reached"
  [ -z "$BASEJ" ] || [ "$REPEAT" = true ] || echo "         (a trace is replayed once: if it is shorter than -s the run ends first; --repeat-trace, or a smaller -s)"
  grep -a -m3 -E '^[EF][0-9]{4} ' "$OUT/out.log" | sed 's/^/         /' | cut -c1-220
  grep -aq 'Failed to open trace file' "$OUT/out.log" && fail "trace file not found (relative names are looked up in configPath = $(grep -a -o '"configPath": "[^"]*"' "$CFG" | head -1))"; }
if [ "$FDP" = on ]; then
  if grep -aq 'io_engine io_uring FDP enabled' "$OUT/out.log"; then pass "io_uring with FDP in use"
  grep -a 'FDP: RU size\|SuperRegion :=' "$OUT/out.log" | head -2 | sed 's/^.*\] /   info  /'
  rudiag_report "$OUT/out.log" "$OUT/ru_diag.tsv"
  [ "$RD_N" -gt 0 ] && { [ "$RD_X" = 0 ] && pass "all $RD_N SR switches exact: one SR per RU (RUDIAG)" || warn "$RD_X of $RD_N SR switches not exact (RUDIAG; see ru_diag.tsv)"; }
  else X="$OUT"; fail "io_uring/FDP not active: $(grep -a 'async io context' "$OUT/out.log" | head -1 | sed 's/^.*\] //' | cut -c1-110) $(grep -a "FDP mode could not be enabled" "$X/out.log" | head -1 | sed "s/^.*\] //" | cut -c1-120) [hint: --fdp on needs navyQDepth>0 (--qdepth), liburing in the build, and an NVMe FDP namespace]"; fi
fi
echo " -- SR-unit eviction"
grep -aq 'SuperRegion mode' "$OUT/out.log" && pass "SuperRegion mode on" || fail "SuperRegion mode not enabled"
gt0 navy_bc_sr_reclaims "$(cnt navy_bc_sr_reclaims)"
[ "$FDP" = off ] || gt0 navy_device_ruh_updates "$(cnt navy_device_ruh_updates)"
echo " -- size classification (otsu)"
np=0; for p in 0 1 2 3 4 5 6 7; do v=$(cnt "navy_bc_placement_${p}_inserts"); awk -v v="${v:-0}" 'BEGIN{exit !(v>0)}' && np=$((np+1)); done
if [ "$np" -ge 2 ]; then pass "$np classes received inserts"; else
  fail "only $np class received inserts (classifier did not split)"
  # why: admits 0 = no admission reached Otsu (patch fix-otsu-replay missing for piecewise/block-replay?),
  # recalcs 0 = fewer admits than recalc, nosplits = recalcs = no size split worth making (1 size bin?)
  echo "         tau=$(cnt navy_bc_tau) rep_admits=$(cnt navy_bc_rep_admits) otsu: admits=$(cnt navy_bc_otsu_admits) recalcs=$(cnt navy_bc_otsu_recalcs) nosplits=$(cnt navy_bc_otsu_nosplits) adm_bins=$(cnt navy_bc_otsu_adm_bins) req_bins=$(cnt navy_bc_otsu_req_bins)"
fi
echo " -- ghost-cache capacity allocation"
grep -aq "capacity policy '$CAP' installed" "$OUT/out.log" && pass "capacity policy '$CAP' installed" || fail "capacity policy '$CAP' not installed"
gt0 navy_bc_ghost_entries "$(cnt navy_bc_ghost_entries)"
gt0 "ghost evictions (bytes, all classes)" "$(sumc navy_bc_ghost_evict_bytes_)"
gt0 "ghost windows (capacity decisions)" "$(sumc navy_bc_ghost_win_)" warn
if [ -n "$SFIFO" ]; then echo " -- SR eviction order: segmented FIFO [$SFIFO]${SRPCT:+, segment by reinserted share [$SRPCT]%}"; else echo " -- SR eviction order: LRU"; fi
if [ -n "$SFIFO" ]; then
  seln=FIFO; case "$SFIFO" in *,*) seln="segmented FIFO" ;; esac
  grep -aq "capacity policy .$CAP. installed ($seln selection)" "$OUT/out.log" && pass "capacity floors use $seln selection" || fail "capacity policy does not use $seln selection (see out.log)"
  segs=""; for sg in 0 1 2 3 4 5; do v=$(cnt "navy_bc_sr_segment_${sg}_srs"); [ -n "$v" ] && segs="$segs seg$sg=$v"; done
  echo "   info  SRs per segment at the end:${segs:- (none: one ratio = FIFO)}; demotions $(cnt navy_bc_sfifo_demotions)"
  hist=""; for b in 0 1 2 3 4 5 6 7 8 9 10; do v=$(cnt "navy_bc_sr_reinspct_b$b"); [ -n "$v" ] && hist="$hist $((b*10))%:$v"; done
  [ -n "$hist" ] && echo "   info  sealed SRs by reinserted share:$hist"
else
  grep -aq "capacity policy .$CAP. installed (LRU selection)" "$OUT/out.log" && pass "capacity floors use LRU selection" || warn "capacity policy is not on LRU selection"
fi
echo " -- reinsertion threshold"
y=$(cnt navy_bc_reinsert_cb_yes); n=$(cnt navy_bc_reinsert_cb_no)
gt0 navy_bc_reinsert_cb_yes "$y"; gt0 navy_bc_reinsert_cb_no "$n" warn
gt0 navy_bc_reinsertions "$(cnt navy_bc_reinsertions)"
[ -n "$ADM" ] && { echo " -- DRAM admission filter"; gt0 dram_ap_bc_ghost "$(cnt dram_ap_bc_ghost)"; }
echo " -- buffers / clean SRs were enough"
eq0 navy_bc_sr_no_buffer "$(cnt navy_bc_sr_no_buffer)" warn
eq0 navy_bc_reclaim_alloc_fail_buffer "$(cnt navy_bc_reclaim_alloc_fail_buffer)" warn
eq0 navy_bc_reinsert_deferred_drop "$(cnt navy_bc_reinsert_deferred_drop)" warn
eq0 navy_bc_sr_no_free "$(cnt navy_bc_sr_no_free)" warn
eq0 navy_device_write_errors "$(cnt navy_device_write_errors)"
nand=$(printf '%s\n' "$FINAL" | grep -a -m1 '^NVM bytes written (nand)' | grep -o '[0-9.]* GB')
dwaf=$(printf '%s\n' "$FINAL" | grep -a -m1 '^NVM dev write amplification' | grep -o '[0-9.]*$')
awap=$(printf '%s\n' "$FINAL" | grep -a -m1 '^NVM app write amplification' | grep -o '[0-9.]*$')
echo "   info  app WAF ${awap:-?}, device WAF ${dwaf:-?} (nand ${nand:-?}); stats: $OUT/bytes.log"
slim_stats "$OUT/bytes.log" "$OUT/time.log"   # analysed: keep curves only
res=PASS; [ "$F" -gt 0 ] && res=FAIL
echo "-> $res ($P pass, $F fail, $W warn)"
[ "$F" = 0 ]
