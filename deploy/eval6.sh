#!/usr/bin/env bash
. "$(cd "$(dirname "$0")" && pwd)/fdp_lib.sh" || { echo "fdp_lib.sh missing: copy the whole deploy/ directory" >&2; exit 1; }
# eval6.sh - the evaluation: several conditions per CacheLib config, one config per device,
# the devices in parallel, each run pinned to its own CPU set and memory limit.
#
#   sudo ./eval6.sh -n -c kv.json -c cdn.json -c blk.json          # DRY RUN: plan + checks only
#   sudo ./eval6.sh -n -C configs.list                             # the same from a config list
#   sudo ./eval6.sh -c kv.json -c cdn.json -c blk.json -o ./ev1    # basic -> main
#   sudo ./eval6.sh ... -o ./ev1 --phase main                      # resume: finished runs are skipped
#   sudo ./eval6.sh --kill -o ./ev1                                # stop a running experiment (another terminal)
#
# phases
#   basic  the server itself (fio per device and all at once, trace read speed, system
#          settings); skipped when already measured (--basic-dir has "done")
#   main   one queue, condition by condition: base of every config first, then norein, sr, ...; the configs in the
#          order of --order: size = trace bytes, the largest first (default; e.g. 3 CDN configs one per SSD), list
#          A free device takes the next run at once (no waves: the devices never wait for each other):
#          a run of a config pinned to it, or of a config not pinned yet, which is then pinned to it.
#          Every condition of a config runs on the SSD of its first run. Memory limit per run:
#          (RAM - reserve) / devices, or --mem-max; the peak RSS of every run is printed and kept (mon.csv)
#   calib  (only with --phase calib) the old short calibration runs and budget.json; main does not need them
# degraded run: a device that does not answer at the start, whose Trim / fio fails, or whose run fails with an
# I/O error and then does not answer, is dropped (degraded.txt); its configs move to the other devices.
# Resume: the same command; finished runs are kept (a run finished with other settings is moved to DIR.stale-HASH
# and run again). Before every run its device gets an NVMe Trim (nvme dsm, not blkdiscard), the page cache of
# its trace files is dropped, and the script waits --settle seconds.
#
# conditions (all with FDP on, the same buffer count / parcels / DRAM / threads; the Region is the config's, only the SR
# conditions take the divisor of the RU nearest to it; NVM eviction is Region-unit LRU
# in every condition but orig: the config's FIFO / segmented FIFO is replaced, so only the unit differs):
#  main (6 + the drift check; the default):
#   base        the config, LRU                          norein      base, reinsertion off
#   sr          base + SR-unit eviction (SR = RU)        sr_norein   sr, reinsertion off
#   prop        base + proposed method, Region LRU       prop_nocap  prop without capacity allocation
#   base_end    base again, after the others: base_end - base = the order (SSD wear / temperature /
#               state) + run-to-run noise; summary prints it next to the condition effects
#  extra (--extra; before the SR conditions, each only for the configs where it differs from base):
#   orig        the config's own FIFO / segmented FIFO      configs with navySegmentedFifoSegmentRatio
#               orig -> base = LRU instead of FIFO
#   base_cr16   base with 16 clean Regions, 32 buffers      configs with reinsertion
#               base drops an object it should reinsert when no Region is free (navy_bc_reinsertion_errors); the SR
#               mode waits instead. base -> base_cr16 = that, base_cr16 -> sr / prop = the rest
#   base_nobh   base without BigHash                        KV configs with BigHash
#               base -> base_nobh = dropping BigHash, base_nobh -> sr / prop = the method (no BigHash either)
#
# options of this script                       (defaults)
#   -c FILE            a cachebench config (repeat; 3 devices -> batches of 3)
#   -C LIST            a config list (bash; see eval6.configs.example):
#                        CONFIG_DIR=/data/configs        (default: the directory of LIST)
#                        COMPANIES=("1|Meta" "0|Twitter")  TYPES=("1|KV" "1|CDN" "0|Storage")
#                        CONFIGS=("1|Meta|KV|meta/kv.json" "0|Meta|CDN|meta/cdn.json")
#                      an entry runs when it, its company and its type are on (1); its configs
#                      come first, then -c; a COMPANY / TYPE missing from COMPANIES / TYPES is a typo (FAIL)
#   -d "DEV DEV DEV"   devices                    (/dev/nvme0n1 /dev/nvme1n1 /dev/nvme2n1)
#                      /dev/disk/by-id/nvme-MODEL_SERIAL works (stable over reboots). On resume an SSD is known
#                      by its serial number: if a reboot renamed it, the records (dev files) are rewritten
#   -L DIR             CacheLib checkout          ($HOME/cachelib-ru)
#   -o DIR             output (use the same DIR to resume)   (./eval6-DATE)
#   --phase LIST       basic,calib,main or all    (all = basic,main)
#   -n, --dry-run      plan, write configs, print commands; nothing touches a device
#   --yes              do not ask before writing the devices
#   --isolation M      systemd (cgroup: CPUs + memory) | taskset (CPUs only) | none   (systemd if usable)
#   --exclusive-cpus   while the runs go, every other process of the machine (services, logins, this script) stays on the
#                      reserved CPUs (--reserve-cores; needs systemd). Undone at the end, on errors and by --kill;
#                      after a SIGKILL by --kill or the next start (a reboot clears it too)
#   --settle SEC       wait after the Trim        (10)
#   --basic-dir DIR    results of the basic phase (./eval6-basic-HOST); --redo-basic measures again
#   --fio-seconds N / --fio-size SIZE             (60 / 64G)
#   --interval SEC     sampling of RSS / CPU / device / system and iostat (10)
#   --mpstat-interval SEC  per-CPU mpstat (60; the CPU use of every CPU set is in sys.csv every --interval)
#   --kill             stop the experiment running on -o OUT: eval6.sh, its cachebench (scopes), monitors;
#                      the stopped runs are not done, the same command resumes them
# Files made under sudo go back to the user who ran sudo when the script ends (also on errors / --kill);
# ops.log and the iostat / mpstat logs of a finished run are gzipped.
#   --log-cap SIZE     a run whose logs grow past this is stopped (30GiB)
#   --exit-grace SEC   watchdog: a run still alive SEC after its FINAL statistics is stuck at exit: its thread stacks go
#                      to hang_bt.txt, it is stopped and marked hung_at_exit; the data is complete, so it counts (WARN) (600)
#   --stall SEC        watchdog: bytes.log, ops.log and the device writes all still for SEC: stuck while running;
#                      stacks to hang_bt.txt, stopped, FAIL (measured again on resume). Raise it for a trace that loads
#                      long before the first op (2400)
#   --min-free SIZE    every run stops when the output disk has less free (20GiB)
#   --mem-max SIZE     memory limit of every run in main ((RAM - reserve) / devices)
#   --mem-margin X     calib only: limit of a config = its largest calibration peak RSS x X + 2GiB (1.2)
#   --min-devices N    stop when fewer devices are left (1)
# options passed to the planner (eval6.py plan)
#   --warmup 1TiB --stop 15TiB --progress-bytes 50GiB --progress-ops 1000000 --progress-sec 600
#   --max-hours H (0 = none)  --conds LIST (the main ones)  --calib-conds LIST|all (base,prop)
#   --ruh-update yes|no (yes: the conditions that need RU Updates (sr, sr_norein, prop, prop_nocap) run after all the
#                     others; with --fdp on an SSD starts them only when its other runs are done.
#                     no: they are left out, no RU Update is ever sent)
#   --extra auto|none|LIST (auto: orig,base_cr16,base_nobh where they apply; none when --conds is given. A LIST is
#                     filtered in the same way)
#   --calib-bytes SIZE|auto (auto = 1.25 x NVM: 300GiB for 240GiB; at least 64GiB, at most warmup)  --fdp on|off|sim (on)
#   --bufs N (16; 0 = the config's, else 30)  --parcel-mb N (config's; lowered when the batch does not fit)
#   --kv auto|yes|no (auto: generator replay/binary-replay = KV; yes / no: force; for a KV config BigHash is off
#                     in base_nobh, sr, sr_norein, prop and prop_nocap; base and norein keep the config's)
#   --sr-mb N (1024; the RU size replaces it with --fdp on)  --clean-sr N (4)
#   --ru-mb N (RU size for the Region of the SR conditions, the others use the config's; default: nvme fdp configs, else --sr-mb)
#   --order size|list (size: the configs with the most trace bytes first; list: as given)
#   --clean-regions N (4: navyCleanRegions of the config if it is not above N, else N; raised to --clean-threads - 1)
#   --clean-threads N (4: navyCleanRegionThreads in every condition, whatever the config says)
#   --byte-axis user|device (user: --warmup / --stop / --progress-bytes count the logical bytes of user inserts,
#                     reinsertions not included, so every condition does the same user work; device: device bytes)
#   --otsu S --cap-policy S --cap-params S --reinsert S  (as verify_prop.sh)
#   --reinsert-placement ii_per_hint|ii|pi (ii_per_hint: prop writes the kept objects of class c to c's own
#                     reinsertion placement: new inserts never wait for them, and the capacity allocation counts that
#                     placement as class c's; ii: one shared reinsertion placement (classes mixed, outside the
#                     capacity allocation); pi: into the same class, new inserts wait for the rewrites)
#   --reserve-cores N (1)  --cpusets "A;B;C"  --mem-reserve SIZE (auto: RAM / 8, at most 16GiB)
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; PY=python3
export PYTHONDONTWRITEBYTECODE=1          # no root-owned __pycache__ next to the scripts
CL="$HOME/cachelib-ru"; DEVS="/dev/nvme0n1 /dev/nvme1n1 /dev/nvme2n1"; OUT=""; PHASES=all; DRY=0; YES=0
ISO=auto; EXCL=0; SETTLE=10; BASIC="./eval6-basic-$(hostname -s 2>/dev/null || echo host)"; REDO=0; FIOSEC=60; FIOSIZE=64G
INTERVAL=10; MPINT=60; KILL=0; LOGCAP=30GiB; MINFREE=20GiB; EXITGRACE=600; STALL=2400; MEMMAX=""; MARGIN=1.2; MINDEV=1; FDP=on; PYA=()
die() { echo "ERROR: $*" >&2; exit 2; }
need() { [ $# -ge 2 ] || die "$1 needs a value"; }
while [ $# -gt 0 ]; do
  case "$1" in
    -c|--config) need "$@"; PYA+=(-c "$2"); shift ;;
    -C|--config-list) need "$@"; PYA+=(--list "$2"); shift ;;
    -d|--devices) need "$@"; DEVS="$2"; shift ;;
    -L|--cachelib) need "$@"; CL="$2"; shift ;;
    -o|--out) need "$@"; OUT="$2"; shift ;;
    --phase) need "$@"; PHASES="$2"; shift ;;
    -n|--dry-run) DRY=1 ;;
    --yes) YES=1 ;;
    --isolation) need "$@"; ISO="$2"; shift ;;
    --exclusive-cpus) EXCL=1 ;;
    --settle) need "$@"; SETTLE="$2"; shift ;;
    --basic-dir) need "$@"; BASIC="$2"; shift ;;
    --redo-basic) REDO=1 ;;
    --fio-seconds) need "$@"; FIOSEC="$2"; shift ;;
    --fio-size) need "$@"; FIOSIZE="$2"; shift ;;
    --interval) need "$@"; INTERVAL="$2"; shift ;;
    --mpstat-interval) need "$@"; MPINT="$2"; shift ;;
    --kill) KILL=1 ;;
    --log-cap) need "$@"; LOGCAP="$2"; shift ;;
    --min-free) need "$@"; MINFREE="$2"; shift ;;
    --exit-grace) need "$@"; EXITGRACE="$2"; shift ;;
    --stall) need "$@"; STALL="$2"; shift ;;
    --mem-max) need "$@"; MEMMAX="$2"; shift ;;
    --mem-margin) need "$@"; MARGIN="$2"; shift ;;
    --min-devices) need "$@"; MINDEV="$2"; shift ;;
    --fdp) need "$@"; FDP="$2"; PYA+=(--fdp "$2"); shift ;;
    --warmup|--stop|--progress-bytes|--progress-ops|--progress-sec|--max-hours|--conds|--ruh-update|--extra|--calib-conds|--calib-bytes|\
    --order|--bufs|--parcel-mb|--kv|--sr-mb|--clean-sr|--ru-mb|--clean-regions|--clean-threads|--byte-axis|--otsu|--cap-policy|--cap-params|--reinsert|--reinsert-placement|\
    --reserve-cores|--cpusets|--mem-reserve) need "$@"; PYA+=("$1" "$2"); shift ;;
    -h|--help) awk 'NR>2 && /^#/{print; next} NR>2{exit}' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1 (-h)" ;;
  esac
  shift
done
[ "$PHASES" = all ] && PHASES=basic,main
has() { case ",$PHASES," in *",$1,"*) true ;; *) false ;; esac; }
command -v $PY >/dev/null || die "python3 is required"
bytes() { $PY -c 'import sys; sys.path.insert(0, sys.argv[1]); import eval6; print(eval6.tob(sys.argv[2]))' "$HERE" "$1"; }
LOGCAP_B=$(bytes "$LOGCAP") && MINFREE_B=$(bytes "$MINFREE") || exit 2
[ -n "$MEMMAX" ] && { MEMMAX=$(bytes "$MEMMAX") || exit 2; }
[ "$DRY" = 1 ] || [ "$(id -u)" = 0 ] || die "run as root (Trim, FDP, cgroups); -n for a dry run"
# --exclusive-cpus: the top-level units (system.slice, user.slice, init.scope, ...) get AllowedCPUs = reserved CPUs, the
# runs go to eval6.slice. EXF keeps the pid of the script and the values to put back.
EXF=/run/eval6-exclusive
excl_owner() { local p; p=$(head -1 "$EXF" 2>/dev/null); [ -n "$p" ] && tr '\0' ' ' 2>/dev/null < "/proc/$p/cmdline" | grep -q "eval6.sh" && echo "$p"; }
excl_off() {
  [ -f "$EXF" ] || return 0
  local u v rc=0
  while IFS='|' read -r u v; do
    systemctl set-property --runtime "$u" AllowedCPUs="$v" || { rc=1; echo "  WARN  could not put back AllowedCPUs of $u: systemctl set-property --runtime $u AllowedCPUs=$v"; }
  done < <(sed 1d "$EXF")
  [ $rc = 0 ] && rm -f "$EXF" && echo "   exclusive CPUs: off, the other processes may use every CPU again"
}
excl_on() { # also after a replan (the reserved CPUs may change)
  [ "$EXCL" = 1 ] || return 0
  local c u
  if [ "$DRY" = 1 ]; then echo "   exclusive CPUs: every other process -> CPUs $RES; the runs in eval6.slice"; return 0; fi
  if [ ! -f "$EXF" ]; then
    { echo $$; for c in /sys/fs/cgroup/*.slice /sys/fs/cgroup/*.scope; do u=${c##*/}
        [ -d "$c" ] && [ "$u" != eval6.slice ] && echo "$u|$(systemctl show -p AllowedCPUs --value "$u")"; done; } > "$EXF.new" && mv "$EXF.new" "$EXF"
  fi
  while IFS='|' read -r u _; do
    systemctl set-property --runtime "$u" AllowedCPUs="$RES" || die "cannot confine $u to CPUs $RES"
    $PY -c 'import sys; sys.path.insert(0, sys.argv[1]); import eval6; sys.exit(not set(eval6.cpulist(open(sys.argv[2]).read().strip())) <= set(eval6.cpulist(sys.argv[3])))' \
      "$HERE" "/sys/fs/cgroup/$u/cpuset.cpus.effective" "$RES" || die "$u still runs outside CPUs $RES"
  done < <(sed 1d "$EXF")
  echo "   exclusive CPUs: $(sed 1d "$EXF" | cut -d'|' -f1 | tr '\n' ' ')-> CPUs $RES"
}
OWN=()   # directories whose root-owned files go back to the sudo user at exit
topnew() { local t; t=$(readlink -m "$1"); while [ ! -e "$t" ] && [ ! -e "$(dirname "$t")" ]; do t=$(dirname "$t"); done; echo "$t"; }
giveback() { # EXIT: undo --exclusive-cpus; drop our pid file; files made under sudo -> the user who ran sudo (root-owned ones only)
  [ "$(head -1 "$EXF" 2>/dev/null)" = "$$" ] && excl_off
  [ "$DRY" = 0 ] && [ -n "${REAL:-}" ] && [ "$(head -1 "$REAL/eval6.pid" 2>/dev/null)" = "$$" ] && rm -f "$REAL/eval6.pid"
  [ -n "${SUDO_UID:-}" ] && [ "$(id -u)" = 0 ] || return 0
  local p; for p in "${OWN[@]}"; do [ -e "$p" ] && find "$p" -xdev -uid 0 -exec chown -h "$SUDO_UID:${SUDO_GID:-$SUDO_UID}" {} +; done
}
trap giveback EXIT
if [ "$KILL" = 1 ]; then   # stop the experiment of -o OUT (run from another terminal)
  [ -n "$OUT" ] && [ -d "$OUT" ] || die "--kill needs -o OUT of the running experiment"
  [ "$(id -u)" = 0 ] || die "--kill needs root (sudo)"
  REAL=$(readlink -f "$OUT"); EID=$(printf '%s' "$REAL" | sha1sum | cut -c1-8); DRY=1   # DRY: giveback keeps its pid file
  p=$(head -1 "$REAL/eval6.pid" 2>/dev/null); bd=$(sed -n 2p "$REAL/eval6.pid" 2>/dev/null)
  if [ -n "$p" ] && tr '\0' ' ' 2>/dev/null < "/proc/$p/cmdline" | grep -q "eval6.sh"; then
    echo "stopping eval6.sh (pid $p) and what it started"
    kill -TERM "$p"; pkill -TERM -P "$p"           # the script first (its trap stops the runs), then its children (fio, sleep, ...)
    for i in $(seq 1 120); do kill -0 "$p" 2>/dev/null || break; sleep 1; done
    kill -0 "$p" 2>/dev/null && { echo "eval6.sh did not stop in 120 s: SIGKILL"; kill -KILL "$p"; }
  else
    echo "no eval6.sh is running for $REAL"
  fi
  # left over when the script was gone: the scopes of this experiment, cachebench of its unfinished runs
  systemctl stop "eval6-$EID-*.scope" 2>/dev/null
  find "$REAL" -path "$REAL/dry-run" -prune -o -name pid -print | while read -r f; do
    d=$(dirname "$f"); q=$(cat "$f"); [ -f "$d/rc" ] && continue
    if tr '\0' ' ' 2>/dev/null < "/proc/$q/cmdline" | grep -qF "$d/config.json"; then
      echo "stopping cachebench $q (${d#$REAL/})"; kill -TERM "$q"; echo "stopped by --kill ($(date '+%F %T'))" > "$d/killed"
    fi
  done
  [ -n "$(excl_owner)" ] || excl_off
  echo "$(date '+%F %T') stopped by --kill" >> "$REAL/stopped.txt"
  OWN=("$REAL"); [ -n "$bd" ] && OWN+=("$bd")
  echo "stopped; the unfinished runs are not done: run the same command again to resume"; exit 0
fi
if [ "$DRY" = 0 ] && [ -f "$EXF" ]; then   # left by a script that was SIGKILLed, or another experiment
  p=$(excl_owner); [ -z "$p" ] || die "another eval6.sh (pid $p) holds the CPUs with --exclusive-cpus"
  excl_off
fi
[ -n "$OUT" ] || OUT="./eval6-$(date +%Y%m%d-%H%M%S)"
OWN+=("$(topnew "$OUT")" "$(topnew "$BASIC")")
mkdir -p "$OUT" && OUT=$(readlink -f "$OUT") || die "cannot create $OUT"
REAL=$OUT                 # the experiment; a dry run of an existing one writes to REAL/dry-run and only reads REAL
EID=$(printf '%s' "$REAL" | sha1sum | cut -c1-8)   # names the systemd scopes of this experiment (--kill)
if [ "$DRY" = 0 ]; then   # one script per experiment; --kill finds it by its pid file
  exec 9>"$REAL/.eval6.lock"
  flock -n 9 || die "another eval6.sh runs on $REAL (pid $(head -1 "$REAL/eval6.pid" 2>/dev/null)); to stop it: sudo $0 --kill -o $REAL"
  printf '%s\n%s\n' "$$" "$(readlink -m "$BASIC")" > "$REAL/eval6.pid"
fi
if [ "$DRY" = 1 ] && [ -f "$REAL/plan.json" ]; then
  OUT=$REAL/dry-run; rm -rf "$OUT"; mkdir -p "$OUT"
  echo "note: $REAL holds an experiment: this dry run writes to $OUT and leaves the rest of $REAL as it is"
fi
read -r -a DEVA <<< "$DEVS"
for i in "${!DEVA[@]}"; do   # /dev/disk/by-id/... -> /dev/nvmeXnY (CacheLib's FDP takes no other form)
  [ -L "${DEVA[$i]}" ] && DEVA[$i]=$(readlink -f "${DEVA[$i]}"); done

# ---------------------------------------------------------------- degraded devices
REPLAN=0; FAILED=(); declare -A PIN=()   # PIN[config] = the device its conditions run on (main)
dev_ok() { # does the device answer? (NVMe controller + one direct read; a file device: its directory)
  local d=$1
  if [ -b "$d" ]; then
    case "$(basename "$d")" in nvme*) command -v nvme >/dev/null && { nvme id-ctrl "$d" >/dev/null 2>&1 || return 1; } ;; esac
    timeout 30 dd if="$d" of=/dev/null bs=4k count=1 iflag=direct 2>/dev/null
  else [ -e "$d" ] || [ -d "$(dirname "$d")" ]; fi
}
is_alive() { local x; for x in "${DEVA[@]}"; do [ "$x" = "$1" ] && return 0; done; return 1; }
mark_dead() { # mark_dead DEV REASON: drop the device; the plan is made again for the others
  local d=$1 x n=()
  is_alive "$d" || return 0
  for x in "${DEVA[@]}"; do [ "$x" = "$d" ] || n+=("$x"); done; DEVA=("${n[@]}"); REPLAN=1
  echo "  DEGRADE  $d dropped ($2); ${#DEVA[@]} device(s) left: ${DEVA[*]}"
  for x in "${!PIN[@]}"; do [ "${PIN[$x]}" = "$d" ] && { unset "PIN[$x]"; echo "  note: $x moves to another SSD (its finished runs stay)"; }; done
  [ "$DRY" = 1 ] || echo "$(date '+%F %T')	$d	$2" >> "$REAL/degraded.txt"
}
if [ "$DRY" = 0 ]; then   # a device that does not answer now is left out (it may be used again at the next start)
  for d in "${DEVA[@]}"; do dev_ok "$d" || mark_dead "$d" "does not answer at the start"; done
  [ ${#DEVA[@]} -ge "$MINDEV" ] || die "only ${#DEVA[@]} device(s) answer (--min-devices $MINDEV)"
  REPLAN=0
fi

# ---------------------------------------------------------------- plan (+ safety checks)
pj() { $PY -c 'import json,sys; P=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$PJF" "$1"; }
do_plan() {
  echo "== plan  ($OUT)"
  $PY "$HERE/eval6.py" plan --devices "${DEVA[@]}" -o "$OUT" --prev "$REAL" -L "$CL" $( [ "$DRY" = 1 ] && echo --dry-run ) $(has calib && echo --calib) "${PYA[@]}"
  PLAN_RC=$?
  [ "$PLAN_RC" -le 1 ] || exit "$PLAN_RC"
  PJF="$OUT/plan.json"; [ -f "$OUT/plan.failed.json" ] && PJF="$OUT/plan.failed.json"   # FAIL: the planner left plan.json alone
  RES=$(pj 'P["reserved"]'); SETS=$(pj '";".join("s%d=%s" % (i, s) for i, s in enumerate(P["sets"]))')
  ROOM=$(pj 'P["memtotal"] - P["mem_reserve"]'); ND=${#DEVA[@]}; PLAN_F=$(pj 'len(P["errors"])')
  [ -n "$RES" ] || RES=$(cat /sys/devices/system/cpu/online)   # no reserved core: the monitors float
}
replan() {
  REPLAN=0
  [ ${#DEVA[@]} -ge "$MINDEV" ] || die "only ${#DEVA[@]} device(s) left (--min-devices $MINDEV): see degraded.txt; fix them and run the same command again to resume"
  echo "== degraded: going on with ${DEVA[*]}"; do_plan
  [ "$PLAN_RC" = 0 ] || die "the plan for the remaining devices failed (see above)"
  [ ! -f "$EXF" ] || excl_on
}
do_plan
CB="$CL/build-cachelib/cachebench/cachebench"

echo "== machine checks"
F=0; W=0
ok() { echo "  ok    $*"; }; warn() { W=$((W+1)); echo "  WARN  $*"; }; bad() { F=$((F+1)); echo "  FAIL  $*"; }
[ -x "$CB" ] && ok "cachebench $CB" || bad "cachebench not found: $CB (-L)"
[ -x "$CB" ] && { grep -aq navySuperRegionSizeMB "$CB" && grep -aq "proposed config expanded" "$CB" && ok "cachebench has the ruogc + proposed-config patches" || bad "cachebench lacks the patches (install.sh --existing)"; }
# older builds send a RU Update to every handle at each start with FDP on, in every condition
[ -x "$CB" ] && [ "$FDP" = on ] && { grep -aq "RUH Update: {}" "$CB" && ok "cachebench sends RU Updates only in the SR conditions" || bad "this cachebench sends RU Updates at every start, base included: update and rebuild it (install.sh --existing)"; }
command -v nvme >/dev/null && ok "nvme-cli $(nvme version 2>/dev/null | head -1 | awk '{print $3}')" || { [ "$FDP" = on ] && bad "nvme-cli missing (Trim, FDP)" || warn "nvme-cli missing"; }
if [ "$ISO" = auto ]; then
  if command -v systemd-run >/dev/null && [ "$(ps -p 1 -o comm= 2>/dev/null)" = systemd ] && grep -qw cpuset /sys/fs/cgroup/cgroup.controllers 2>/dev/null \
     && grep -qw memory /sys/fs/cgroup/cgroup.controllers 2>/dev/null; then ISO=systemd; else ISO=taskset; fi
fi
case "$ISO" in
  systemd) ok "isolation: systemd scopes on cgroup v2 (AllowedCPUs, MemoryMax, MemorySwapMax=0, TasksMax=infinity); $(systemd-run --version | head -1)" ;;
  taskset) warn "isolation: taskset only (CPU sets, no memory limit: one run that grows can push the others into reclaim)" ;;
  none) warn "isolation: none (runs share all CPUs and memory)" ;;
  *) die "--isolation systemd|taskset|none" ;;
esac
if [ "$EXCL" = 1 ]; then
  if [ "$ISO" != systemd ]; then bad "--exclusive-cpus needs --isolation systemd"
  elif [ -z "$(pj 'P["reserved"]')" ]; then bad "--exclusive-cpus: no CPU is reserved for the other processes (--reserve-cores 1 or more; --cpusets must leave some)"
  else ok "exclusive CPUs: every other process stays on CPUs $RES during the runs"; fi
  x=$(for c in /sys/fs/cgroup/*/; do u=$(basename "$c"); case "$u" in *.slice|*.scope|*.mount) ;; *) grep -qs 'populated 1' "$c/cgroup.events" && echo "$u" ;; esac; done | tr '\n' ' ')
  [ -z "$x" ] || warn "cgroups outside systemd keep every CPU: $x(e.g. containers with the cgroupfs driver)"
fi
for t in iostat mpstat fio; do command -v $t >/dev/null && ok "$t found" || warn "$t missing (sysstat / fio): $( [ $t = fio ] && echo 'the device baseline is skipped' || echo 'its log is skipped; eval6.py samples /proc anyway')"; done
sw=$(awk 'NR>1' /proc/swaps | wc -l); [ "$sw" = 0 ] && ok "no swap" || warn "swap is on ($sw areas): the scopes get MemorySwapMax=0, other processes may still swap"
gov=$(cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor 2>/dev/null | sort | uniq -c | tr -s ' ' | tr '\n' ';')
[ -z "$gov" ] && ok "CPU governor: not exposed" || { case "$gov" in *powersave*|*ondemand*|*schedutil*) warn "CPU governor: $gov (performance keeps the clock fixed between runs)" ;; *) ok "CPU governor: $gov" ;; esac; }
ok "THP $(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null), vm.max_map_count $(sysctl -n vm.max_map_count 2>/dev/null), kernel.pid_max $(sysctl -n kernel.pid_max 2>/dev/null), ulimit -n $(ulimit -n), -s $(ulimit -s)KB, -u $(ulimit -u)"
for d in "${DEVA[@]}"; do
  [ -b "$d" ] || continue
  if command -v nvme >/dev/null && [ "$FDP" = on ]; then
    ctr=$(nvme id-ctrl "$d" 2>/dev/null | awk '/^ctratt/{print $3}')
    [ -n "$ctr" ] && { [ $(( ctr >> 19 & 1 )) = 1 ] && ok "$d: controller supports FDP" || bad "$d: no FDP (CTRATT $ctr)"; } || warn "$d: nvme id-ctrl failed"
    eg=$(nvme id-ns "$d" 2>/dev/null | awk '/^endgid/{print $3}')
    nvme fdp configs "$d" -e "${eg:-1}" 2>/dev/null | grep -i "runs\|nruh\|nrg\|fdp attributes" | head -4 | sed "s|^|  info  $d |"
  fi
  tmp=$(nvme smart-log "$d" 2>/dev/null | grep -i "^temperature\|percentage_used\|data_units_written" | tr -s ' ' | tr '\n' ';')
  [ -n "$tmp" ] && echo "  info  $d smart: $tmp"
done
if [ "$PLAN_RC" != 0 ] || [ "$F" -gt 0 ]; then
  [ "$DRY" = 1 ] && echo "  (dry run: a real run would stop here: $((PLAN_F + F)) FAIL)" || die "fix the FAIL lines first"
fi
# resume: a finished run must have been made with the same settings
while IFS=$'\t' read -r ph wv d dev cpus cfg cond h; do
  [ "$DRY" = 1 ] && continue          # the planner reported it (FAIL)
  [ -f "$d/done" ] && [ "$([ -f "$d/exclusive_cpus" ] && echo 1 || echo 0)" != "$EXCL" ] && warn "${d#$OUT/} was measured $( [ "$EXCL" = 1 ] && echo without || echo with) --exclusive-cpus: not the same CPU conditions"
  [ -f "$d/done" ] && [ "$(cat "$d/done")" != "$h" ] && die "$d holds results of other settings (done $(cat "$d/done") != $h): use a new -o"
done < "$OUT/runs.tsv"

if [ "$DRY" = 0 ] && [ "$YES" = 0 ] && { has basic || has calib || has main; }; then
  echo; echo "All data on these devices will be destroyed:"
  for d in "${DEVA[@]}"; do echo "   $d  $(cat /sys/class/block/$(basename "$(readlink -f "$d")")/device/serial 2>/dev/null)"; done
  [ "$FDP" = on ] && cut -f7 "$OUT/runs.tsv" | grep -qx 'sr\|sr_norein\|prop\|prop_nocap' && echo "The SR conditions send RU Updates to these devices, after the other conditions (--ruh-update no: never)."
  read -r -p "Type yes to continue: " ans; [ "$ans" = yes ] || die aborted
fi

# ---------------------------------------------------------------- helpers
PIDS=(); BG=(); RUNNING=()
cleanup() { # Ctrl-C or --kill: stop only what this script started
  trap '' INT TERM
  local d p
  for d in "${RUNNING[@]}"; do [ -f "$d/rc" ] || echo "stopped by the user ($(date '+%F %T'))" > "$d/killed"; done
  for p in "${PIDS[@]}" "${BG[@]}"; do kill "$p" 2>/dev/null; done
  [ "$ISO" = systemd ] && systemctl stop "eval6-$EID-*.scope" 2>/dev/null    # waits until the runs are gone
  [ "$DRY" = 1 ] || echo "$(date '+%F %T') stopped by a signal; unfinished: ${RUNNING[*]#$REAL/}" >> "$REAL/stopped.txt"
  echo; echo "interrupted: started processes were stopped; run the same command again to resume"; exit 130
}
trap cleanup INT TERM
trim_settle() { # trim_settle DEV...
  local d
  for d in "$@"; do
    if [ -b "$d" ]; then
      if [ "$DRY" = 1 ]; then echo "   trim  $d (nvme dsm --ad, whole namespace)"; else nvme_trim "$d" || mark_dead "$d" "trim failed"; fi
    fi
  done
  # every condition starts with a cold page cache (else only the first wave reads its trace from disk)
  if [ "$DRY" = 1 ]; then echo "   drop the page cache; sleep $SETTLE"; else sync; echo 1 > /proc/sys/vm/drop_caches; sleep "$SETTLE"; fi
}
devstate() { [ -b "$1" ] && command -v nvme >/dev/null && { date +%s; nvme smart-log "$1" 2>&1; } > "$2"; }
launch() { # launch DIR CPUS MEMBYTES UNIT
  local d=$1 cpus=$2 mem=$3 u=$4 sl=""
  rm -f "$d/exclusive_cpus"; [ "$EXCL" = 1 ] && { sl=--slice=eval6.slice; echo "others on $RES" > "$d/exclusive_cpus"; }
  case "$ISO" in
    systemd) ( exec systemd-run --scope --quiet --collect $sl --unit="$u" -p AllowedCPUs="$cpus" -p TasksMax=infinity \
                 ${mem:+-p MemoryMax=$mem -p MemorySwapMax=0} bash "$d/cmd.sh" ) > "$d/out.log" 2>&1 & ;;
    taskset) ( exec taskset -c "$cpus" bash "$d/cmd.sh" ) > "$d/out.log" 2>&1 & ;;
    none)    ( exec bash "$d/cmd.sh" ) > "$d/out.log" 2>&1 & ;;
  esac
  echo $! > "$d/pid"; PIDS+=($!)
}
check_run() { # check_run DIR COND RC -> one line
  local d=$1 c=$2 rc=$3 s="" r=PASS
  if [ -f "$d/hung_at_exit" ] && grep -aq '\[byte:FINAL\]' "$d/bytes.log" 2>/dev/null; then
    r=WARN; s="$s HUNG-AT-EXIT(stopped by the watchdog, rc=$rc; data complete; stacks in hang_bt.txt)"
  else [ "$rc" = 0 ] || { r=FAIL; s="$s rc=$rc"; }; fi
  [ -f "$d/killed" ] && { r=FAIL; s="$s killed($(cat "$d/killed"))"; }
  oom=$(tail -1 "$d/mon.csv" 2>/dev/null | cut -d, -f8); [ "${oom:-0}" -gt 0 ] 2>/dev/null && { r=FAIL; s="$s OOM-killed"; }
  [ "$rc" = 137 ] && [ ! -f "$d/killed" ] && [ "${oom:-0}" = 0 ] && s="$s (SIGKILL: out of memory? see dmesg; --mem-max / --mem-reserve, or fewer devices)"
  grep -aq '\[byte:WARMUP\]' "$d/bytes.log" 2>/dev/null && s="$s warmup" || { [ "$r" = PASS ] && r=WARN; s="$s no-WARMUP"; }
  grep -aq '\[byte:STOP\]' "$d/bytes.log" 2>/dev/null && s="$s stop" || s="$s trace-ended-before-stop"
  wb=$(grep -a -m1 '\[byte:WARMUP\]' "$d/bytes.log" 2>/dev/null | grep -o 'byte=[0-9]*'); sb=$(grep -a -m1 '\[byte:STOP\]' "$d/bytes.log" 2>/dev/null | grep -o 'byte=[0-9]*')
  [ -n "$wb" ] && [ "$wb" = "$sb" ] && { [ "$r" = PASS ] && r=WARN; s="$s WARMUP=STOP(nothing-measured-after-warmup)"; }
  if [ "$FDP" = on ]; then grep -aq 'io_engine io_uring FDP enabled' "$d/out.log" && s="$s fdp" || { r=FAIL; s="$s FDP-NOT-ACTIVE"; }; fi
  case "$c" in sr*|prop*) grep -aq 'SuperRegion mode' "$d/out.log" && s="$s sr" || { r=FAIL; s="$s SR-NOT-ON"; } ;;
               *) grep -aq 'SuperRegion mode' "$d/out.log" && { r=FAIL; s="$s SR-ON-IN-REGION-MODE"; }
                  [ "$FDP" = on ] && { grep -aq 'RUH Update: off' "$d/out.log" && s="$s no-ruh-update" || { r=FAIL; s="$s RUH-UPDATE-NOT-OFF"; }; } ;; esac
  case "$c" in prop) grep -aq "capacity policy 'ghost_gradient' installed" "$d/out.log" && s="$s cap" || { r=FAIL; s="$s CAP-NOT-ON"; } ;; esac
  if [ -b "$(cat "$d/dev" 2>/dev/null)" ]; then   # device WAF needs NAND bytes (FDP statistics MBMW or the vendor log)
    n=$(grep -a 'NVM bytes written (nand)' "$d/bytes.log" 2>/dev/null | tail -1 | grep -o '[0-9.]* GB' | tr -d ' GB')
    case "${n:-0}" in 0|0.0|0.00) [ "$r" = PASS ] && r=WARN; s="$s NO-NAND-BYTES(device WAF missing)" ;; *) s="$s nand" ;; esac
  fi
  ca=$(cat "$d/cpus_allowed" 2>/dev/null); s="$s cpus=$ca"
  s="$s peakRSS=$(awk -F, 'NR>1{for(i=3;i<=7;i+=4)if($i>m)m=$i}END{printf "%.1fGiB", m/1048576}' "$d/mon.csv" 2>/dev/null)"
  echo "   $r  ${d#$OUT/}:$s"
  [ "$r" != FAIL ]
}
run_wave() { # run_wave WAVE
  local mem; local w=$1 lines=() todo=() l l2 ph wv d dev cpus cfg cond h rc devs=() dirs=() wd cfgs=() k v f
  local -A MEMOF=()
  mapfile -t lines < <(awk -F'\t' -v w="$w" '$2==w' "$OUT/runs.tsv")
  for l in "${lines[@]}"; do
    IFS=$'\t' read -r ph wv d dev cpus cfg cond h <<< "$l"
    [ -f "$REAL/${d#$OUT/}/done" ] && continue
    case " ${FAILED[*]} " in *" $d "*) continue ;; esac     # failed in this session: the next start retries it
    todo+=("$l")
  done
  [ ${#todo[@]} -gt 0 ] || { echo "== wave $w: done"; return 0; }
  wd="$OUT/$ph/waves/$w"; f=1; while [ -e "$wd" ]; do f=$((f+1)); wd="$OUT/$ph/waves/$w.r$f"; done; mkdir -p "$wd"   # a resumed wave keeps the logs of the first try
  for l in "${todo[@]}"; do IFS=$'\t' read -r ph wv d dev cpus cfg cond h <<< "$l"; devs+=("$dev"); cfgs+=("$cfg"); done
  # memory limit per run: calibration alone = the machine; all devices at once = the room shared by the peaks of the
  # single runs; main = the limit of the config (budget.json); --mem-max (or a dry run without budget) = the same for all
  case "$w" in
    cs-*) for k in "${cfgs[@]}"; do MEMOF[$k]=$ROOM; done ;;
    *) while IFS=$'\t' read -r k v; do if [ "$k" = WARN ]; then echo "   $v"; else MEMOF[$k]=$v; fi; done < <(
         $PY "$HERE/eval6.py" memlim -o "$OUT" --room "$ROOM" $( case "$w" in cp-*) echo "--mode calib" ;; *) [ -n "${MAIN_MEM:-}" ] && echo "--uniform $MAIN_MEM" ;; esac ) "${cfgs[@]}") ;;
  esac
  echo "== wave $w  (isolation $ISO; MemoryMax $(for k in "${cfgs[@]}"; do awk -v m="${MEMOF[$k]}" -v c="$k" 'BEGIN{printf "%s %.1f GiB; ", c, m/1073741824}'; done))"
  trim_settle "${devs[@]}"
  if [ "$DRY" = 0 ]; then   # a device dropped by its Trim: its runs wait for the new plan
    l2=("${todo[@]}"); todo=(); devs=()
    for l in "${l2[@]}"; do IFS=$'\t' read -r ph wv d dev cpus cfg cond h <<< "$l"; if is_alive "$dev"; then todo+=("$l"); devs+=("$dev"); fi; done
    [ ${#todo[@]} -gt 0 ] || { echo "   no device of this wave is left"; return 0; }
  fi
  for l in "${todo[@]}"; do
    IFS=$'\t' read -r ph wv d dev cpus cfg cond h <<< "$l"
    mem=${MEMOF[$cfg]}
    if [ "$DRY" = 1 ]; then
      echo "   start $cfg/$cond on $dev, CPUs $cpus: $( [ "$ISO" = systemd ] && echo "systemd-run --scope -p AllowedCPUs=$cpus -p MemoryMax=$mem -p MemorySwapMax=0" || echo "taskset -c $cpus") bash ${d#$OUT/}/cmd.sh"
      continue
    fi
    rm -f "$d"/{out.log,bytes.log,ops.log,ops.log.gz,time.log,mon.csv,killed,hung_at_exit,hang_bt.txt,rc,pid,cpus_allowed}
    echo "$dev" > "$d/dev"; devstate "$dev" "$d/smart_before.txt"
    launch "$d" "$cpus" "$mem" "$(printf 'eval6-%s-%s-%s' "$EID" "$w" "$(date +%s%N)" | tr -c 'A-Za-z0-9:_.\n-' _)"
    dirs+=("$d"); RUNNING=("${dirs[@]}")
  done
  [ "$DRY" = 1 ] && return 0
  taskset -c "$RES" $PY "$HERE/eval6.py" mon --interval "$INTERVAL" --log-cap "$LOGCAP_B" --min-free "$MINFREE_B" --exit-grace "$EXITGRACE" --stall "$STALL" \
      --sets "$SETS;res=$RES" --sys "$wd/sys.csv" "${dirs[@]}" > "$wd/mon.log" 2>&1 & local MON=$!; BG+=($MON)
  local names; names=$(for x in "${devs[@]}"; do [ -b "$x" ] && basename "$(readlink -f "$x")"; done | tr '\n' ' ')
  if [ -n "$names" ] && command -v iostat >/dev/null; then taskset -c "$RES" iostat -dxmt -y $names "$INTERVAL" > "$wd/iostat.log" 2>&1 & BG+=($!); fi
  if command -v mpstat >/dev/null; then taskset -c "$RES" mpstat -P ALL "$MPINT" > "$wd/mpstat.log" 2>&1 & BG+=($!); fi
  local t0; t0=$(date +%s)
  for d in "${dirs[@]}"; do wait "$(cat "$d/pid")"; echo $? > "$d/rc"; done
  wait "$MON"; for p in "${BG[@]}"; do [ "$p" = "$MON" ] || kill "$p" 2>/dev/null; done; BG=(); PIDS=()
  cat "$wd/mon.log" 2>/dev/null | sed 's/^/ /'
  echo "   wave time $(( ($(date +%s) - t0) / 60 )) min"
  for l in "${todo[@]}"; do
    IFS=$'\t' read -r ph wv d dev cpus cfg cond h <<< "$l"
    devstate "$dev" "$d/smart_after.txt"
    [ -b "$dev" ] || rm -f "$dev"          # a file device (tests): give the space back
    if check_run "$d" "$cond" "$(cat "$d/rc")"; then echo "$h" > "$d/done"
    elif grep -aqiE 'input/output error|i/o error' "$d/out.log" 2>/dev/null || ! dev_ok "$dev"; then mark_dead "$dev" "run $cfg/$cond failed and the device is not healthy"   # the run moves with the plan
    else FAILED+=("$d"); fi
    [ -f "$d/ops.log" ] && nice gzip -f "$d/ops.log"     # 1M-ops blocks: the largest log of a long run
  done
  RUNNING=()
  for l in iostat mpstat; do [ -f "$wd/$l.log" ] && nice gzip -f "$wd/$l.log"; done
}

# ---------------------------------------------------------------- main: one queue, no waves
cold_traces() { # cold_traces CONFIG: drop the page cache of its trace files (the other runs keep theirs)
  $PY -c 'import json,sys; P=json.load(open(sys.argv[1])); print("\n".join(t["path"] for c in P["configs"] if c["name"] == sys.argv[2] for t in c["traces"] if t["size"] > 0))' \
      "$PJF" "$1" | while read -r t; do dd if="$t" iflag=nocache count=0 status=none 2>/dev/null; done
}
is_sr() { case "$1" in sr|sr_norein|prop|prop_nocap) true ;; *) false ;; esac; }
run_queue() {
  local -a Q=() SETA=(); local -A HOLD=() BUSY=() RPID=() RBG=() DSET=() DDONE=()
  local l ph wv d dev cpus cfg cond h i j x rc mem nm
  mapfile -t Q < <(awk -F'\t' '$1=="main"' "$OUT/runs.tsv")
  for l in "${Q[@]}"; do IFS=$'\t' read -r ph wv d dev cpus cfg cond h <<< "$l"; [ "$dev" = - ] || PIN[$cfg]=$dev; done
  read -r -a SETA <<< "$(pj '" ".join(P["sets"])')"
  i=0; for x in $(pj '" ".join(d["path"] for d in P["devices"])'); do DSET[$x]=${SETA[$i]}; i=$((i+1)); done
  mem=${MEMMAX:-$(( ROOM / ${#SETA[@]} ))}
  echo "== main: one queue on ${DEVA[*]} (isolation $ISO; MemoryMax $(awk -v m="$mem" 'BEGIN{printf "%.1f GiB", m/1073741824}') per run)"
  pick() { # pick DEV -> the index in Q of its next run
    local j l ph wv d dev cpus cfg cond h
    for j in "${!Q[@]}"; do
      IFS=$'\t' read -r ph wv d dev cpus cfg cond h <<< "${Q[$j]}"
      [ -f "$REAL/${d#$OUT/}/done" ] || [ -n "${DDONE[$j]:-}" ] && continue
      case " ${FAILED[*]} ${BUSY[*]} " in *" $d "*) continue ;; esac
      [ -z "${PIN[$cfg]:-}" ] || [ "${PIN[$cfg]}" = "$1" ] || continue
      # RU Updates may hurt an SSD: not before every run without them is done on it (a failed one holds them back)
      [ "$FDP" = on ] && is_sr "$cond" && [ -n "${HOLD[$1]:-}" ] && continue
      echo "$j"; return
    done
  }
  while :; do
    [ ${#DEVA[@]} -ge "$MINDEV" ] || die "only ${#DEVA[@]} device(s) left (--min-devices $MINDEV): see degraded.txt; fix them and run the same command again to resume"
    HOLD=()
    for x in "${FAILED[@]}"; do cond=${x##*/}; cfg=$(basename "$(dirname "$x")")
      is_sr "$cond" || [ "$cond" = base_end ] || HOLD[${PIN[$cfg]:--}]+=" $cfg/$cond"; done
    for dev in "${DEVA[@]}"; do
      [ -z "${BUSY[$dev]:-}" ] || continue
      j=$(pick "$dev"); [ -n "$j" ] || continue
      IFS=$'\t' read -r ph wv d x cpus cfg cond h <<< "${Q[$j]}"
      echo "== $(date '+%F %T')  $cfg/$cond on $dev (CPUs ${DSET[$dev]})$( [ -z "${PIN[$cfg]:-}" ] && echo "; $cfg is pinned to $dev from now on")"
      if [ -b "$dev" ]; then
        if [ "$DRY" = 1 ]; then echo "   trim  $dev (nvme dsm --ad, whole namespace)"
        else nvme_trim "$dev" || { mark_dead "$dev" "trim failed"; continue; }; fi
      fi
      PIN[$cfg]=$dev
      if [ "$DRY" = 1 ]; then
        echo "   drop the page cache of its traces; sleep $SETTLE"
        echo "   start: $( [ "$ISO" = systemd ] && echo "systemd-run --scope -p AllowedCPUs=${DSET[$dev]} -p MemoryMax=$mem -p MemorySwapMax=0" || echo "taskset -c ${DSET[$dev]}") bash ${d#$OUT/}/cmd.sh"
        BUSY[$dev]=$d; DDONE[$j]=1; continue
      fi
      cold_traces "$cfg"; sleep "$SETTLE"
      nm=$(basename "$(readlink -f "$dev")")
      [ -f "$d/config.json.in" ] && sed -e "s|@DEVNAME@|$nm|g" -e "s|@DEV@|$dev|g" "$d/config.json.in" > "$d/config.json"
      rm -f "$d"/{out.log,bytes.log,ops.log,ops.log.gz,time.log,mon.csv,sys.csv,iostat.log*,mpstat.log*,killed,hung_at_exit,hang_bt.txt,rc,pid,cpus_allowed}
      echo "$dev" > "$d/dev"; devstate "$dev" "$d/smart_before.txt"
      launch "$d" "${DSET[$dev]}" "$mem" "$(printf 'eval6-%s-%s-%s' "$EID" "$cfg-$cond" "$(date +%s%N)" | tr -c 'A-Za-z0-9:_.\n-' _)"
      BUSY[$dev]=$d; RPID[$dev]=$(cat "$d/pid"); x=""
      taskset -c "$RES" $PY "$HERE/eval6.py" mon --interval "$INTERVAL" --log-cap "$LOGCAP_B" --min-free "$MINFREE_B" --exit-grace "$EXITGRACE" --stall "$STALL" \
          --sets "$SETS;res=$RES" --sys "$d/sys.csv" "$d" > "$d/mon.log" 2>&1 & x="$x $!"
      if [ -b "$dev" ] && command -v iostat >/dev/null; then taskset -c "$RES" iostat -dxmt -y "$nm" "$INTERVAL" > "$d/iostat.log" 2>&1 & x="$x $!"; fi
      if command -v mpstat >/dev/null; then taskset -c "$RES" mpstat -P ALL "$MPINT" > "$d/mpstat.log" 2>&1 & x="$x $!"; fi
      RBG[$dev]=$x; RUNNING=("${BUSY[@]}"); PIDS=("${RPID[@]}"); read -r -a BG <<< "${RBG[*]}"
    done
    [ ${#BUSY[@]} -gt 0 ] || break
    if [ "$DRY" = 1 ]; then BUSY=(); continue; fi     # (a dry run takes every run to last as long)
    wait -n 2>/dev/null
    for dev in "${!RPID[@]}"; do
      kill -0 "${RPID[$dev]}" 2>/dev/null && continue      # (still running, or not reaped yet: the next wait -n)
      wait "${RPID[$dev]}"; rc=$?                          # bash keeps the status of a reaped job
      d=${BUSY[$dev]}; echo "$rc" > "$d/rc"
      for x in ${RBG[$dev]}; do kill "$x" 2>/dev/null; done; wait ${RBG[$dev]} 2>/dev/null
      IFS=$'\t' read -r ph wv x x cpus cfg cond h < <(awk -F'\t' -v d="$d" '$3==d' "$OUT/runs.tsv")
      devstate "$dev" "$d/smart_after.txt"
      [ -b "$dev" ] || rm -f "$dev"          # a file device (tests): give the space back
      unset "BUSY[$dev]" "RPID[$dev]" "RBG[$dev]"
      if check_run "$d" "$cond" "$rc"; then echo "$h" > "$d/done"
      elif grep -aqiE 'input/output error|i/o error' "$d/out.log" 2>/dev/null || ! dev_ok "$dev"; then mark_dead "$dev" "run $cfg/$cond failed and the device is not healthy"
      else FAILED+=("$d"); fi
      for x in ops.log iostat.log mpstat.log; do [ -f "$d/$x" ] && nice gzip -f "$d/$x"; done
      RUNNING=("${BUSY[@]}"); PIDS=("${RPID[@]}"); read -r -a BG <<< "${RBG[*]}"
    done
  done
  for x in "${!HOLD[@]}"; do [ "$FDP" = on ] && echo "== $x: the SR conditions (RU Updates) were held back because these failed:${HOLD[$x]}  (fix and run the same command again, or leave them out with --conds / --extra)"; done
  [ ${#FAILED[@]} -eq 0 ] || echo "== failed in this session (the next start runs them again): ${FAILED[*]#$OUT/}"
}

# ---------------------------------------------------------------- basic
basic() {
  if [ -f "$BASIC/done" ] && [ "$REDO" = 0 ]; then echo "== basic: already measured ($BASIC), skipped (--redo-basic)"; return; fi
  echo "== basic: the server itself -> $BASIC"
  local eng=libaio; command -v fio >/dev/null && fio --enghelp 2>/dev/null | grep -qw io_uring && eng=io_uring
  local fo="--direct=1 --ioengine=$eng --output-format=json"
  if [ "$DRY" = 1 ]; then
    echo "   system settings -> $BASIC/system.txt"
    command -v fio >/dev/null || { echo "   fio missing: device tests skipped"; return; }
    for d in "${DEVA[@]}"; do echo "   $d: trim, sleep $SETTLE, fio seq write 128k QD32 $FIOSIZE; fio rand read 4k QD32 x4 jobs ${FIOSEC}s"; done
    echo "   all devices: trim, sleep $SETTLE, fio seq write 128k QD32 on all at once ${FIOSEC}s"
    return
  fi
  mkdir -p "$BASIC"
  { date; uname -a; cat /proc/cmdline; lscpu; command -v numactl >/dev/null && numactl -H; free -g; swapon --show
    echo "THP $(cat /sys/kernel/mm/transparent_hugepage/enabled)"; cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor 2>/dev/null | sort | uniq -c
    sysctl vm.swappiness vm.max_map_count kernel.pid_max kernel.threads-max vm.overcommit_memory 2>/dev/null; ulimit -a
    lsblk -o NAME,SIZE,MODEL,SERIAL,MOUNTPOINT; nvme list 2>/dev/null
    for d in "${DEVA[@]}"; do echo "---- $d"; nvme id-ctrl "$d" 2>/dev/null | grep -E '^(mn|sn|fr|ctratt|mdts) '; nvme smart-log "$d" 2>/dev/null
      n=$(basename "$(readlink -f "$d")"); echo "PCIe $(cat /sys/class/block/$n/device/device/current_link_speed 2>/dev/null) x$(cat /sys/class/block/$n/device/device/current_link_width 2>/dev/null)"; done
  } > "$BASIC/system.txt" 2>&1
  if command -v fio >/dev/null; then
    for d in "${DEVA[@]}"; do
      [ -b "$d" ] || continue; n=$(basename "$d")
      trim_settle "$d"; is_alive "$d" || continue
      fio --name=seqwrite --filename="$d" $fo --rw=write --bs=128k --iodepth=32 --size="$FIOSIZE" --output="$BASIC/$n.seqwrite.json" &&
      fio --name=randread --filename="$d" $fo --rw=randread --bs=4k --iodepth=32 --numjobs=4 --group_reporting --size="$FIOSIZE" \
          --time_based --runtime="$FIOSEC" --output="$BASIC/$n.randread.json" || mark_dead "$d" "fio failed"
    done
    trim_settle "${DEVA[@]}"
    local jobs=(); for d in "${DEVA[@]}"; do [ -b "$d" ] && jobs+=(--name="$(basename "$d")" --filename="$d"); done
    fio $fo --rw=write --bs=128k --iodepth=32 --time_based --runtime="$FIOSEC" "${jobs[@]}" --output="$BASIC/all.seqwrite.json" || echo "  WARN  fio failed on all devices at once (the baseline of the all-at-once write is missing)"
    $PY - "$BASIC" <<'PY' | tee "$BASIC/fio_summary.txt"
import json, glob, os, sys
for f in sorted(glob.glob(os.path.join(sys.argv[1], "*.json"))):
    for j in json.load(open(f))["jobs"]:
        for k in ("read", "write"):
            if j[k]["io_bytes"]:
                print("   %-28s %-10s %8.0f MB/s %9.0f IOPS  p99 %8.0f us" % (os.path.basename(f), j["jobname"], j[k]["bw_bytes"] / 1e6,
                      j[k]["iops"], j[k].get("clat_ns", {}).get("percentile", {}).get("99.000000", 0) / 1e3))
PY
  fi
  # trace read speed (3 runs read their traces at once): first 4 GiB, O_DIRECT
  $PY -c 'import json,sys; P=json.load(open(sys.argv[1])); print("\n".join(sorted(set(t["path"] for c in P["configs"] for t in c["traces"] if t["size"] > 0))))' \
      "$PJF" | while read -r t; do
    r=$(dd if="$t" of=/dev/null bs=4M count=1024 iflag=direct 2>&1 | tail -1); echo "   trace read $t: ${r##*, }" | tee -a "$BASIC/trace_read.txt"
  done
  date > "$BASIC/done"
}

# ---------------------------------------------------------------- phases
phase_loop() { # phase_loop PHASE: the waves of the plan; when a device is dropped the plan is made again and the rest goes on
  local w
  while :; do
    [ "$REPLAN" = 1 ] && { replan || return 1; }
    for w in $(awk -F'\t' -v p="$1" '$1==p{print $2}' "$OUT/runs.tsv" | awk '!s[$0]++'); do run_wave "$w"; [ "$REPLAN" = 1 ] && break; done
    [ "$REPLAN" = 1 ] || return 0
  done
}
has basic && basic
has calib || has main && excl_on     # after basic: fio runs in the cgroup of this script
if has calib; then
  phase_loop calib
  if [ "$DRY" = 0 ]; then echo "== budget"; $PY "$HERE/eval6.py" budget -o "$OUT" --mem-margin "$MARGIN" | tee "$OUT/budget.txt"; fi
fi
if has main; then
  [ "$ISO" = systemd ] || [ "$DRY" = 1 ] || echo "   note: no memory limit without --isolation systemd"
  run_queue; [ "$(head -1 "$EXF" 2>/dev/null)" = "$$" ] && excl_off
  if [ "$DRY" = 0 ]; then echo "== summary ($OUT/summary.tsv)"; $PY "$HERE/eval6.py" summary -o "$OUT"
    echo "== report ($OUT/report: final.csv, series.csv, report.html)"; $PY "$HERE/eval6_report.py" "$OUT" -o "$OUT/report" || echo "   WARN report failed (rerun: $HERE/eval6_report.py $OUT)"; fi
fi
[ "$DRY" = 1 ] && echo && echo "dry run: configs and commands are in $OUT (nothing was written to a device)"
exit 0
