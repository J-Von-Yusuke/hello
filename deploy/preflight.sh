#!/usr/bin/env bash
# preflight.sh - check, BEFORE the real experiment, that this machine, the SSD and
# the settings will work. Read-only by default (nothing is written to the device).
#
#   sudo ./preflight.sh -d /dev/nvme0n1 -L ~/cachelib-ru               # static checks
#   sudo ./preflight.sh -d /dev/nvme0n1 -L ~/cachelib-ru -c max -m 40GiB \
#        --sr-mb 1024 --clean-sr 2 --bufs 8 --clean-threads 4          # + settings check
#   sudo ./preflight.sh -d /dev/nvme0n1 -L ~/cachelib-ru --run         # + 2GB smoke on the
#                                                                      #   device (DESTROYS data)
# Exit 0 if no FAIL. WARN = works, but look at it.
set -uo pipefail
CL="$HOME/cachelib-ru"; DEV=""; NVM=max; DRAM=4GiB; SRMB=1024; CLEANSR=2; BUFS=8; CTHR=4; REGMB=16
RUN=0; YES=0; HERE="$(cd "$(dirname "$0")" && pwd)"
while [ $# -gt 0 ]; do
  case "$1" in
    -d|--device) DEV="$2"; shift ;; -L|--cachelib) CL="$2"; shift ;;
    -c|--nvm) NVM="$2"; shift ;; -m|--dram) DRAM="$2"; shift ;;
    --sr-mb) SRMB="$2"; shift ;; --clean-sr) CLEANSR="$2"; shift ;; --bufs) BUFS="$2"; shift ;;
    --clean-threads) CTHR="$2"; shift ;; --run) RUN=1 ;; --yes) YES=1 ;;
    -h|--help) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1"; exit 2 ;;
  esac; shift
done
[ -n "$DEV" ] || { echo "-d DEVICE is required (-h)"; exit 2; }
P=0; F=0; W=0
pass() { P=$((P+1)); echo "  PASS  $*"; }; fail() { F=$((F+1)); echo "  FAIL  $*"; }
warn() { W=$((W+1)); echo "  WARN  $*"; }; info() { echo "  info  $*"; }
tobytes() { echo "$1" | awk '{s=$1;m=1
  if (match(s,/[KMGT]iB$/)) {u=substr(s,RSTART,1); s=substr(s,1,RSTART-1); m=2^(10*index("KMGT",u))}
  else if (match(s,/[KMGT]B?$/)) {u=substr(s,RSTART,1); s=substr(s,1,RSTART-1); m=10^(3*index("KMGT",u))}
  if (s !~ /^[0-9.]+$/) {print "x"; exit}; printf "%.0f\n", s*m}'; }
hum() { awk -v b="$1" 'BEGIN{ split("B KiB MiB GiB TiB",u," "); i=1; while (b>=1024 && i<5) { b/=1024; i++ } printf "%.1f%s", b, u[i] }'; }

echo "== 1. machine"
[ "$(id -u)" = 0 ] && pass "running as root" || fail "not root (FDP admin commands and the device need sudo)"
K=$(uname -r); KM=${K%%.*}; Kn=${K#*.}; Kn=${Kn%%.*}
{ [ "$KM" -gt 5 ] || { [ "$KM" = 5 ] && [ "$Kn" -ge 19 ]; }; } && pass "kernel $K (io_uring NVMe passthrough needs >= 5.19)" || fail "kernel $K is older than 5.19: --fdp on cannot work"
for t in python3 lsblk blockdev awk; do command -v $t >/dev/null && pass "$t found" || fail "$t missing"; done
if command -v nvme >/dev/null; then pass "nvme-cli: $(nvme version 2>/dev/null | head -1)"; else fail "nvme-cli missing: needed for the Trim before each run (nvme dsm), FDP details and NAND counters"; fi
CB="$CL/build-cachelib/cachebench/cachebench"
if [ -x "$CB" ]; then
  pass "cachebench found"
  if strings "$CB" 2>/dev/null | grep -q navySuperRegionSizeMB || grep -aq navySuperRegionSizeMB "$CB"; then pass "cachebench has the SR patch"; else fail "cachebench lacks the SR patch (install.sh --existing)"; fi
  if grep -aq "Log Page 20h: NSID" "$CB"; then pass "cachebench has the FDP config fallback (NSID 0 retry + RUAMW)"
  elif grep -aq "Log Page 20h failed" "$CB"; then warn "cachebench is an older patch build (no NSID-0 / RUAMW fallback for the RU size)"
  else warn "no FDP code in cachebench (built without liburing?): --fdp on will not work"; fi
else fail "cachebench not found: $CB"; fi
MEMKB=$(awk '/MemAvailable/{print $2}' /proc/meminfo); info "free RAM $(hum $((MEMKB*1024)))"
info "ulimit -n $(ulimit -n), ulimit -l $(ulimit -l)"

echo "== 2. device $DEV"
if [ ! -b "$DEV" ]; then warn "$DEV is not a block device (file mode: no FDP / no NAND WAF)"; DSIZE=0; else
  DSIZE=$(blockdev --getsize64 "$DEV"); LBS=$(blockdev --getss "$DEV")
  pass "block device, $(hum "$DSIZE"), LBA $LBS B"
  lsblk -nro MOUNTPOINT "$DEV" 2>/dev/null | grep -q . && fail "$DEV or a partition is mounted" || pass "not mounted"
  lsblk -nro TYPE,NAME "$DEV" | awk '$1=="part"' | grep -q . && warn "$DEV has partitions (they will be overwritten)"
  CTRL=$(readlink -f "/sys/class/block/$(basename "$DEV")/device" 2>/dev/null)
  if command -v nvme >/dev/null; then
    CDEV=/dev/$(basename "$CTRL"); [ -c "$CDEV" ] || CDEV=$(echo "$DEV" | sed 's/n[0-9]*\(p[0-9]*\)\?$//')
    info "controller $CDEV"
    ctratt=$(nvme id-ctrl "$CDEV" 2>/dev/null | awk '/^ctratt/{print $3}')
    if [ -n "$ctratt" ]; then
      [ $(( ctratt >> 19 & 1 )) = 1 ] && pass "controller supports FDP (CTRATT bit 19)" || warn "CTRATT $ctratt: FDP bit not set (not an FDP SSD, or FDP is not enabled)"
    else warn "nvme id-ctrl failed"; fi
    NS=$(basename "$DEV"); NSID=$(nvme get-ns-id "$DEV" 2>/dev/null | sed 's/.*: *//')
    endg=$(nvme id-ns "$DEV" 2>/dev/null | awk '/^endgid/{print $3}'); info "NSID ${NSID:-?}, endgid ${endg:-?}"
    # nvme fdp * needs -e (Endurance Group ID). Use the namespace's ENDGID, then 1 and 0
    # as fallbacks; print the first candidate that gives output without an error.
    cands=""; for c in "$endg" 1 0; do case "$c" in ''|*[!0-9]*) continue ;; esac; case " $cands " in *" $c "*) ;; *) cands="$cands $c" ;; esac; done
    fdp_try() { # fdp_try TITLE FILTER_LINES CMD... (use -e CAND); sets FDP_E on success
      local title="$1" n="$2"; shift 2; echo "  ---- $title ----"
      local c o
      for c in $cands; do
        o=$("$@" -e "$c" 2>&1)
        if [ $? = 0 ] && ! printf '%s' "$o" | grep -qi "invalid\|error\|fail\|not supported"; then
          echo "    (-e $c)"; printf '%s\n' "$o" | head -"$n" | sed 's/^/    /'; FDP_E="$c"; return 0
        fi
      done
      warn "$title failed for -e [$cands ]; last output: $(printf '%s' "$o" | head -2 | tr '\n' ' ')"; return 1
    }
    FDP_E=""
    fe=$(nvme get-feature "$CDEV" -f 0x1d -c "${endg:-1}" 2>&1 | tr '\n' ' ' | cut -c1-120); info "FDP feature (1Dh): $fe"
    fdp_try "nvme fdp configs (RU nominal size = RUNS)" 40 nvme fdp configs "$CDEV" -v
    echo "  ---- nvme fdp status (RUH status: RUAMW; per namespace: -n) ----"
    nvme fdp status "$DEV" -n "${NSID:-1}" 2>&1 | head -12 | sed 's/^/    /'
    fdp_try "nvme fdp stats (MBMW/MBE: device WAF source)" 8 nvme fdp stats "$CDEV"
    [ -n "$FDP_E" ] && info "usable Endurance Group ID: $FDP_E (namespace ENDGID: ${endg:-unknown})"
  fi
fi

echo "== 3. settings"
NVM_B=0
if [ "$NVM" = max ]; then NVM_B=$(( DSIZE / 1073741824 * 1073741824 )); else NVM_B=$(tobytes "$NVM"); fi
DRAM_B=$(tobytes "$DRAM"); SR_B=$((SRMB*1048576)); REG_B=$((REGMB*1048576))
[ "$NVM_B" -gt 0 ] && pass "NVM $(hum "$NVM_B") of device $(hum "$DSIZE")" || fail "NVM size is 0 (pass -c)"
[ "$DSIZE" = 0 ] || [ "$NVM_B" -le "$DSIZE" ] || fail "NVM larger than the device"
NSR=$(( NVM_B / SR_B )); NP=2   # placements the SR mode uses (>= 2)
if [ "$NSR" -ge $((NP + CLEANSR + 1)) ]; then pass "$NSR SRs of $(hum "$SR_B") (>= placements $NP + clean $CLEANSR + 1)"
else fail "only $NSR SRs: need >= $((NP + CLEANSR + 1)) (SR smaller, or NVM larger)"; fi
[ $((SR_B % REG_B)) = 0 ] && pass "SR is a multiple of the region size ($REGMB MiB)" || fail "SR not a multiple of region size"
CR=$(( CTHR > 1 ? CTHR - 1 : 1 ))
pass "clean threads $CTHR -> navyCleanRegions $CR (rule: threads <= navyCleanRegions+1, set automatically by the scripts)"
BF=$(( BUFS > 2*CR ? BUFS : 2*CR )); BUFB=$((BF*REG_B))
need=$(( DRAM_B + BUFB + 4*1073741824 ))
info "RAM need ~ DRAM $(hum "$DRAM_B") + buffers $BF x ${REGMB}MiB = $(hum "$BUFB") + ~4GiB (index/parcel) = $(hum "$need")"
[ "$need" -le $((MEMKB*1024)) ] && pass "fits in available RAM" || fail "does not fit in available RAM"

if [ "$RUN" = 1 ]; then
  echo "== 4. smoke run on the device (cachebench --fdp on, 2GB written)"
  [ -b "$DEV" ] || { fail "--run needs a block device"; }
  if [ "$YES" = 0 ]; then read -r -p "All data on $DEV will be overwritten. Type the device path: " a; [ "$a" = "$DEV" ] || { echo aborted; exit 2; }; fi
  OUT=$(mktemp -d /tmp/preflight.XXXXXX)
  "$HERE/verify_prop.sh" -d "$DEV" --fdp on -c "$(( NVM_B / 1048576 ))MiB" -m "$DRAM" -s 2GB --sr-mb "$SRMB" --clean-sr "$CLEANSR" \
      --bufs "$BUFS" --clean-threads "$CTHR" --yes -L "$CL" -o "$OUT" > "$OUT/verify_prop.txt" 2>&1
  echo "  ---- FDP lines of the cachebench start-up ----"
  grep -a "FDP:\|SuperRegion\|io_uring\|Get Log\|Identify\|RUAMW" "$OUT/out.log" | sed 's/^[A-Z][0-9]* [0-9:.]* *[0-9]* //' | cut -c1-200 | head -12 | sed 's/^/    /'
  grep -aq "RU [1-9][0-9]* bytes" "$OUT/out.log" && pass "RU size known to CacheLib: $(grep -ao 'RU [0-9]* bytes' "$OUT/out.log" | head -1)" || fail "CacheLib could not determine the RU size (see lines above)"
  grep -aq "taken from RUAMW" "$OUT/out.log" && warn "RU size came from RUAMW, not the Configurations log"
  tail -4 "$OUT/verify_prop.txt" | sed 's/^/    /'
  info "full output in $OUT"
fi
echo; echo "preflight: $P pass, $F fail, $W warn"
[ "$F" = 0 ]
