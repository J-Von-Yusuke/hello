#!/usr/bin/env bash
. "$(cd "$(dirname "$0")" && pwd)/fdp_lib.sh" || { echo "fdp_lib.sh missing: copy the whole deploy/ directory" >&2; exit 1; }
# kvsweep.sh - BigHash-off KV workload: baseline CacheLib vs SR / in-memory
# buffers / clean threads, with CPU, disk I/O and memory (VSZ/RSS) sampled.
#
# Use it BEFORE the real experiment: run the baseline first, see how much the
# settings move throughput, CPU, iostat-like numbers and RAM, then decide.
#
#   sudo ./kvsweep.sh -d /dev/nvme1n1p2 -b my_metakv.json -c 240GiB --stop 300GB
#   sudo ./kvsweep.sh -d /dev/nvme1n1p2 -b my_metakv.json -c 240GiB --arms "base reg:64:128:4"
#   ./kvsweep.sh -d /dev/shm/kv.dev -b smoke.json -c 2GiB --stop 6GB --fdp sim   # RAM check
#
# -b is your cachebench config (MetaKV etc.). Its cache_config / test_config are
# kept; only NVM path/size, BigHash (forced off), and the clean-region knobs are
# replaced per arm. Its numOps is raised so the byte axis (--stop) ends the run.
#
# arms (space separated; default = all of these):
#   base                     your config unchanged except BigHash off
#   reg:CLEAN:BUFS:THREADS   baseline, tuned: navyCleanRegions / navyNumInmemBuffers
#                            / navyCleanRegionThreads
#   sr:SRMB:CLEANSR:BUFS:THREADS
#                            SuperRegion mode (needs the patched cachebench):
#                            navySuperRegionSizeMB / navyCleanSuperRegions /
#                            navyNumInmemBuffers / navyCleanRegionThreads
#   (BUFS must be >= 2*CLEAN for reg, as NavyConfig requires; sr uses the SR's
#    own free list, so navyCleanRegions is not set.)
set -uo pipefail

CL="$HOME/cachelib-ru"; DEV=""; BASEJ=""; REPEAT=false; NVM=""; DRAM=4GiB; THREADS=16; STOP=300GB; WARM=0
PBYTES=10GB; SAMPLE=5; OUT="./kvsweep-$(date +%Y%m%d-%H%M%S)"
QDEPTH=""; NOADOPT=0; FDP=off; SIMH=8; SIMRU=1GiB; REGMB=16; YES=0; FRESH=1; DRY=0; MAXSEC=0
ARMS="base reg:64:128:4 sr:1024:2:4:4 sr:1024:2:8:4 sr:1024:2:16:4 sr:1024:2:8:2 sr:1024:1:8:4"

usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d;s/^# \{0,1\}//'; cat <<'EOF'

options
  -d, --device PATH    block device or file for NVM (ALL DATA ON A BLOCK DEVICE IS LOST)
  -b, --base FILE      cachebench JSON config for the KV workload
                       (omitted: built-in synthetic KV trace, 50B..16KB values, set-heavy, working set
                        ~3x NVM, so the SSD is kept busy; then -m / -t apply and -c is required)
  -m, --dram SIZE      DRAM cache, built-in workload only (default 4GiB)
  -t, --threads N      workload threads, built-in workload only (default 16)
  -c, --nvm SIZE|max   nvmCacheSizeMB to use, e.g. 240GiB; max = whole device rounded down
                       to GiB (default: value in --base)
  -s, --stop SIZE      stop after SIZE device bytes     (default 300GB)
  -w, --warmup SIZE    WARMUP block at SIZE             (default 0 = none)
      --progress-bytes S  byte-axis interval            (default 10GB)
      --max-seconds N  also stop after N seconds        (default 0 = off)
      --arms "LIST"    arms to run (see above)
      --sample N       sampling period of CPU/IO/RSS, s (default 5)
      --fdp off|on|sim FDP on the device                (default off)
      --qdepth N       navyQDepth: needed for io_uring (default 1 with --fdp on; 0 = sync engine, which
                       ignores the FDP placement handle)
      --no-adopt       SR arms: reinsertion never adopts the reclaiming SR (strict SR = RU)
      --no-fresh       no NVMe Trim (nvme dsm --ad) before each arm
      --yes            do not ask before writing a block device
      --repeat-trace   replay the trace again when it ends. Default: off; "repeatTraceReplay": true in the -b JSON
                       is switched to false (the arm then ends with the trace, before -s if the trace is shorter)
  -L, --cachelib DIR   CacheLib checkout (default ~/cachelib-ru)
  -o, --out DIR        output directory
  -n, --dry-run        write configs only
EOF
}
die() { echo "ERROR: $*" >&2; exit 2; }
need() { [ $# -ge 2 ] || die "$1 needs a value"; }
tobytes() { echo "$1" | awk '{s=$1;m=1
  if (match(s,/[KMGT]iB$/)) {u=substr(s,RSTART,1); s=substr(s,1,RSTART-1); m=2^(10*index("KMGT",u))}
  else if (match(s,/[KMGT]B?$/)) {u=substr(s,RSTART,1); s=substr(s,1,RSTART-1); m=10^(3*index("KMGT",u))}
  if (s !~ /^[0-9.]+$/) {print "x"; exit}; printf "%.0f\n", s*m}'; }
b_or_die() { local b; b=$(tobytes "$1"); [ "$b" != x ] || die "bad size: $1"; echo "$b"; }

while [ $# -gt 0 ]; do
  case "$1" in
    -d|--device) need "$@"; DEV="$2"; shift ;;
    -b|--base) need "$@"; BASEJ="$2"; shift ;;
    -m|--dram) need "$@"; DRAM="$2"; shift ;;
    -t|--threads) need "$@"; THREADS="$2"; shift ;;
    -c|--nvm) need "$@"; NVM="$2"; shift ;;
    -s|--stop) need "$@"; STOP="$2"; shift ;;
    -w|--warmup) need "$@"; WARM="$2"; shift ;;
    --progress-bytes) need "$@"; PBYTES="$2"; shift ;;
    --max-seconds) need "$@"; MAXSEC="$2"; shift ;;
    --arms) need "$@"; ARMS="$2"; shift ;;
    --sample) need "$@"; SAMPLE="$2"; shift ;;
    --fdp) need "$@"; FDP="$2"; shift ;;
    --no-fresh) FRESH=0 ;;
    --no-adopt) NOADOPT=1 ;;
    --qdepth) need "$@"; QDEPTH="$2"; shift ;;
    --yes) YES=1 ;;
    --repeat-trace) REPEAT=true ;;
    -L|--cachelib) need "$@"; CL="$2"; shift ;;
    -o|--out) need "$@"; OUT="$2"; shift ;;
    -n|--dry-run) DRY=1 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (see -h)" ;;
  esac
  shift
done
[ -n "$DEV" ] || { usage; die "-d is required"; }
[ -z "$BASEJ" ] || [ -f "$BASEJ" ] || die "config not found: $BASEJ"
[ -n "$BASEJ" ] || [ -n "$NVM" ] || die "-c SIZE is required without -b"
command -v python3 >/dev/null || die "python3 is required"
CB="$CL/build-cachelib/cachebench/cachebench"
[ -x "$CB" ] || [ "$DRY" = 1 ] || die "cachebench not found: $CB (use -L DIR)"
export LD_LIBRARY_PATH="$CL/opt/cachelib/lib:$CL/opt/cachelib/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
case "$FDP" in off|on|sim) ;; *) die "--fdp must be off, on or sim" ;; esac
[ -n "$QDEPTH" ] || { [ "$FDP" = on ] && QDEPTH=1 || QDEPTH=0; }
[ "$FDP" != on ] || [ "$QDEPTH" != 0 ] || die "--fdp on needs --qdepth >= 1 (the sync engine ignores the FDP placement handle)"
STOP_B=$(b_or_die "$STOP"); WARM_B=$(b_or_die "$WARM"); PB_B=$(b_or_die "$PBYTES")
NVM_MB=""; [ -z "$NVM" ] || [ "$NVM" = max ] || NVM_MB=$(( $(b_or_die "$NVM") / 1048576 ))

IS_BLK=0; BS=4096; DISK=""
if [ -b "$DEV" ]; then
  IS_BLK=1
  LBS=$(blockdev --getss "$DEV" 2>/dev/null || echo 512); [ "$LBS" -gt "$BS" ] && BS=$LBS
  lsblk -nro MOUNTPOINT "$DEV" 2>/dev/null | grep -q . && die "$DEV is mounted"
  [ -w "$DEV" ] || [ "$DRY" = 1 ] || die "no write permission on $DEV (sudo?)"
  DISK=$(basename "$(readlink -f "$DEV")")   # key in /proc/diskstats
  if [ "$NVM" = max ]; then   # the whole device, rounded down to GiB
    DSIZE=$(blockdev --getsize64 "$DEV"); NVM_MB=$(( DSIZE / 1073741824 * 1024 )); echo "NVM = max: $NVM_MB MiB of $((DSIZE / 1048576)) MiB"
  fi
else
  [ "$FDP" != on ] || die "--fdp on needs an NVMe block device"
  [ "$NVM" != max ] || die "-c max needs a block device"
  FRESH=0
fi
[ "$FDP" != on ] || [ "$IS_BLK" = 1 ] || die "--fdp on needs a block device"

echo "== plan: device $DEV, base $BASEJ, NVM ${NVM_MB:-from config} MiB, stop $STOP, BigHash OFF, fdp $FDP"
echo "   arms: $ARMS"
if [ "$IS_BLK" = 1 ] && [ "$YES" = 0 ] && [ "$DRY" = 0 ]; then
  echo "WARNING: all data on $DEV will be overwritten (once per arm)."
  read -r -p "Type the device path to continue: " ans; [ "$ans" = "$DEV" ] || die "aborted"
fi
mkdir -p "$OUT" || die "cannot create $OUT"; OUT=$(readlink -f "$OUT")
[ -z "$BASEJ" ] || BASEJ=$(readlink -f "$BASEJ")

gen_config() { # gen_config ARM OUTFILE
  ARM="$1" OUTF="$2" BASEJ="$BASEJ" REPEAT="$REPEAT" DEV="$DEV" NVM_MB="$NVM_MB" FDP="$FDP" SIMH="$SIMH" SIMRU="$SIMRU" \
  DRAM_B="$(b_or_die "$DRAM")" THREADS="$THREADS" NOADOPT="$NOADOPT" QDEPTH="$QDEPTH" BS="$BS" REGMB="$REGMB" IS_BLK="$IS_BLK" DISK="$DISK" python3 - <<'PY'
import json, os, sys
e = os.environ
if e["BASEJ"]:
    src = json.load(open(e["BASEJ"], encoding="utf-8"))
    c, t = src["cache_config"], src["test_config"]
    # relative traceFileNames are looked up in configPath (default: the directory of the generated config.json)
    if not t.get("configPath"): t["configPath"] = os.path.dirname(e["BASEJ"])
    if t.get("repeatTraceReplay") and e["REPEAT"] != "true":   # a trace is replayed once (the run ends with the trace)
        t["repeatTraceReplay"] = False
        print("   note: repeatTraceReplay true -> false in the base config (--repeat-trace keeps it)", file=sys.stderr)
    elif e["REPEAT"] == "true": t["repeatTraceReplay"] = True
else:   # synthetic KV trace: small values, set-heavy, working set ~3x NVM
    sizes = [50, 200, 800, 2000, 16000]; probs = [0.4, 0.35, 0.2, 0.05]
    avg = 24 + sum(p * (a + b) / 2 for p, a, b in zip(probs, sizes, sizes[1:]))
    nvm = int(e["NVM_MB"]) << 20
    t = {"generator": "online",   # no up-front key table (the default one builds numKeys strings at start)
         "numThreads": int(e["THREADS"]), "numKeys": int(3 * nvm / avg),
         "keySizeRange": [16, 32], "keySizeRangeProbability": [1.0], "valSizeRange": sizes,
         "valSizeRangeProbability": probs, "getRatio": 0.6, "setRatio": 0.4, "enableLookaside": True}
    c = {"poolRebalanceIntervalSec": 0, "cacheSizeMB": int(e["DRAM_B"]) >> 20, "navySmallItemMaxSize": 640}
t["numOps"] = 10**12                      # the byte axis ends the run
for k in list(c):                         # drop knobs this script owns
    if k in ("navyCleanRegions", "navyCleanRegionThreads", "navyNumInmemBuffers",
             "navySuperRegionSizeMB", "navyCleanSuperRegions", "nvmCachePaths"):
        del c[k]
c.update({"nvmCachePaths": [e["DEV"]], "navyBigHashSizePct": 0, "navyBlockSize": int(e["BS"]),
          "navyRegionSizeMB": int(e["REGMB"]), "truncateNvmFile": e["IS_BLK"] != "1",
          "printNvmCounters": True})
if e["NVM_MB"]:
    c["nvmCacheSizeMB"] = int(e["NVM_MB"])
if e["IS_BLK"] == "1":
    c["writeAmpDeviceList"] = [e["DISK"]]
if e["FDP"] == "on":
    c.update({"navyEnableIoUring": True, "deviceEnableFDP": True})
if int(e["QDEPTH"]) > 0:
    c["navyQDepth"] = int(e["QDEPTH"])
parts = e["ARM"].split(":")
if parts[0] == "reg":
    clean, bufs, thr = map(int, parts[1:4])
    assert bufs >= 2 * clean, "BUFS must be >= 2*CLEAN"
    c.update(navyCleanRegions=clean, navyNumInmemBuffers=bufs, navyCleanRegionThreads=thr)
elif parts[0] == "sr":
    srmb, csr, bufs, thr = map(int, parts[1:5])
    if e["FDP"] == "sim":
        c.update(navySimFdpPlacementHandles=int(e["SIMH"]), navySimFdpRuSizeMB=srmb)
    cr = max(1, thr - 1)   # NavyConfig: threads <= navyCleanRegions+1 (unused by the SR free list)
    bufs = max(bufs, 2 * cr)
    c.update(navyCleanRegions=cr, navySuperRegionSizeMB=srmb, navyCleanSuperRegions=csr, navyNumInmemBuffers=bufs,
             navyCleanRegionThreads=thr, navyPlacementSizeThresholds=[8192, 65536],
             navyReinsertPlacement="ii")
    if e["NOADOPT"] == "1":
        c["navyAdoptSR"] = False
elif parts[0] != "base":
    raise SystemExit("bad arm: " + e["ARM"])
print(json.dumps({"nvm_mb": c.get("nvmCacheSizeMB"), "dram_mb": c.get("cacheSizeMB")}))
json.dump({"cache_config": c, "test_config": t}, open(e["OUTF"], "w"), indent=2)
PY
}

# sampler: ts, cpu jiffies (utime+stime), VmSize kB, VmRSS kB, disk sectors rd/wr, io ms
sampler() { # sampler PID DISK OUTFILE
  local pid="$1" disk="$2" f="$3" t0; t0=$(date +%s)
  echo -e "t\tcpu_j\tvsz_kb\trss_kb\trd_sec\twr_sec\tio_ms" > "$f"
  while kill -0 "$pid" 2>/dev/null; do
    local cj vsz rss rd wr io
    cj=$(awk '{print $14+$15}' "/proc/$pid/stat" 2>/dev/null)
    vsz=$(awk '/^VmSize/{print $2}' "/proc/$pid/status" 2>/dev/null)
    rss=$(awk '/^VmRSS/{print $2}' "/proc/$pid/status" 2>/dev/null)
    read -r rd wr io < <(awk -v d="$disk" '$3==d{print $6, $10, $13}' /proc/diskstats)
    echo -e "$(( $(date +%s) - t0 ))\t${cj:-0}\t${vsz:-0}\t${rss:-0}\t${rd:-0}\t${wr:-0}\t${io:-0}" >> "$f"
    sleep "$SAMPLE"
  done
}

SUM="$OUT/summary.tsv"
printf 'arm\trc\telapsed_s\tops_M\tops_per_s\thit_pct\tnvm_hit_pct\tcpu_pct_avg\tcpu_cores_avg\tvsz_peak_GiB\trss_peak_GiB\tdisk_wr_MBps\tdisk_rd_MBps\tdisk_util_pct\tapp_waf\tdev_waf\n' > "$SUM"
CLK=$(getconf CLK_TCK)

for arm in $ARMS; do
  d="$OUT/${arm//:/_}"; mkdir -p "$d"
  echo; echo "== arm $arm"
  gen_config "$arm" "$d/config.json" || die "config generation failed for $arm"
  args=(--json_test_config "$d/config.json"
        --progress 60 --progress_stats_file "$d/time.log"
        --progress_bytes "$PB_B" --stop_bytes "$STOP_B" --byte_axis_device
        --progress_bytes_stats_file "$d/bytes.log" --progress_poll_ms 500)
  [ "$WARM_B" != 0 ] && args+=(--warmup_bytes "$WARM_B")
  [ "$MAXSEC" != 0 ] && args+=(--stop_seconds "$MAXSEC")
  echo "$CB ${args[*]}" > "$d/cmd.sh"
  [ "$DRY" = 1 ] && { cat "$d/cmd.sh"; continue; }
  [ "$FRESH" = 1 ] && { nvme_trim "$DEV" || die "trim failed"; }
  [ "$IS_BLK" = 1 ] || rm -f "$DEV"
  t0=$(date +%s)
  "$CB" "${args[@]}" > "$d/out.log" 2>&1 &
  CBPID=$!
  sampler "$CBPID" "${DISK:-none}" "$d/sample.tsv" &
  SPID=$!
  if command -v iostat >/dev/null && [ -n "$DISK" ]; then
    iostat -x -d "$DISK" "$SAMPLE" > "$d/iostat.log" 2>&1 & IOPID=$!
  else IOPID=""; fi
  wait "$CBPID"; rc=$?
  t1=$(date +%s); el=$((t1 - t0))
  kill "$SPID" $IOPID 2>/dev/null; wait "$SPID" 2>/dev/null
  [ "$IS_BLK" = 1 ] || rm -f "$DEV"

  FINAL=$(awk '/\[byte:FINAL\]/{f=1} f' "$d/bytes.log" 2>/dev/null)
  printf '%s\n' "$FINAL" > "$d/final.txt"
  hdr=$(printf '%s\n' "$FINAL" | head -1)
  gv() { printf '%s\n' "$hdr" | grep -o "$1" | head -1 | grep -o '[0-9.]*' | head -1; }
  warm=$(printf '%s\n' "$FINAL" | awk '/Since Warmup/{f=1} /^== Ops Since/{f=0} f'); [ -n "$warm" ] || warm="$FINAL"
  hv() { printf '%s\n' "$warm" | grep -a -m1 "^$1 *:" | grep -o '[0-9.]*%' | tr -d %; }
  fv() { printf '%s\n' "$FINAL" | grep -a -m1 "^$1" | grep -o '[0-9.]*$'; }
  opsm=$(gv 'ops=[0-9.]*M')
  stats=$(awk -F'\t' -v clk="$CLK" -v el="$el" 'NR==1{next}
      NR==2{c0=$2; r0=$5; w0=$6; i0=$7; t0=$1}
      {c1=$2; r1=$5; w1=$6; i1=$7; t1=$1; if($3>v)v=$3; if($4>r)r=$4}
      END{dt=t1-t0; if(dt<=0)dt=1
          printf "%.1f\t%.2f\t%.2f\t%.2f\t%.0f\t%.0f\t%.1f",
            (c1-c0)/clk/dt*100, (c1-c0)/clk/dt, v/1048576, r/1048576,
            (w1-w0)*512/1e6/dt, (r1-r0)*512/1e6/dt, (i1-i0)/10/dt}' "$d/sample.tsv")
  # stats: cpu%, cores, vsz GiB, rss GiB, wr MB/s, rd MB/s, util% (cpu% is of one core)
  ops_s=$(awk -v m="${opsm:-0}" -v e="$el" 'BEGIN{printf "%.0f", m*1e6/(e>0?e:1)}')
  awk -F'\t' -v a="$arm" -v rc="$rc" -v el="$el" -v om="${opsm:-}" -v os="$ops_s" \
      -v h="$(hv 'Hit Ratio')" -v nh="$(hv 'NVM Hit Ratio')" \
      -v aw="$(fv 'NVM app write amplification')" -v dw="$(fv 'NVM dev write amplification')" \
      -v st="$stats" 'BEGIN{OFS="\t"; split(st,s,"\t"); print a,rc,el,om,os,h,nh,s[1],s[2],s[3],s[4],s[5],s[6],s[7],aw,dw}' >> "$SUM"
  if [ "$FDP" = on ] && ! grep -aq 'io_engine io_uring FDP enabled' "$d/out.log"; then X="$d"; echo "   WARNING: io_uring/FDP NOT active in this arm: $(grep -a 'FDP mode could not be enabled' "$d/out.log" | head -1 | sed "s/^.*\] //" | cut -c1-120) (needs --qdepth > 0, liburing in the build, an NVMe FDP namespace)"; fi
  echo "   rc=$rc ${el}s  $(tail -1 "$SUM" | cut -f4-8)"
  [ "$rc" = 0 ] || echo "   (cachebench failed: tail $d/out.log)"
  slim_stats "$d/bytes.log" "$d/time.log"   # FINAL is in final.txt; keep curves only
done

[ "$DRY" = 1 ] && { echo; echo "dry run: configs in $OUT"; exit 0; }
echo; echo "== summary ($SUM)"
column -t -s $'\t' "$SUM" 2>/dev/null || cat "$SUM"
echo
echo "reading it: compare each arm to 'base' -> ops_per_s (higher), cpu_cores_avg (CPU cost),"
echo "rss_peak/vsz_peak (buffers add RSS), disk_util_pct (near 100 = SSD-bound), app/dev waf."
echo "ops_per_s = total ops / wall time (includes warm-up); use time.log / bytes.log for the curve."
