# Sourced by verify.sh / verify_prop.sh / kvsweep.sh / preflight.sh.
# nvme_trim DEV: NVMe Trim (Dataset Management, Deallocate) of the whole
# namespace through nvme-cli, instead of blkdiscard. DEV must be a namespace
# block device (/dev/nvmeXnY), not a partition.
nvme_trim() {
  local dev=$1 name ns ss nlb slba=0 n chunk=$((1 << 30))
  name=$(basename "$(readlink -f "$dev")")
  [ -e "/sys/class/block/$name/partition" ] && { echo "nvme_trim: $dev is a partition: give the namespace" >&2; return 1; }
  command -v nvme >/dev/null || { echo "nvme_trim: nvme-cli missing" >&2; return 1; }
  ns=$(nvme get-ns-id "$dev" 2>/dev/null | grep -o '[0-9]*$')
  [ -n "$ns" ] || { echo "nvme_trim: cannot read the NSID of $dev" >&2; return 1; }
  ss=$(blockdev --getss "$dev") && nlb=$(( $(blockdev --getsize64 "$dev") / ss )) || return 1
  # one range per command, at most 2^30 LBs (the range length field is 32-bit)
  while [ "$slba" -lt "$nlb" ]; do
    n=$(( nlb - slba < chunk ? nlb - slba : chunk ))
    nvme dsm "$dev" -n "$ns" --ad -s "$slba" -b "$n" >/dev/null || { echo "nvme_trim: dsm failed at LBA $slba" >&2; return 1; }
    slba=$((slba + n))
  done
  echo "   trim  $dev: NSID $ns, $nlb LBs x $ss B deallocated (nvme dsm)"
}

# slim_stats FILE...: shrink cachebench progress stats files (bytes.log / ops.log /
# time.log) after they were analysed. cachebench dumps every stat at every block
# (~17 KB); WARMUP / STOP / FINAL blocks stay whole, every other block keeps only
# the lines the curves need (hit ratios, NVM traffic, NAND bytes, latency p50 /
# p99, reclaims, reinsertions, admission). The layout stays the same, so the
# awk readers work on slim files too. Opt-in (SLIM_STATS=1): by default the files
# stay whole, as on the experiment PC; the WSL / WARP wrappers turn it on.
slim_stats() {
  [ "${SLIM_STATS:-0}" = 1 ] || return 0
  local f b0 b1
  for f in "$@"; do
    [ -s "$f" ] || continue
    b0=$(wc -c < "$f")
    awk '/^[0-9:]+ \[[a-z]+:/ { full = ($0 ~ /:(WARMUP|STOP|FINAL)\]/) }
         full || /^[0-9:]+ \[[a-z]+:/ || /^== / ||
         /^(Items in |RAM Evictions|RAM eviction rejects clean|Cache Gets|Hit Ratio|RAM Hit Ratio|NVM Hit Ratio|NVM Gets|NVM Puts|NVM Evicts|NVM bytes written|NVM (app|dev) write amplification)/ ||
         /^NVM (Read|Write) +Latency +p(50|99) / ||
         /^(navy_bc_(sr_reclaims|reinsertions|evictions|ruh_updates|ruh_order_timeouts|ghost_entries)|navy_bh_[a-z_]*(written|evictions|inserts|lookups)|navy_device_(bytes_written|write_errors|read_errors|trims)|dram_ap_[a-z_]+|navy_bhsr_[a-z_]+|navy_bc_ff|navy_bh_nemo_(fill_rate_pct|hot_reinserts|sg_evictions|flushes)) /' \
      "$f" > "$f.slim" && mv "$f.slim" "$f"
    b1=$(wc -c < "$f")
    SLIM_SAVED=$(( ${SLIM_SAVED:-0} + b0 - b1 ))
  done
}

# rudiag_report OUTLOG TSV: check the SR <-> RU mapping from the [RUDIAG] line
# cachebench logs at every RUH Update of a handle:
#   before / after = RUAMW (media writes still available) of the handle's RU
#          right before / after the update; -1 = not readable (simulated FDP).
#          RUAMW drops with EVERY write into the RU, host or device.
#   host = bytes CacheLib wrote through the handle since its previous update,
#   unpl = bytes written without a handle meanwhile (they go to handle 0's RU),
#   dev  = device bytes so far (position on the byte axis).
# Per update (the first of each handle is skipped: its RU came from init), with
# S = SR size, H = host + unpl, A = after of the previous update (capacity of
# the RU the SR got), B = before, C = after of this update (a fresh RU):
#   host side: H must be S.
#   RU side:   the RU took A - B (no switch) or A + C - B (it filled and the
#              device switched to a fresh RU by itself); the reading nearer to H
#              is used. dev = taken - H: > 0 bytes the device itself wrote into
#              the RU (GC copies, padding), < 0 RUAMW behind the host writes.
# case column: exact, or tags: host (H != S), unpl, cap- / cap+ (A < S / A > S:
#   the RU is smaller / larger than the SR), spill (H > A: part of the SR went
#   into a second RU), open (a RU was left partly written), dev+ / dev-.
# Logs of older builds have no host / unpl / dev: H = S is assumed.
# Sets RD_N (updates checked), RD_X (not exact), RD_XB (sum of dev > 0, bytes).
rudiag_report() {
  local log=$1 tsv=$2 rb k srb
  RD_N=0; RD_X=0; RD_XB=0
  grep -aq '\[RUDIAG\] h=' "$log" || { echo "   info  RUDIAG: no samples (no RUH Update)"; return 0; }
  rb=$(grep -ao '[0-9]* regions, [0-9]* bytes each' "$log" | tail -1 | awk '{print $3}')
  k=$(grep -ao 'SuperRegion mode: [0-9]* SRs x [0-9]* regions' "$log" | tail -1 | awk '{print $6}')
  srb=$(( ${rb:-0} * ${k:-0} ))
  grep -ao '\[RUDIAG\] h=.*' "$log" | awk -v S="$srb" '
    function abs(x) { return x < 0 ? -x : x }
    BEGIN { OFS = "\t"; print "handle", "upd", "before_B", "after_B", "host_B", "unpl_B", "dev_GB", "ru_cap_B", "taken_B", "dev_B", "case" }
    { split("", f)
      for (i = 2; i <= NF; i++) if ((j = index($i, "=")) > 1) f[substr($i, 1, j - 1)] = substr($i, j + 1)
      h = f["h"]; B = f["before"] + 0; C = f["after"] + 0
      hasH = ("host" in f); H = hasH ? f["host"] + f["unpl"] : S
      A = (h in prev) ? prev[h] : -1; tk = ""; dd = ""; t = ""
      if (!(h in prev)) t = "first"
      else {
        if (S > 0 && H != S) t = t ",host"
        if (f["unpl"] > 0) t = t ",unpl"
        if (A >= 0 && B >= 0) {
          Cn = C > 0 ? C : A; c1 = A - B; c2 = A + Cn - B
          sw = abs(c2 - H) < abs(c1 - H); tk = sw ? c2 : c1; dd = tk - H
          if (S > 0 && A < S) t = t ",cap-"; else if (S > 0 && A > S) t = t ",cap+"
          if (H > A) t = t ",spill"
          if (B > 0 && (sw ? Cn - B : A - B) > 0) t = t ",open"
          if (dd > 0) t = t ",dev+"; else if (dd < 0) t = t ",dev-"
        }
        t = t == "" ? "exact" : substr(t, 2)
      }
      prev[h] = C
      print h, f["upd"], B, C, (hasH ? f["host"] : ""), (hasH ? f["unpl"] : ""),
            (("dev" in f) ? sprintf("%.3f", f["dev"] / 1e9) : ""), (A >= 0 ? A : ""), tk, dd, t }' > "$tsv"
  read -r RD_N RD_X RD_XB < <(awk -F'\t' 'NR>1 && $11!="first"{n++; if($11!="exact")x++; if($10>0)xb+=$10} END{printf "%d %d %.0f\n", n, x, xb}' "$tsv")
  awk -F'\t' -v S="$srb" '
    NR == 1 || $11 == "first" { next }
    { n++; if ($11 == "exact") ok++
      m = split($11, t, ","); for (i = 1; i <= m; i++) c[t[i]]++
      hh = S; if ($5 != "") { hasH = 1; hh = $5 + $6; d = hh - S; hb += d < 0 ? -d : d; ub += $6 }
      if ($8 != "") { ru = 1; if (cmin == "" || $8 < cmin) cmin = $8; if ($8 > cmax) cmax = $8 }
      if ($10 > 0) dp += $10; else if ($10 < 0) dn -= $10
      if ($11 ~ /spill/) sp += hh - $8
      if ($11 ~ /open/) lf += $3
      if ($11 != "exact" && fx == "") fx = sprintf("%s GB of device bytes (handle %s: %s)", $7 == "" ? "?" : $7, $1, $11) }
    END { M = 1048576
      printf "   info  RUDIAG: %d SR switches checked (first per handle skipped): exact %d, not exact %d; SR %.1f MiB\n", n, ok, n - ok, S / M
      if (hasH) printf "   info  RUDIAG host  : updates whose span != one SR %d (sum |diff| %.1f MiB); bytes without a handle (to handle 0) %.1f MiB in %d spans\n", c["host"], hb / M, ub / M, c["unpl"]
      else print "   info  RUDIAG host  : not logged (older build): assumed = one SR"
      if (ru) {
        printf "   info  RUDIAG RU    : capacity %.1f..%.1f MiB: smaller than SR %d, larger %d; spill %d (%.1f MiB); left partly written %d (%.1f MiB unused)\n", cmin / M, cmax / M, c["cap-"], c["cap+"], c["spill"], sp / M, c["open"], lf / M
        printf "   info  RUDIAG device: bytes the device put into host RUs %d spans, %.2f GB; RUAMW behind the host %d spans, %.1f MiB\n", c["dev+"], dp / 1e9, c["dev-"], dn / M
      } else print "   info  RUDIAG RU    : RUAMW not readable (simulated FDP): RU side not checked"
      if (fx != "") print "   info  RUDIAG first : not exact at " fx
      s = ""
      if (c["host"] || c["unpl"]) s = s "; host side (CacheLib wrote != one SR between two updates)"
      if (c["cap-"] || c["cap+"]) s = s "; RU capacity != SR (device RUs of other sizes)"
      if (c["dev+"]) s = s "; device writes into host RUs with the host exact"
      if (s == "" && c["dev-"]) s = "; RUAMW lag only (mapping itself exact)"
      if (s != "") print "   info  RUDIAG cause : " substr(s, 3) }' "$tsv"
}
