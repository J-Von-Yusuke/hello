#!/usr/bin/env bash
# Install CacheLib v20240621 + the proposed-method patches on an Ubuntu machine.
#
#   ./install.sh [TARGET_DIR]           fresh clone + patch + full build
#   ./install.sh --existing DIR         patch an existing v20240621 checkout
#                                       and rebuild only cachebench
#   ./install.sh --revert DIR           take all of these patches out again (back to c5c0d9b)
#   add --force                         when the tree has changes of its own under cachelib/
#                                       and contrib/ that no patch here explains: discard them
#
# Patches, applied in this order (all in this directory):
#   ru-stats-ruogc    main patch
#   fix-otsu-replay   isRep/origSize of piecewise-/block-replay, gs/ff-mean/Otsu counters
#   proposed-config   the "proposed" sub-configs in cache_config, sieve default fill=0
#   reinsert-ii       proposed reinsertion (cb) can write to the II placement; II rewrites do not hold inserts
#   user-logical      navy_bc_user_logical_written + --byte_axis_user (byte axis = user inserts, no reinsertions)
#   shutdown-quiesce  BlockCache waits for running reclaims before its allocator goes (a hang at exit)
#   ii-class-capacity ii_per_hint: the capacity policy counts class c's reinsertion placement as class c
#   reinsert-dropped  navy_bc_reinsert_dropped_bytes: kept by the reinsertion policy, evicted for lack of a free Region
#   navythread-startup the loop thread creates its own FiberManager (a rare hang at startup; upstream 6bf60dc8)
#   ruh-update-sr-only RU Updates only with SuperRegions, none for base; the RU is measured on handle 0 only
# A tree that has an older version of them (the old ru-stats patch, an earlier build of these
# files) is brought back with `git apply -R` first: no need to undo anything by hand.
# The appendix patches (bighash-sr, sfifo) are not installed, but one that is already in the
# tree is put back after an update.
#
# Tested on Ubuntu 24.04 (WSL2). 22.04 also passes build.sh's OS check.
# The full dependency build (folly, fbthrift, ...) takes 30-90 min.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
V=cachelib-v20240621
OURS=("$HERE/$V-ru-stats-ruogc.patch" "$HERE/$V-fix-otsu-replay.patch" "$HERE/$V-proposed-config.patch" "$HERE/$V-reinsert-ii.patch" "$HERE/$V-user-logical.patch" "$HERE/$V-shutdown-quiesce.patch" "$HERE/$V-ii-class-capacity.patch" "$HERE/$V-reinsert-dropped.patch" "$HERE/$V-navythread-startup.patch" "$HERE/$V-ruh-update-sr-only.patch")
SOLO=8   # from this index on: patches that do not touch what the ones before them changed last
OPT=("$HERE/$V-appendix-bighash-sr.patch" "$HERE/$V-appendix-sfifo.patch")
LEGACY="$HERE/$V-ru-stats.patch"
TAG=v20240621
COMMIT=c5c0d9b
FORCE=0

die() { echo "ERROR: $*" >&2; exit 1; }
for f in "${OURS[@]}"; do [ -f "$f" ] || die "patch not found: $f"; done

rev_ok() { git apply --reverse --check "$1" 2>/dev/null; }
is_opt() { local o; for o in "${OPT[@]}"; do [ "$o" = "$1" ] && return 0; done; return 1; }

# take every known patch out of the tree: the copies stored by the last install (the exact
# versions applied then), these files and the old ru-stats patch; repeated until none is left,
# so the order they were applied in does not matter. Appendix patches taken out are listed in
# REVERTED_OPT.
REVERTED_OPT=()
revert_known() {
  local GD n f s changed=1 cands
  GD=$(git rev-parse --git-dir)/ruogc-applied
  while [ $changed = 1 ]; do
    changed=0
    cands=("${OPT[@]}")
    for ((n = ${#OURS[@]} - 1; n >= 0; n--)); do cands+=("${OURS[$n]}"); done
    for s in "$GD"/*.patch; do [ -f "$s" ] && cands+=("$s"); done
    cands+=("$LEGACY")
    for f in "${cands[@]}"; do
      [ -f "$f" ] || continue
      if rev_ok "$f"; then
        git apply -R "$f"
        echo "reverted: $(basename "$f")"
        is_opt "$f" && REVERTED_OPT+=("$f")
        changed=1
      fi
    done
  done
}

# index of the highest of OURS that reverses cleanly (each overlaps the ones before it, so
# only the top one reverses while a later one is in), or -1. The ones from SOLO on do
# not overlap their predecessors, so they say nothing about them: one of these counts only if all from
# SOLO - 1 up to it reverse.
top_applied() {
  local n k
  for ((n = ${#OURS[@]} - 1; n >= 0; n--)); do
    rev_ok "${OURS[$n]}" || continue
    for ((k = SOLO - 1; k < n; k++)); do rev_ok "${OURS[$k]}" || break 2; done
    echo "$n"; return
  done
  echo -1
}

apply_patch() { # $1 = repo dir
  cd "$1"
  local head top last n f GD discarded=0
  head=$(git rev-parse --short=7 HEAD)
  [ "$head" = "$COMMIT" ] || die "$1 is at $head, expected $TAG ($COMMIT)"
  GD=$(git rev-parse --git-dir)/ruogc-applied
  last=$((${#OURS[@]} - 1))
  top=$(top_applied)
  # a part of them is in and the next one fits: just add the rest. Otherwise the tree has an
  # older version of them (or none): take every known patch out first.
  if [ "$top" -lt 0 ] || { [ "$top" -lt "$last" ] && ! git apply --check "${OURS[$((top + 1))]}" 2>/dev/null; }; then
    revert_known
    top=-1
  fi
  if [ "$top" -eq "$last" ]; then
    echo "all patches already applied"
  else
    for ((n = top + 1; n <= last; n++)); do
      f="${OURS[$n]}"
      if ! git apply --check "$f" 2>/dev/null; then
        [ $FORCE = 1 ] && [ $discarded = 0 ] || die "$(basename "$f") does not apply cleanly (the tree has other changes; --force discards them)"
        echo "--force: discarding the changes under cachelib/ and contrib/:"
        git status --short -- cachelib contrib ':!cachelib/external' | head -20
        git checkout -q HEAD -- cachelib contrib ':!cachelib/external'
        git clean -fdq -- cachelib contrib ':!cachelib/external'
        discarded=1; n=-1; continue   # start again from the first patch
      fi
      git apply "$f"
      echo "applied: $(basename "$f")"
    done
  fi
  mkdir -p "$GD" && rm -f "$GD"/*.patch
  for f in "${OURS[@]}"; do cp "$f" "$GD/$(basename "$f")"; done
  for f in "${OPT[@]}"; do # in their own order (sfifo comes after bighash)
    [[ " ${REVERTED_OPT[*]:-} " == *" $f "* ]] || continue
    if git apply --check "$f" 2>/dev/null; then git apply "$f"; echo "put back: $(basename "$f")"
    else echo "WARNING: $(basename "$f") no longer applies on the new patches; left out" >&2; fi
  done
}

# ---------------------------------------------------------------- options
MODE=fresh; ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --existing) MODE=existing; ARG="${2:?usage: $0 --existing DIR}"; shift ;;
    --revert)   MODE=revert;   ARG="${2:?usage: $0 --revert DIR}"; shift ;;
    --force)    FORCE=1 ;;
    -h|--help)  sed -n '2,/^set -euo/p' "$0" | sed '$d;s/^# \{0,1\}//'; exit 0 ;;
    -*)         die "unknown option: $1" ;;
    *)          ARG="$1" ;;
  esac
  shift
done

if [ "$MODE" = revert ]; then
  cd "$ARG"
  revert_known
  rm -rf "$(git rev-parse --git-dir)/ruogc-applied"
  echo "OK: $ARG has none of these patches now (rebuild cachebench to match)"
  exit 0
fi

if [ "$MODE" = existing ]; then
  DIR="$ARG"
  apply_patch "$DIR"
  [ -d "$DIR/build-cachelib" ] || die "no build-cachelib in $DIR (run a full build first)"
  cd "$DIR/build-cachelib"
  cmake . >/dev/null          # new source files (NemoCache.cpp)
  make -j"$(nproc)" cachebench
  echo "OK: $DIR/build-cachelib/cachebench/cachebench"
  exit 0
fi

DIR="${ARG:-$HOME/cachelib-$TAG-ru}"
command -v git >/dev/null || sudo apt-get install -y git
if [ ! -d "$DIR/.git" ]; then
  git clone --branch "$TAG" https://github.com/facebook/CacheLib.git "$DIR"
fi
cd "$DIR"
# full-history submodules: build.sh checks out pinned revisions
git submodule update --init
git submodule foreach "git fetch --unshallow -q 2>/dev/null || true" >/dev/null
apply_patch "$DIR"
cd "$DIR"
./contrib/build.sh -j -T
echo "OK: $DIR/build-cachelib/cachebench/cachebench"
echo "run with: LD_LIBRARY_PATH=$DIR/opt/cachelib/lib:$DIR/opt/cachelib/lib64"
