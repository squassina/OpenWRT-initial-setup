#!/bin/sh
# Runs the scripts inside a real OpenWrt userland (uci, netifd, fw4, BusyBox).
# Needs Docker. Usage: sh test.sh
set -eu
cd "$(dirname "$0")"
SETUP=setup-router-home-iot-xbox.sh

if awk '/^wait_for\(\)/{f=1} !f && /^[^#]*(^|[; \t])sleep /{print FILENAME":"FNR": "$0; bad=1} /^}/{f=0} END{exit !bad}' "$SETUP"; then
    echo "FAIL: a fixed sleep hides an ordering problem. Poll the real condition, as wait_for does." >&2
    exit 1
fi
if grep -nE '^[^#]*src_dip' "$SETUP"; then
    echo "FAIL: fw4 rejects src_dip with several negated addresses. Put DNS redirects in the nftables drop-in." >&2
    exit 1
fi
git check-ignore -q openwrt-backup-2027-01-01.tar.gz || {
    echo "FAIL: router backups contain the Wi-Fi keys. Keep openwrt-backup-*.tar.gz in .gitignore." >&2
    exit 1
}

NAME="openwrt-test-$$"
trap 'docker rm -f "$NAME" >/dev/null 2>&1' EXIT
docker run -d --name "$NAME" --cap-add NET_ADMIN --cap-add NET_RAW \
    openwrt/rootfs:x86-64-25.12.0 /sbin/init >/dev/null
docker cp "$SETUP" "$NAME:/root/setup"
docker cp allow-iot-to-port "$NAME:/root/allow"

docker exec -i "$NAME" sh -s <<'EOF'
set -eu
fail() { echo "FAIL: $*"; tail -40 /tmp/out; exit 1; }
ok() { echo "ok: $*"; }
run() { PATH="/tmp/stub:$PATH" HOME_WIFI_KEY=testtest1 IOT_WIFI_KEY=testtest2 WIFI_COUNTRY=BR "$@" >/tmp/out 2>&1 </dev/null; }
has() { grep -qF -- "$1" /tmp/out; }
DROPIN=/etc/nftables.d/91-iot-xbox-dns-redirect.nft

tries=30
until ubus call network.interface.lan status >/dev/null 2>&1; do
    tries=$((tries - 1)); [ "$tries" -gt 0 ] || { echo "FAIL: container did not boot"; exit 1; }
    sleep 1
done
# The container has no switch ports, radios, Pi-holes or SQM: fake only those.
# The peers stay down, so the ports have no link, like unplugged ones.
for p in lan1 lan2 lan3 lan4; do ip link add "$p" type veth peer name "$p-peer"; done
cat > /etc/config/wireless <<'W'
config wifi-device 'radio0'
	option band '5g'
config wifi-device 'radio1'
	option band '2g'
W
mkdir -p /tmp/stub
for c in nslookup apk; do printf '#!/bin/sh\nexit 1\n' > "/tmp/stub/$c"; done
printf '#!/bin/sh\n' > /tmp/stub/wifi
chmod +x /tmp/stub/*

cp -r /etc/config /tmp/before
run env XBOX_PORT=lan1 sh /root/setup && fail "duplicate port accepted"
has "'lan1' is assigned twice" || fail "duplicate port: wrong error"
(cd /etc/config && md5sum *) | (cd /tmp/before && md5sum -c -s) || fail "duplicate port: config changed"
ok "duplicate port is rejected before any change"

echo 'bogus' > /etc/nftables.d/zz-bad.nft
run sh /root/setup && fail "bad ruleset accepted"
has "Firewall changes were discarded" || fail "bad ruleset: wrong error"
cmp /etc/config/firewall /tmp/before/firewall || fail "bad ruleset was committed"
[ -z "$(uci changes firewall)" ] || fail "bad ruleset left staged"
[ ! -e "$DROPIN" ] || fail "bad ruleset left the drop-in"
rm /etc/nftables.d/zz-bad.nft
ok "bad ruleset is not saved"

run sh /root/setup || fail "setup failed"
has "CONFIGURATION COMPLETE" || fail "setup did not complete"
has "no DNS answer from: 192.168.1.3 192.168.1.4" || fail "dead Pi-holes not reported"
ok "setup completes"

uci export firewall > /tmp/fw1; cp "$DROPIN" /tmp/dropin1
run sh /root/setup || fail "re-run failed"
uci export firewall | cmp - /tmp/fw1 || fail "re-run changed the firewall"
ok "re-run is idempotent"

echo 'bogus' > /etc/nftables.d/zz-bad.nft
run sh /root/setup && fail "bad ruleset accepted on re-run"
cmp "$DROPIN" /tmp/dropin1 || fail "previous drop-in not restored"
rm /etc/nftables.d/zz-bad.nft
ok "previous drop-in is restored"

for bad in '' '<port>' 0 65536 99999999999999999999 '80 81'; do
    run sh /root/allow "$bad" && fail "port '$bad' accepted"
done
run sh /root/allow 8123 && run sh /root/allow 8123 || fail "valid port rejected"
[ "$(nft list chain inet fw4 forward_iot | grep -c Allow-IoT-to-8123)" = 1 ] || fail "expected one 8123 rule"
run sh /root/setup || fail "setup rejects the single-port exception"
ok "allow-iot-to-port validates and does not duplicate"

uci set firewall.leak=forwarding; uci set firewall.leak.src=iot; uci set firewall.leak.dest=lan; uci commit firewall
run sh /root/setup && fail "iot -> lan forwarding accepted"
has "Zone 'iot' can reach all of HOME" || fail "leak: wrong error"
uci delete firewall.leak; uci commit firewall
ok "broken IoT isolation fails"

printf '#!/bin/sh\n[ "$1" = firewall ] && { nft delete chain inet fw4 iot_xbox_dns_redirect; exit 0; }\nexec /etc/init.d/"$1" "$2"\n' > /tmp/stub/service
chmod +x /tmp/stub/service
run sh /root/setup && fail "missing DNS redirect accepted"
has "DNS redirect is not active" || fail "missing redirect: wrong error"
has "CONFIGURATION COMPLETE" && fail "missing redirect reported as complete"
rm /tmp/stub/service
ok "missing DNS redirect fails"

printf '#!/bin/sh\n' > /etc/init.d/sqm; chmod +x /etc/init.d/sqm; : > /etc/config/sqm
run env LAN_PORT_1=lan4 XBOX_PORT=lan1 sh /root/setup || fail "swapped ports failed"
has "enabled but NOT active" || fail "dead SQM reported as active"
has "Do not administer the router through lan1." || fail "warning names the wrong port"
printf '#!/bin/sh\necho qdisc cake\n' > /tmp/stub/tc; chmod +x /tmp/stub/tc
run sh /root/setup || fail "setup with SQM failed"
has "SQM (active)" || fail "live SQM not reported"
ok "SQM status and port warnings are real"
EOF
