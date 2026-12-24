#!/usr/bin/env bash
# check_env.sh - can the scripts of deploy/ run on this machine? (the SSDs are preflight.sh's job)
#
#   ./check_env.sh -L ~/cachelib-ru              # static: tools, script syntax, line ends, patches, cachebench
#   sudo ./check_env.sh -L ~/cachelib-ru --run   # + a 1-2 min eval6.sh run on a file in /dev/shm
#                                                #   (base, sr, prop) and eval6_report.py: no SSD is touched
# Exit 0 if no FAIL. WARN = works, but look at it.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; CL="$HOME/cachelib-ru"; RUN=0; KEEP=0; SHM=/dev/shm
while [ $# -gt 0 ]; do
  case "$1" in
    -L|--cachelib) CL="$2"; shift ;; --run) RUN=1 ;; --keep) KEEP=1 ;; --dir) SHM="$2"; shift ;;
    -h|--help) sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; echo "  --keep: leave the --run output; --dir DIR: where the --run device file goes (/dev/shm)"; exit 0 ;;
    *) echo "unknown option: $1 (-h)"; exit 2 ;;
  esac; shift
done
P=0; F=0; W=0
pass() { P=$((P+1)); echo "  PASS  $*"; }; fail() { F=$((F+1)); echo "  FAIL  $*"; }; warn() { W=$((W+1)); echo "  WARN  $*"; }
V=cachelib-v20240621
OURS=(ru-stats-ruogc fix-otsu-replay proposed-config reinsert-ii user-logical shutdown-quiesce ii-class-capacity reinsert-dropped navythread-startup ruh-update-sr-only)   # as install.sh, in its order

echo "== 1. tools the scripts call"
for t in bash python3 awk sed grep gzip flock sha1sum readlink timeout dd find xargs tee sort; do
  command -v $t >/dev/null && pass "$t" || fail "$t missing"; done
[ "${BASH_VERSINFO[0]}" -ge 4 ] && pass "bash $BASH_VERSION (associative arrays)" || fail "bash $BASH_VERSION: eval6.sh needs >= 4"
PYV=$(python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null)
python3 -c 'import sys; sys.exit(sys.version_info < (3, 6))' 2>/dev/null && pass "python3 $PYV" || fail "python3 $PYV: >= 3.6 needed"
for t in nvme systemd-run systemctl taskset iostat mpstat fio gdb; do
  command -v $t >/dev/null && pass "$t" || warn "$t missing ($(case $t in nvme) echo 'Trim / FDP: needed with real SSDs' ;; systemd-run|systemctl) echo 'eval6 falls back to taskset (no memory limit)' ;; gdb) echo 'the watchdog keeps only the kernel stacks of a stuck run' ;; *) echo 'eval6 skips that log / baseline' ;; esac))"; done

echo "== 2. the scripts"
for f in "$HERE"/*.sh "$HERE"/*.py "$HERE"/*.patch; do
  [ -f "$f" ] || continue
  grep -q $'\r' "$f" && { fail "$(basename "$f") has CRLF line ends (copied from Windows?): sed -i 's/\\r\$//' $f"; continue; }
  case "$f" in
    *.sh) bash -n "$f" 2>/dev/null && pass "$(basename "$f") parses" || fail "$(basename "$f"): bash -n fails"
          [ -x "$f" ] || warn "$(basename "$f") is not executable (chmod +x, or run it with bash)" ;;
    *.py) python3 -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' "$f" 2>/dev/null && pass "$(basename "$f") parses" || fail "$(basename "$f"): python3 cannot parse it" ;;
  esac
done
for p in "${OURS[@]}"; do [ -f "$HERE/$V-$p.patch" ] || fail "$V-$p.patch missing from $HERE"; done

echo "== 3. CacheLib tree $CL"
CB="$CL/build-cachelib/cachebench/cachebench"
T=$(mktemp -d "${TMPDIR:-/tmp}/check_env.XXXXXX"); trap '[ "$KEEP" = 1 ] || rm -rf "$T"; rm -f "$SHM/check_env.dev"' EXIT
newest=0
if git -C "$CL" rev-parse HEAD >/dev/null 2>&1; then
  # rebuild what the tree should hold: the touched files of HEAD + the patches in install.sh's order
  # (+ the appendix patches, which install.sh keeps when they were in), then compare with the tree
  PS=(); for p in "${OURS[@]}"; do PS+=("$HERE/$V-$p.patch"); done
  FILES=$(cat "${PS[@]}" "$HERE"/$V-appendix-*.patch 2>/dev/null | grep '^+++ b/' | cut -c7- | sort -u)
  mkdir -p "$T/ref"
  for f in $FILES; do mkdir -p "$T/ref/$(dirname "$f")"; git -C "$CL" show "HEAD:$f" > "$T/ref/$f" 2>/dev/null || rm -f "$T/ref/$f"; done
  ok=1; for p in "${PS[@]}"; do [ -f "$p" ] && (cd "$T/ref" && git apply "$p" 2>/dev/null) || { fail "$(basename "$p") does not apply on $(git -C "$CL" rev-parse --short HEAD)"; ok=0; break; }; done
  diffs() { for f in $(cat "${PS[@]}" | grep '^+++ b/' | cut -c7- | sort -u); do cmp -s "$T/ref/$f" "$CL/$f" || echo "$f"; done; }
  if [ $ok = 1 ]; then
    d=$(diffs); extra=""
    for o in "$HERE"/$V-appendix-*.patch; do       # an appendix patch in the tree explains its own differences
      [ -n "$d" ] && [ -f "$o" ] && (cd "$T/ref" && git apply "$o" 2>/dev/null) && { d2=$(diffs); [ "$(echo "$d2" | grep -c .)" -lt "$(echo "$d" | grep -c .)" ] && { d=$d2; extra="$extra $(basename "$o" .patch | sed "s/$V-//")"; }; }
    done
    if [ -z "$d" ]; then pass "the tree = v20240621 + the ${#OURS[@]} patches of install.sh${extra:+ (+$extra)}"
    else fail "the tree differs from the patches of this deploy/ in: $(echo $d) (./install.sh --existing $CL)"; fi
  fi
  for f in $FILES; do t=$(stat -c %Y "$CL/$f" 2>/dev/null || echo 0); [ "$t" -gt "$newest" ] && newest=$t; done
else fail "$CL is not a git checkout of CacheLib (-L)"; fi
if [ -x "$CB" ]; then
  [ "$(stat -c %Y "$CB")" -ge "$newest" ] && pass "cachebench is newer than the patched sources" \
    || fail "cachebench is older than the patched sources: rebuild (./install.sh --existing $CL)"
  for s in navySuperRegionSizeMB "proposed config expanded" byte_axis_user navy_bc_user_logical_written; do
    grep -aq "$s" "$CB" && pass "cachebench knows '$s'" || fail "cachebench lacks '$s' (old build)"; done
  miss=$(LD_LIBRARY_PATH="$CL/opt/cachelib/lib:$CL/opt/cachelib/lib64" ldd "$CB" 2>/dev/null | awk '/not found/{print $1}' | tr '\n' ' ')
  [ -z "$miss" ] && pass "cachebench: every shared library resolves" || fail "cachebench: libraries not found: $miss"
  LD_LIBRARY_PATH="$CL/opt/cachelib/lib:$CL/opt/cachelib/lib64" timeout 20 "$CB" --helpshort >/dev/null 2>&1; rc=$?
  [ $rc -le 1 ] && pass "cachebench starts" || fail "cachebench does not start (rc $rc)"
else fail "cachebench not found: $CB"; fi

echo "== 4. eval6.sh dry run (plan + checks, no device)"
cat > "$T/kv.json" <<'EOF'
{"cache_config": {"cacheSizeMB": 256, "poolRebalanceIntervalSec": 0, "nvmCacheSizeMB": 4096, "navyBlockSize": 4096,
  "navyRegionSizeMB": 16, "navyBigHashSizePct": 0, "navySmallItemMaxSize": 640, "navyHitsReinsertionThreshold": 1,
  "navySegmentedFifoSegmentRatio": [2, 1, 1], "navyCleanRegions": 1},
 "test_config": {"generator": "online", "numOps": 100000000, "numThreads": 8, "numKeys": 400000,
  "keySizeRange": [16, 32], "keySizeRangeProbability": [1.0], "valSizeRange": [200, 2000, 16000, 64000],
  "valSizeRangeProbability": [0.5, 0.35, 0.15], "getRatio": 0.6, "setRatio": 0.4, "enableLookaside": true}}
EOF
E=(-c "$T/kv.json" -d "$SHM/check_env.dev" -L "$CL" --fdp sim --phase main --settle 0 --sr-mb 256
   --warmup 2GiB --stop 5GiB --progress-bytes 1GiB --mem-reserve 2GiB --min-free 1GiB --conds base,sr,prop)
bash "$HERE/eval6.sh" -n "${E[@]}" -o "$T/dry" > "$T/dry.log" 2>&1; rc=$?
plan_ok=1
[ $rc = 0 ] && pass "eval6.sh -n runs (log: $T/dry.log)" || { fail "eval6.sh -n failed (rc $rc): $(grep -m2 'FAIL\|ERROR' "$T/dry.log" | tr '\n' ' ')"; plan_ok=0; }
if [ $plan_ok = 1 ]; then
  cj=$(ls "$T"/dry/main/kv/prop/config.json* 2>/dev/null | head -1)
  for want in '"navyCleanRegionThreads": 4' '"navyNumInmemBuffers": 16' '"placement": "ii_per_hint"' '"clean": 4'; do
    grep -q "$want" "$cj" 2>/dev/null && pass "prop config has $want" || fail "prop config lacks $want ($cj)"; done
  grep -q navySegmentedFifoSegmentRatio "$cj" && fail "prop config still has the config's segmented FIFO" || pass "prop config: LRU (segmented FIFO removed)"
  grep -q -- "--byte_axis_user" "$T/dry/main/kv/prop/cmd.sh" && pass "cmd.sh stops on user-insert logical bytes" || fail "cmd.sh lacks --byte_axis_user"
  sj=$(ls "$T"/dry/main/kv/sr/config.json* 2>/dev/null | head -1)
  python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["cache_config"]["proposed"]["reinsertion"]; sys.exit(r != {"placement": "ii_per_hint", "cb": False})' "$sj" 2>/dev/null \
    && pass "sr config: the config's reinsertions go to their own placement (ii_per_hint, no cb)" || fail "sr config: reinsertion is not {placement: ii_per_hint, cb: false} ($sj)"
fi

echo "== 4b. eval6.py mon watchdog (fake runs, ~15 s)"
WD="$T/wd"; mkdir -p "$WD/hung" "$WD/stall" "$WD/ok"
for x in hung stall ok; do echo "[byte:PROGRESS] byte=1" > "$WD/$x/bytes.log"; done
echo "[byte:FINAL] byte=2" >> "$WD/hung/bytes.log"
sleep 120 & echo $! > "$WD/hung/pid"; HP=$!
sleep 120 & echo $! > "$WD/stall/pid"; SP=$!
( for i in $(seq 1 12); do echo "[byte:PROGRESS] byte=$i" >> "$WD/ok/bytes.log"; sleep 1; done ) & echo $! > "$WD/ok/pid"
timeout 90 python3 "$HERE/eval6.py" mon --interval 1 --min-free 0 --exit-grace 3 --stall 6 --sys "$WD/sys.csv" "$WD/hung" "$WD/stall" "$WD/ok" > "$WD/mon.log" 2>&1
[ -f "$WD/hung/hung_at_exit" ] && [ -s "$WD/hung/hang_bt.txt" ] && ! kill -0 $HP 2>/dev/null && pass "stuck after FINAL: stacks saved, stopped, marked hung_at_exit" \
  || { fail "stuck after FINAL not handled ($WD/mon.log)"; kill $HP 2>/dev/null; }
[ -f "$WD/stall/killed" ] && [ -s "$WD/stall/hang_bt.txt" ] && ! kill -0 $SP 2>/dev/null && pass "stalled run: stacks saved, stopped, marked killed" \
  || { fail "stalled run not handled ($WD/mon.log)"; kill $SP 2>/dev/null; }
ls "$WD/ok" | grep -q 'killed\|hung_at_exit' && fail "a run that moves was stopped" || pass "a run that moves is left alone"

echo "== 4c. eval6.sh extra conditions (dry run: a config that needs all three, one that needs none)"
sed 's/"navyBigHashSizePct": 0/"navyBigHashSizePct": 20/' "$T/kv.json" > "$T/all3.json"
sed 's/"navyHitsReinsertionThreshold": 1,//; s/"navySegmentedFifoSegmentRatio": \[2, 1, 1\], //' "$T/kv.json" > "$T/none.json"
X=("${E[@]:2:${#E[@]}-4}")          # E without -c FILE and --conds LIST
bash "$HERE/eval6.sh" -n -c "$T/all3.json" -c "$T/none.json" "${X[@]}" --kv yes -o "$T/dryx" > "$T/dryx.log" 2>&1
got=$(python3 -c 'import json,sys; print(" ".join(r["cfg"]+"/"+r["cond"] for r in json.load(open(sys.argv[1]))["runs"]))' "$(ls "$T"/dryx/plan.json "$T"/dryx/dry-run/plan.json 2>/dev/null | head -1)" 2>/dev/null)
want=$(for c in base norein sr sr_norein prop prop_nocap base_end; do echo "all3/$c none/$c"; done; echo "all3/orig all3/base_cr16 all3/base_nobh")
[ "$(tr ' ' '\n' <<< "$got" | sort)" = "$(tr ' ' '\n' <<< "$want" | sort)" ] && [ "${got##* }" = all3/base_nobh ] \
  && pass "main conditions first, then orig / base_cr16 / base_nobh only where they apply" || fail "extra conditions: got '$got' ($T/dryx.log)"

if [ "$RUN" = 1 ]; then
  echo "== 5. eval6.sh real run on $SHM/check_env.dev (base, sr, prop; ~1-2 min) + eval6_report.py"
  if [ "$(id -u)" != 0 ]; then fail "--run needs root (eval6.sh runs as root)"
  elif [ "$(df -B1 --output=avail "$SHM" | tail -1)" -lt $((5 << 30)) ]; then fail "$SHM has less than 5GiB free"
  else
    bash "$HERE/eval6.sh" "${E[@]}" --yes -o "$T/run" > "$T/run.log" 2>&1; rc=$?
    [ $rc = 0 ] && pass "eval6.sh finished (log: $T/run.log)" || fail "eval6.sh rc $rc: $(grep -m3 'FAIL\|ERROR' "$T/run.log" | tr '\n' ' ')"
    for c in base sr prop; do grep -q "PASS  main/kv/$c" "$T/run.log" && pass "run $c PASS" || fail "run $c: $(grep "main/kv/$c" "$T/run.log" | tail -1)"; done
    n1=$(awk '/\[byte:FINAL\]/{f=1} f && /navy_bc_placement_1_srs /{print $3}' "$T/run/main/kv/sr/bytes.log" 2>/dev/null | tail -1)
    [ "${n1%.*}" -gt 0 ] 2>/dev/null && pass "sr: reinsertions in their own placement (placement 1: ${n1%.*} SRs)" || fail "sr: placement 1 holds no SR (${n1:-?})"
    b="$T/run/main/kv/prop/bytes.log"
    grep -aq "byte:STOP.*nvmUserB=" "$b" 2>/dev/null && pass "prop stopped on the user-logical axis" || fail "prop: no STOP with nvmUserB in $b"
    iw=$(awk '/\[byte:FINAL\]/{f=1} f && /navy_bc_insert_wait_rewrite /{print $3}' "$b" 2>/dev/null | tail -1)
    [ "${iw%.*}" = 0 ] && pass "prop (ii_per_hint): navy_bc_insert_wait_rewrite = 0" || fail "prop: navy_bc_insert_wait_rewrite = ${iw:-?} (ii_per_hint should make it 0)"
    if [ -s "$T/run/report/report.html" ] && [ "$(wc -l < "$T/run/report/final.csv")" = 4 ]; then pass "eval6_report.py: report.html, final.csv (3 runs)"
    else fail "eval6_report.py output missing ($T/run/report)"; fi
  fi
fi
[ "$KEEP" = 1 ] && echo "  kept: $T"
echo "== result: $P PASS, $W WARN, $F FAIL"
[ "$F" = 0 ]
