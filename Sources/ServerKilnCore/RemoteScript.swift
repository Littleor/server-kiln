import Foundation

/// The POSIX `sh` code executed on the remote host. Strictly read-only; prints
/// `@@SECTION` delimited blocks that `SnapshotParser` understands, ending with
/// `@@END`.
///
/// Two entry points:
/// - `source`: one snapshot, run via `ssh <target> sh -s` (connection tests).
/// - `loop`: a long-lived session that prints one snapshot per newline read
///   from stdin. Used for polling so each refresh is a single round-trip on an
///   already-open channel (no new process locally, no new session/shell
///   remotely). CPU usage is computed against the previous sample, so no sleep.
public enum RemoteScript {
    static let prelude = #"""
export LC_ALL=C
export PATH="$PATH:/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/usr/local/nvidia/bin"
f6=/proc/net/ipv6_route; [ -r "$f6" ] || f6=/dev/null
hasss=""; command -v ss >/dev/null 2>&1 && hasss=1
"""#

    static let snapshotFunction = #"""
# Physical NICs ("P nic") and the bond / bridge / VLAN devices stacked on
# them ("U nic upper"), so forwarded and bonded traffic is counted once.
net_links() {
  for d in /sys/class/net/*; do
    n=${d##*/}
    [ -e "$d/device" ] || continue
    echo "P $n"
    for u in "$d"/upper_*; do
      [ -e "$u" ] || continue; u=${u##*/upper_}; echo "U $n $u"
      for v in /sys/class/net/"$u"/upper_*; do [ -e "$v" ] && echo "U $n ${v##*/upper_}"; done
    done
  done 2>/dev/null
}
# Reads /proc/net/route, ipv6_route and dev (in that order), with `links`
# from net_links. Counted interfaces are the physical NICs, or (in containers,
# which have none) everything but loopback and container plumbing. A counted
# interface is "LAN" when some interface has a default route but neither it
# nor anything stacked on it has one, nor a gateway to a public prefix (e.g.
# a separate storage or RoCE network).
netlib='
BEGIN { m = split(links, ln, "\n"); for (i = 1; i <= m; i++) { split(ln[i], w, " ")
  if (w[1] == "P") { phys[w[2]] = 1; havephys = 1 } else if (w[1] == "U") { up[w[2]] = up[w[2]] " " w[3]; owner[w[3]] = w[2] } } }
function hex(s,  i, v) { v = 0; s = toupper(s); for (i = 1; i <= length(s); i++) v = v * 16 + index("0123456789ABCDEF", substr(s, i, 1)) - 1; return v }
function le(s) { return ((hex(substr(s, 7, 2)) * 256 + hex(substr(s, 5, 2))) * 256 + hex(substr(s, 3, 2))) * 256 + hex(substr(s, 1, 2)) }
function priv4(a) { return (a >= 167772160 && a < 184549376) || (a >= 2886729728 && a < 2887778304) || (a >= 3232235520 && a < 3232301056) || (a >= 1681915904 && a < 1686110208) || (a >= 2851995648 && a < 2852061184) }
function ip4(h,  p) { if (h !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) return -1; split(h, p, "."); return ((p[1] * 256 + p[2]) * 256 + p[3]) * 256 + p[4] }
function private(h,  a) { sub(/%.*/, "", h); a = ip4(h); if (a >= 0) return priv4(a); h = tolower(h); return h ~ /^f[cd]/ || h ~ /^fe[89ab]/ }
function lanif(f,  i, k, u) { if (!anywan || f in wan) return 0; k = split(up[f], u, " "); for (i = 1; i <= k; i++) if (u[i] in wan) return 0; return 1 }
function countedwan(f) { if (!(f in counted) && (f in owner)) f = owner[f]; return (f in counted) && !lanif(f) }
FILENAME == "/proc/net/route" { if (FNR == 1) next; n = 4294967296 - le($8); b = 0; while (n > 1) { n /= 2; b++ }
  nr++; rdst[nr] = le($2); rlen[nr] = 32 - b; rif[nr] = $1
  if ($2 == "00000000" && $8 == "00000000") { wan[$1] = 1; anywan = 1 } else if (hex($4) % 4 >= 2 && !priv4(le($2))) wan[$1] = 1
  next }
FILENAME == "/proc/net/ipv6_route" { if ($10 == "lo") next
  if ($2 == "00") { wan[$10] = 1; anywan = 1 } else if (hex(substr($9, 7, 2)) % 4 >= 2 && $1 !~ /^(f[cd]|fe[89ab]|ff)/) wan[$10] = 1
  next }
FILENAME == "/proc/net/dev" { if (FNR <= 2) next; sub(/^[ \t]+/, ""); i = index($0, ":"); f = substr($0, 1, i - 1)
  if (havephys ? !(f in phys) : f ~ /^(lo|docker|veth|br-|virbr|cni|flannel|cali|tunl|vxlan|kube)/) next
  counted[f] = 1; $0 = substr($0, i + 1); rx += $1; tx += $9; if (lanif(f)) { lrx += $1; ltx += $9 }
  next }
'
# uptime, total rx/tx bytes, then rx/tx of LAN-only interfaces.
net_line() {
  awk -v u="$(cut -d' ' -f1 /proc/uptime 2>/dev/null)" -v links="$(net_links)" "$netlib"'END { printf "%s %.0f %.0f %.0f %.0f\n", u, rx, tx, lrx, ltx }' /proc/net/route "$f6" /proc/net/dev 2>/dev/null
}
# Listening TCP ports, then cumulative bytes of each established TCP
# connection (needs `ss` and a kernel with tcp_info byte counters) with its
# owner: pid (own processes, or all as root), uid (ss omits 0) and systemd
# unit. Loopback connections are skipped.
sock_sample() {
  echo "T $(cut -d' ' -f1 /proc/uptime 2>/dev/null)"
  ss -tln 2>/dev/null | awk 'NR > 1 { p = $4; sub(/.*:/, "", p); print "L", p }'
  ss -tinpe state established 2>/dev/null | awk '
function host(a) { sub(/:[^:]*$/, "", a); sub(/^\[/, "", a); sub(/\]$/, "", a); sub(/^::ffff:/, "", a); sub(/%.*/, "", a); return a }
function val(re, n) { return match($0, re) ? substr($0, RSTART + n, RLENGTH - n) : "" }
function flush() { if (on && (rx > 0 || tx > 0)) print "S", l, p, pid, uid, cg, rx, tx; on = 0 }
/^[^ \t]/ { flush(); if ($1 == "Recv-Q" || NF < 4) next
  l = $3; p = $4; ph = host(p)
  if (ph == host(l) || ph ~ /^127\./ || ph == "::1") next
  pid = val("pid=[0-9]+", 4); if (pid == "") pid = 0
  uid = val("uid:[0-9]+", 4); if (uid == "") uid = 0
  cg = val("cgroup:[^ ]+", 7); sub(/.*\//, "", cg); if (cg == "") cg = "-"
  rx = 0; tx = 0; on = 1; next }
on { t = val("bytes_acked:[0-9]+", 12); if (t != "") tx = t
  t = val("bytes_received:[0-9]+", 15); if (t != "") rx = t }
END { flush() }'
}
# Previous sample, "@@CUR", current sample on stdin. Prints per-second rates:
#   T <LAN rx> <LAN tx>   LAN connections leaving through counted non-LAN interfaces
#   P <owner> <total> <public rx> <public tx> <LAN rx> <LAN tx> <user>   top 24 owners
#   R <owner> <ip> <port | -> <rx> <tx> <LAN 0/1> <o | i>                top 3 peers each
#   N <ip> <name>   names from /etc/hosts and NFS / SMB mounts (no DNS queries)
# Owner: pid, or k<port> (root, no process: kernel NFS / SMB / iSCSI client),
# s<unit>.service, u<uid>.
sock_report() {
  pf=/etc/passwd; [ -r "$pf" ] || pf=/dev/null
  hf=/etc/hosts; [ -r "$hf" ] || hf=/dev/null
  awk -v links="$(net_links)" -v pf="$pf" -v hf="$hf" "$netlib"'
function via(h,  s, a, i, bl, best) {
  if (index(h, "%")) { s = h; sub(/.*%/, "", s); return countedwan(s) }
  a = ip4(h); if (a < 0) return 1; bl = -1
  for (i = 1; i <= nr; i++) if (rlen[i] > bl && int(a / 2 ^ (32 - rlen[i])) == int(rdst[i] / 2 ^ (32 - rlen[i]))) { bl = rlen[i]; best = rif[i] }
  return bl >= 0 && countedwan(best) }
FILENAME == pf { split($0, w, ":"); uname[w[3]] = w[1]; next }
FILENAME == hf { if ($1 !~ /^#/ && NF >= 2 && !($1 in hn)) hn[$1] = $2; next }
FILENAME == "/proc/mounts" { if ($3 ~ /^(nfs|nfs4|cifs|smb3)$/ && match($4, /addr=[0-9a-fA-F.:]+/)) {
    a = substr($4, RSTART + 5, RLENGTH - 5); s = $1
    if ($3 ~ /^nfs/) sub(/:.*/, "", s); else { sub(/^\/\//, "", s); sub(/\/.*/, "", s) }
    if (ip4(s) < 0 && s !~ /[\[:]/ && s != "") hn[a] = s }
  next }
$1 == "@@CUR" { cur = 1; next }
$1 == "T" { if (cur) t1 = $2; else t0 = $2; next }
$1 == "L" { if (cur) lis[$2] = 1; next }
$1 == "S" && !cur { prx[$2 " " $3] = $7; ptx[$2 " " $3] = $8; next }
$1 == "S" { n++; k = $2 " " $3; dr = $7; dt = $8
  if (k in prx) { if (dr >= prx[k]) dr -= prx[k]; if (dt >= ptx[k]) dt -= ptx[k] }
  if (dr + dt <= 0) next
  ph = $3; sub(/:[^:]*$/, "", ph); sub(/^\[/, "", ph); sub(/\]$/, "", ph); sub(/^::ffff:/, "", ph)
  ip = ph; sub(/%.*/, "", ip)
  lp = $2; sub(/.*:/, "", lp); pp = $3; sub(/.*:/, "", pp)
  if ($4 > 0) g = $4; else if ($5 == 0 && pp ~ /^(2049|20048|111|445|139|3260)$/) g = "k" pp
  else if ($6 ~ /\.service$/) g = "s" $6; else g = "u" $5
  if (!(g in gu)) gu[g] = ($5 in uname) ? uname[$5] : $5
  lan = private(ip)
  if (lan) { lr[g] += dr; lt[g] += dt; if (via(ph)) { sr += dr; st += dt } } else { pr[g] += dr; pt[g] += dt }
  inb = lp in lis; q = g SUBSEP ip SUBSEP (inb ? "-" : pp)
  qr[q] += dr; qt[q] += dt; ql[q] = lan; qd[q] = inb ? "i" : "o"
  seen[g] = 1; next }
END { if (!n || t0 == "" || t1 == "" || t1 <= t0) exit; d = t1 - t0
  printf "T %.0f %.0f\n", sr / d, st / d
  for (g in seen) tot[g] = pr[g] + pt[g] + lr[g] + lt[g]
  for (i = 1; i <= 24; i++) { b = ""; for (g in tot) if (!(g in sel) && (b == "" || tot[g] > tot[b])) b = g
    if (b == "") break; sel[b] = 1
    printf "P %s %.0f %.0f %.0f %.0f %.0f %s\n", b, tot[b] / d, pr[b] / d, pt[b] / d, lr[b] / d, lt[b] / d, (b in gu) ? gu[b] : "-" }
  for (q in qr) { split(q, qa, SUBSEP); g = qa[1]; if (!(g in sel)) continue; v = qr[q] + qt[q]
    if (v > v1[g]) { v3[g] = v2[g]; k3[g] = k2[g]; v2[g] = v1[g]; k2[g] = k1[g]; v1[g] = v; k1[g] = q }
    else if (v > v2[g]) { v3[g] = v2[g]; k3[g] = k2[g]; v2[g] = v; k2[g] = q }
    else if (v > v3[g]) { v3[g] = v; k3[g] = q } }
  for (g in sel) for (i = 1; i <= 3; i++) { q = i == 1 ? k1[g] : i == 2 ? k2[g] : k3[g]; if (q == "") continue
    split(q, qa, SUBSEP); printf "R %s %s %s %.0f %.0f %d %s\n", g, qa[2], qa[3], qr[q] / d, qt[q] / d, ql[q], qd[q]
    if ((qa[2] in hn) && !(qa[2] in named)) { named[qa[2]] = 1; printf "N %s %s\n", qa[2], hn[qa[2]] } } }' /proc/net/route "$f6" /proc/net/dev "$pf" "$hf" /proc/mounts -
}
snap() {
echo "@@HOST"; hostname 2>/dev/null
echo "@@OS"; ( . /etc/os-release 2>/dev/null && echo "$PRETTY_NAME" ) || uname -sr
echo "@@UPTIME"; cut -d' ' -f1 /proc/uptime 2>/dev/null
echo "@@NCPU"; nproc 2>/dev/null || grep -c ^processor /proc/cpuinfo 2>/dev/null
echo "@@LOAD"; cat /proc/loadavg 2>/dev/null
echo "@@CPU"; cpu_lines
echo "@@MEM"; grep -E '^(MemTotal|MemAvailable):' /proc/meminfo 2>/dev/null
echo "@@DISK"; df -kP / 2>/dev/null | tail -n 1
# Total bytes received / sent on physical-ish interfaces, with a timestamp.
echo "@@NET"; [ -n "$net0" ] && echo "$net0"; net_line
netsock=""; netpids=""
if [ -n "$hasss" ]; then
  sockcur=$(sock_sample)
  [ -n "$sockprev" ] && netsock=$(printf '%s\n@@CUR\n%s\n' "$sockprev" "$sockcur" | sock_report 2>/dev/null)
  sockprev=$sockcur
  echo "@@NETSOCK"; echo "$netsock"
  netpids=$(echo "$netsock" | awk '$1 == "P" && $2 ~ /^[0-9]+$/ {print $2}' | tr '\n' ',' | sed 's/,$//')
fi
pids=""
if command -v nvidia-smi >/dev/null 2>&1; then
  echo "@@GPU"
  nvidia-smi --query-gpu=index,uuid,name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw,power.limit --format=csv,noheader,nounits 2>&1
  apps=$(nvidia-smi --query-compute-apps=gpu_uuid,pid,used_memory --format=csv,noheader,nounits 2>/dev/null)
  echo "@@APPS"; echo "$apps"
  pids=$(echo "$apps" | awk -F', *' 'NF>=2 && $2 ~ /^[0-9]+$/ {print $2}' | sort -u | tr '\n' ',' | sed 's/,$//')
  ps_out=""; if [ -n "$pids" ]; then ps_out=$(ps -o pid=,user=,etimes=,pcpu=,rss=,args= -p "$pids" 2>/dev/null | cut -c1-600); fi
  echo "@@PS"; echo "$ps_out"
  # Container: nvidia-smi reports host PIDs we can't see; use the heuristic.
  [ -z "$ps_out" ] && pids=""
else
  echo "@@NOGPU"
fi
# Sample both rankings on every server, including hosts with GPU workloads.
top=$(ps -eo pid=,user=,etimes=,pcpu=,rss=,args= --sort=-pcpu 2>/dev/null | head -n 20 | cut -c1-600)
topmem=$(ps -eo pid=,user=,etimes=,pcpu=,rss=,args= --sort=-rss 2>/dev/null | head -n 20 | cut -c1-600)
echo "@@TOP"; echo "$top"
echo "@@TOPMEM"; echo "$topmem"
if [ -n "$netpids" ]; then
  echo "@@NETPS"; ps -o pid=,user=,etimes=,pcpu=,rss=,args= -p "$netpids" 2>/dev/null | cut -c1-600
fi
echo "@@CWD"
for p in $(echo "$pids,$netpids" | tr ',' ' ') $(printf '%s\n%s\n' "$top" "$topmem" | awk '{print $1}'); do
  d=$(readlink "/proc/$p/cwd" 2>/dev/null) && echo "$p $d"
done
echo "@@END"
}
"""#

    /// Single snapshot; samples CPU over 0.5 s.
    public static let source = prelude + "\n" + #"""
cpu_lines() {
  grep '^cpu ' /proc/stat 2>/dev/null; net0=$(net_line); [ -n "$hasss" ] && sockprev=$(sock_sample)
  sleep 0.5; grep '^cpu ' /proc/stat 2>/dev/null
}
"""# + "\n" + snapshotFunction + "\nsnap\n"

    /// Long-lived request loop; CPU usage is measured since the previous request.
    public static let loop = prelude + "\n" + #"""
prev=""; sockprev=""
cpu_lines() {
  cur=$(grep '^cpu ' /proc/stat 2>/dev/null)
  net0=""
  if [ -z "$prev" ]; then
    echo "$cur"; net0=$(net_line); [ -n "$hasss" ] && sockprev=$(sock_sample)
    sleep 0.3; cur=$(grep '^cpu ' /proc/stat 2>/dev/null)
  else
    echo "$prev"
  fi
  echo "$cur"
  prev=$cur
}
"""# + "\n" + snapshotFunction + "\n" + #"""
while read -r _; do snap </dev/null; done
"""#

    /// Remote command that runs `loop` while keeping stdin free for requests.
    /// The script travels base64-encoded inside single quotes so it survives
    /// any login shell (bash, zsh, fish) unmodified.
    public static var loopCommand: String {
        let b64 = Data(loop.utf8).base64EncodedString()
        return "sh -c 'eval \"$(echo \(b64) | base64 -d)\"'"
    }
}
