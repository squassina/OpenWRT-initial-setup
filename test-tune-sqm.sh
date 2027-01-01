#!/bin/sh
# Runs tune-sqm.sh against real uci in an OpenWrt container and a simulated
# link: 900/114 Mbps, upload bloats above 105 Mbps. Needs Docker.
# Usage: sh test-tune-sqm.sh
set -eu
cd "$(dirname "$0")"

# Independent groups, each with its own container, run at the same time.
if [ $# -eq 0 ]; then
    sh "$0" rates & a=$!
    sh "$0" failures & b=$!
    sh "$0" iperf & c=$!
    sh "$0" software & d=$!
    sh "$0" hardware & e=$!
    rc=0
    for p in $a $b $c $d $e; do wait "$p" || rc=1; done
    exit $rc
fi

T="$(mktemp -d)"
NAME="openwrt-tune-$1-$$"
trap 'docker rm -f "$NAME" >/dev/null 2>&1; rm -rf "$T"' EXIT
docker run -d --name "$NAME" openwrt/rootfs:x86-64-25.12.0 sleep 600 >/dev/null

docker exec -i "$NAME" sh -s <<'EOF'
mkdir -p /tmp/.uci
cat > /etc/config/sqm <<'C'
config queue 'wan'
	option enabled '1'
	option interface 'wan0'
	option upload '90000'
	option download '0'
C
printf "config defaults\n" > /etc/config/firewall
# Without /tmp/has-hw, falls back to software like the real fw4.
cat > /etc/init.d/firewall <<'C'
#!/bin/sh
sw=$(uci -q get firewall.@defaults[0].flow_offloading); hw=$(uci -q get firewall.@defaults[0].flow_offloading_hw)
[ -e /tmp/has-hw ] || hw=0
echo "${sw:-0} ${hw:-0}" > /tmp/offload
C
cat > /usr/sbin/nft <<'C'
#!/bin/sh
read -r sw hw < /tmp/offload
echo "table inet fw4 {"
[ "$sw" = 0 ] || echo "flowtable ft {"
[ "$hw" = 0 ] || echo "flags offload;"
C
# Records what SQM would apply, and shows it the way tc does.
cat > /etc/init.d/sqm <<'C'
#!/bin/sh
[ ! -e /tmp/sqm-broken ] || exit 0
echo "$(uci get sqm.wan.enabled) $(uci get sqm.wan.upload) $(uci get sqm.wan.download)" > /tmp/applied
C
cat > /sbin/tc <<'C'
#!/bin/sh
read -r on up down < /tmp/applied
[ "$on" = 1 ] || exit 0
[ "$up" = 0 ] || echo "qdisc cake 8001: dev wan0 root refcnt 2"
[ "$down" = 0 ] || echo "qdisc cake 8002: dev ifb4wan0 root refcnt 2"
C
chmod +x /etc/init.d/sqm /etc/init.d/firewall /sbin/tc /usr/sbin/nft; /etc/init.d/sqm restart; /etc/init.d/firewall reload
EOF

mkdir "$T/bin"
cat > "$T/bin/ssh" <<'E2'
#!/bin/sh
for cmd; do :; done
case "$*" in *"-O exit"*) exit 0 ;; esac
case "$cmd" in
    *"/proc/stat"*) printf 'cpu0 0 0 0 0 0 0 0 0\ncpu0 60 0 0 40 0 0 0 0\n' ;;
    *) docker exec "$NAME" sh -c "$cmd"; rc=$?
       case "$cmd" in *"sqm restart"*) docker exec "$NAME" cat /tmp/applied /tmp/offload | tr '\n' ' ' > "$T/applied" ;; esac
       exit $rc ;;
esac
E2
# Direction of the load = the last curl call; the idle ping is the 10-packet one.
cat > "$T/bin/curl" <<'E2'
#!/bin/sh
case "$*" in *POST*) echo up ;; *) echo down ;; esac > "$T/dir.$$"; mv "$T/dir.$$" "$T/dir"
case "$*" in *iperf3serverlist*) cat "$T/list"; exit ;; esac
[ ! -e "$T/refuse" ] || exit 22
E2
# Ports below 5203 are busy.
cat > "$T/bin/iperf3" <<'E2'
#!/bin/sh
case "$*" in
    *slow.example*) echo "[SUM] 0.00-2.00 sec 9 MBytes 9000 Kbits/sec receiver"; exit ;;
    *upload-only.example*-R*) echo "iperf3: error - unable to connect"; exit 1 ;;
    *"-f k"*) echo "[SUM] 0.00-2.00 sec 99 MBytes 99000 Kbits/sec receiver" ;;
esac
case "$*" in *-R*) echo down ;; *) echo up ;; esac > "$T/dir"
case "$*" in *"-p 5201"* | *"-p 5202"*) echo "iperf3: error - the server is busy running a test. try again later"; exit 1 ;; esac
E2
cat > "$T/bin/ping" <<'E2'
#!/bin/sh
ms=10
case "$*" in *far.example*) ms=250 ;; *good.example*) ms=20 ;; *dead.example*) exit 1 ;; *"-c 10 "* | *"-c 3 "*) ;; *)
    /bin/sleep 0.05
    read -r on up down sw hw < "$T/applied"; read -r dir < "$T/dir"
    if [ "$hw" = 1 ]; then ms=$((10 + HW_BLOAT))
    elif [ "$dir" = up ]; then
        if [ "$on" = 0 ] || [ "$up" -gt 105000 ]; then ms=40; fi
    elif [ "$on" = 0 ] || [ "$down" = 0 ] || [ "$down" -gt 800000 ]; then ms=$((10 + DOWN_BLOAT)); fi ;;
esac
echo "64 bytes from x: icmp_seq=1 ttl=57 time=$ms.0 ms"
echo "64 bytes from x: icmp_seq=2 ttl=57 time=$ms.0 ms"
E2
# Each call is one second later, with the bytes of the simulated link.
# The router CPU shapes at most SHAPE_MAX without software offloading.
cat > "$T/bin/ip" <<'E2'
#!/bin/sh
case "$1" in route) echo "1.1.1.1 via 192.168.1.1 dev none0 src 192.168.1.9"; exit ;; esac
read -r t < "$T/time"; t=$((t + 1)); echo "$t" > "$T/time"
read -r on up down sw hw < "$T/applied"
tx=114000; rx=900000
if [ "$on" = 1 ]; then
    [ "$up" = 0 ] || [ "$up" -ge 114000 ] || tx=$up
    [ "$down" = 0 ] || rx=$down
    if [ "$down" != 0 ] && [ "$sw" = 0 ] && [ "$rx" -gt "$SHAPE_MAX" ]; then rx=$SHAPE_MAX; fi
fi
echo "    RX:  bytes packets"; echo "    $((t * rx * 125)) 0"
echo "    TX:  bytes packets"; echo "    $((t * tx * 125)) 0"
E2
echo 0 > "$T/time"
cat > "$T/bin/date" <<'E2'
#!/bin/sh
# Seconds run a billion times faster, so that every load ends at once.
case "$1" in *N) cat "$T/time" ;; *) exec /bin/date +%s%N ;; esac
E2
printf '#!/bin/sh\n' > "$T/bin/sleep"
chmod +x "$T"/bin/*
export T NAME DOWN_BLOAT=3 HW_BLOAT=50 SHAPE_MAX=900000 LOAD_SECONDS=5 RETRY_SECONDS=0

fail() { echo "FAIL: $*"; tail -40 "$T/out"; exit 1; }
has() { grep -qF -- "$1" "$T/out"; }
tune() { echo "${ANSWER:-y}" | PATH="$T/bin:$PATH" sh tune-sqm.sh > "$T/out" 2>&1; }
restored() {
    [ -z "$(docker exec "$NAME" uci changes sqm)" ] || fail "$1: left unsaved changes"
    [ "$(docker exec "$NAME" cat /tmp/applied)" = "$2" ] || fail "$1: saved SQM settings not restored"
    [ -z "$(docker exec "$NAME" uci changes firewall)" ] || fail "$1: left unsaved firewall changes"
    [ "$(docker exec "$NAME" cat /tmp/offload)" = "${3:-0 0}" ] || fail "$1: saved offloading not restored"
}

has_recommended() { has "Recommended: $1" || fail "expected: $1"; }
save() { docker exec "$NAME" sh -c 'uci set sqm.wan.upload=104900; uci commit sqm; /etc/init.d/sqm restart'; }

case "$1" in
rates)
ANSWER=n tune && fail "ran without consent"
has "Nothing was changed" || fail "consent: wrong message"
echo "ok: asks before loading the link"

tune || fail "tuning failed"
# 92% of 114000 is the fastest step that does not bloat.
has "Recommended: SQM_UPLOAD=104900 SQM_DOWNLOAD=0" || fail "wrong upload"
has "Skipped: without shaping" || fail "download sweep not skipped"
restored "normal run" "1 90000 0"
echo "ok: finds the upload rate, skips download shaping, restores SQM"

save
tune || fail "second tuning failed"
has "Keep the current setting" || fail "replaced an equal setting"
echo "ok: keeps a setting that is already the best"

DOWN_BLOAT=50 tune || fail "tuning with download bloat failed"
has "Recommended: SQM_UPLOAD=104900 SQM_DOWNLOAD=765000" || fail "wrong download"
restored "download run" "1 104900 0"
echo "ok: shapes a download that bloats"
;;

software)
save
DOWN_BLOAT=50 SHAPE_MAX=400000 tune || fail "software offloading run failed"
has "off+hw: not supported by this router, skipped." || fail "missing hardware offloading not detected"
has_recommended "SQM_UPLOAD=104900 SQM_DOWNLOAD=765000, flow offloading: sw"
has "flow_offloading=1" || fail "no command to save the offloading"
restored "software offloading run" "1 104900 0"
echo "ok: software offloading wins when it lets the CPU shape faster"
;;

hardware)
save
docker exec "$NAME" touch /tmp/has-hw
HW_BLOAT=0 tune || fail "hardware offloading run failed"
has_recommended "SQM_ENABLED=0, flow offloading: hw"
restored "hardware offloading run" "1 104900 0"
HW_BLOAT=50 tune || fail "bloated hardware offloading run failed"
has "Keep the current setting" || fail "hardware offloading accepted with high latency"
echo "ok: hardware offloading wins only without added latency"

docker exec "$NAME" sh -c 'uci set firewall.@defaults[0].flow_offloading=1; uci commit firewall; /etc/init.d/firewall reload; uci set firewall.@defaults[0].x=1'
tune && fail "overwrote unsaved firewall changes"
has "unsaved firewall changes" || fail "unsaved firewall: wrong error"
docker exec "$NAME" uci revert firewall
ANSWER=n tune && fail "ran without consent"
has "current setting: 104900/0+sw" || fail "saved offloading not detected"
echo "ok: detects saved and unsaved offloading settings"
;;

failures)
save
: > "$T/refuse"
tune && fail "accepted a refusing server"
has "keeps refusing requests" || fail "refused: wrong error"
restored "refused run" "1 104900 0"
rm "$T/refuse"
echo "ok: a refusing test server aborts and restores SQM"

docker exec "$NAME" touch /tmp/sqm-broken
tune && fail "accepted settings that were not applied"
has "SQM did not apply 'off'" || fail "not applied: wrong error"
docker exec "$NAME" rm /tmp/sqm-broken
echo "ok: detects settings that SQM did not apply"

docker exec "$NAME" uci set sqm.wan.upload=1
tune && fail "overwrote unsaved changes"
has "unsaved sqm changes" || fail "unsaved: wrong error"
[ -n "$(docker exec "$NAME" uci changes sqm)" ] || fail "discarded the user's unsaved changes"
docker exec "$NAME" uci revert sqm
echo "ok: does not touch unsaved changes"

ROUTER=10.0.0.1 tune && fail "accepted traffic through another router"
has "does not go through 10.0.0.1" || fail "route: wrong error"
echo "ok: rejects a computer that is not behind the router"
;;

iperf)
save
: > "$T/refuse"
IPERF_SERVER=test.example:5201-5204 tune || fail "iperf3 run failed"
has "Trying port 5203" || fail "busy port not skipped"
has "Keep the current setting" || fail "iperf3: wrong result"
IPERF_SERVER=test.example:5201-5202 tune && fail "accepted a busy server"
has "server is busy" || fail "busy server: wrong error"
restored "busy run" "1 104900 0"
echo "ok: iperf3 replaces curl and skips busy ports"

cat > "$T/list" <<'E2'
[ { "IP/HOST": "far.example", "PORT": "5203", "OPTIONS": "-R", "GB/S": "10" },
  { "IP/HOST": "dead.example", "PORT": "5203", "OPTIONS": "-R", "GB/S": "10" },
  { "IP/HOST": "slow.example", "PORT": "5203", "OPTIONS": "-R,-u", "GB/S": "" },
  { "IP/HOST": "upload-only.example", "PORT": "5203", "OPTIONS": "-R", "GB/S": "" },
  { "IP/HOST": "$(touch pwned)", "PORT": "5203", "OPTIONS": "-R", "GB/S": "" },
  { "IP/HOST": "-evil.example", "PORT": "5203", "OPTIONS": "-R", "GB/S": "" },
  {
    "IP/HOST": "good.example",
    "PORT": "5201-5209", "OPTIONS": "-R", "GB/S": "10" } ]
E2
IPERF_SERVER=auto tune || fail "automatic server failed"
has "Using iperf3 server good.example:5201-5209, latency 20 ms" || fail "wrong server"
if has dead.example || has evil || has touch; then fail "used a bad list entry"; fi
echo "ok: finds the nearest server that works"

: > "$T/list"
IPERF_SERVER=auto tune && fail "accepted an empty list"
has "Could not read the server list" || fail "empty list: wrong error"
restored "empty list" "1 104900 0"
echo "ok: a missing server list aborts"
;;
esac
