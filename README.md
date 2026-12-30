# OpenWrt Script Execution via SSH

`setup-router-home-iot-xbox.sh` configures an OpenWrt 25.12+ (DSA) router with three networks:

| Network | Subnet | Access |
| --- | --- | --- |
| HOME | `192.168.1.0/24` | Wi-Fi 2.4 GHz + 5 GHz, LAN1-LAN3 |
| IoT | `192.168.50.0/24` | Wi-Fi 2.4 GHz only, client isolation |
| Xbox | `192.168.51.0/24` (VLAN 21) | LAN4 only |

IoT and Xbox reach the internet and the Pi-hole DNS servers (`192.168.1.3`, `192.168.1.4`) only. They cannot reach HOME.

The Xbox reports NAT type **Open** with this setup, without UPnP or port forwards.

The script can run on a freshly reset router and can be re-run safely on an already configured one.

## Preparation

1. **Send the script to the OpenWrt router**

   Run **on your computer**:

   ```bash
   scp setup-router-home-iot-xbox.sh root@192.168.1.1:/root/
   ```

   If the file is in your `Downloads` folder:

   ```bash
   scp ~/Downloads/setup-router-home-iot-xbox.sh root@192.168.1.1:/root/
   ```

---

2. **Connect to the router**

   ```bash
   ssh root@192.168.1.1
   ```

---

3. **Confirm that the file was uploaded**

   ```sh
   ls -lh /root/setup-router-home-iot-xbox.sh
   ```

---

4. **Validate syntax before execution**

   ```sh
   sh -n /root/setup-router-home-iot-xbox.sh
   ```

   Expected output: none. If an error is returned, **do not execute the script**.

---

5. **Execute the script**

   ```sh
   WIFI_COUNTRY='BR' \
   HOME_SSID_2G='HOME-2G' \
   HOME_SSID_5G='HOME-5G' \
   IOT_SSID='HOME-IOT' \
   sh /root/setup-router-home-iot-xbox.sh
   ```

   The script prompts for the HOME and IoT Wi-Fi keys (8-63 characters) without echoing them. This keeps the keys out of the shell history.

   For non-interactive runs, export `HOME_WIFI_KEY` and `IOT_WIFI_KEY` instead. Without a terminal and without these variables, the script aborts.

   The script backs up configuration files before applying any changes. Backups are stored in:

   ```text
   /root/backup/
   ```

   If the script fails, it prints the restore commands for that backup.

---

6. **Back up the router off-device**

   `/root/backup/` is lost on a reset or sysupgrade. After the router works, save a full backup on your computer:

   ```bash
   ssh root@192.168.1.1 'sysupgrade -b -' > openwrt-backup-$(date +%F).tar.gz
   ```

   Restore it with LuCI (*System → Backup / Flash Firmware → Restore backup*) or with `sysupgrade -r <file>` on the router.

   The backup contains the Wi-Fi keys. **Do not commit it to this repository.**

---

7. **Options**

   All options are environment variables:

   | Variable | Default | Notes |
   | --- | --- | --- |
   | `HOME_WIFI_KEY` / `IOT_WIFI_KEY` | prompted | 8-63 characters |
   | `WIFI_COUNTRY` | current country of the 5 GHz radio | Required for 5 GHz channels/DFS. The script aborts if none is found. |
   | `HOME_SSID_2G` / `HOME_SSID_5G` / `IOT_SSID` | `HOME-2G` / `HOME-5G` / `HOME-IOT` | |
   | `HOME_ENCRYPTION` | `sae-mixed` | WPA2/WPA3 |
   | `IOT_ENCRYPTION` | `psk2` | Many IoT devices (ESP8266/ESP32) fail with WPA3/PMF. |
   | `HOME_RADIO_2G` / `HOME_RADIO_5G` | auto-detected | Detected from `wireless.<radio>.band`. |
   | `IOT_RADIO` | `HOME_RADIO_2G` | Must be a 2.4 GHz radio. |
   | `ALLOW_HOME_TO_IOT` / `ALLOW_HOME_TO_XBOX` | `0` | `1` lets HOME open connections to IoT/Xbox. |
   | `LAN_PORT_1..3` / `XBOX_PORT` | `lan1..3` / `lan4` | DSA port names |
   | `SQM_ENABLED` | `1` | `0` installs SQM disabled, to measure without it. |
   | `SQM_UPLOAD` | `105000` | kbit/s, ~92% of the measured 114 Mbps uplink |
   | `SQM_DOWNLOAD` | `0` | kbit/s, `0` = download not shaped |
   | `SQM_INTERFACE` | `pppoe-wan` for PPPoE, else `network.wan.device` | |

   Radio numbering differs per device. On the Dynalink DL-WRX36, `radio0` is 5 GHz and `radio1` is 2.4 GHz. The script aborts if an override points to a radio on the wrong band.

---

8. **What the script changes on Wi-Fi**

   * It enables the radios it uses. Fresh OpenWrt ships them disabled.
   * It sets the country code on those radios.
   * It deletes the default `default_radioN` interfaces. These are an open `OpenWrt` SSID on the HOME network.

---

9. **IPv6**

   * **WAN:** not touched. The router keeps IPv6 from the ISP if the ISP provides it.
   * **HOME:** IPv6 enabled (RA + DHCPv6). The router does not advertise itself as an IPv6 DNS server, so the Pi-holes remain the only resolvers.
   * **IoT / Xbox:** IPv6 disabled. The firewall drops IPv6 from these networks.

---

10. **Performance and SQM**

   * **Packet steering:** all CPUs (`network.globals.packet_steering=2`).
   * **Flow offloading:** disabled (software and hardware). Offloading bypasses the qdisc and breaks SQM.
   * **SQM:** the script installs `sqm-scripts` and `luci-app-sqm` with `apk` and creates the queue `sqm.wan`. The router needs internet for this step. Without internet, the script skips SQM and continues.

   SQM settings: CAKE with `piece_of_cake.qos`, link layer `ethernet` with overhead `44`, and NAT-aware per-host fairness (`nat dual-srchost` / `nat dual-dsthost`).

   SQM is **enabled** by default, with values tuned on a 1000/100 Mbps link (908 / 114 Mbps measured) with the [Waveform bufferbloat test](https://www.waveform.com/tools/bufferbloat):

   | Setup | Grade | Download | Upload |
   | --- | --- | --- | --- |
   | No SQM | A | 908.8 Mbps, +0 ms | 114.2 Mbps, +8 ms |
   | SQM upload `92000` | A+ | 907.4 Mbps, +1 ms | 83.6 Mbps, +0 ms |
   | SQM upload `105000` (4 runs) | A / A+ | 900-925 Mbps, +3 to +7 ms | 96-98 Mbps, +0 ms |
   | SQM upload `105000` + download `850000` (2 runs) | A+ | 357-449 Mbps, +0 ms | 97-99 Mbps, +0 to +1 ms |

   Download is not shaped. Unshaped, it only adds +3 to +7 ms. Shaped at `850000`, the IPQ8074 (DL-WRX36) delivers only 357-449 Mbps. No core saturated during that test (`mpstat`: `%soft` at most ~66% per core), so the limit is probably lock contention on the single CAKE instance on `ifb4wan`, not raw CPU.

   To re-tune on a different link:

   1. Run the script with `SQM_ENABLED=0`, then run the bufferbloat test. Note the speeds and the latency under load.
   2. Enable SQM:

      ```sh
      uci set sqm.wan.enabled=1
      uci commit sqm
      /etc/init.d/sqm restart
      ```

   3. Run the test again. Upload latency under load should drop.
   4. If the download latency under load rose by more than ~10-15 ms in step 1, try shaping the download too. Compare the measured download with the configured value: on the DL-WRX36, `850000` delivered less than half of it.

      ```sh
      uci set sqm.wan.download=850000
      uci commit sqm
      /etc/init.d/sqm restart
      ```

   Base `SQM_UPLOAD` on the **measured** upload, not the contracted one: ~90-92% of it. To change it later: `uci set sqm.wan.upload=<kbit/s>; uci commit sqm; /etc/init.d/sqm restart`.

   `/etc/init.d/sqm restart` may print `Cannot find specified qdisc` for `ingress`. This is harmless: with download `0` there is no ingress qdisc to remove.

   If you configure PPPoE after running the script, set `uci set sqm.wan.interface=pppoe-wan`.

---

11. **Connection Warning**

   Perform this procedure while connected via an Ethernet cable to one of the following ports:

   * LAN1
   * LAN2
   * LAN3

   **Do not use LAN4/Xbox to manage the router.** LAN4 is dedicated to the Xbox network.

---

## Pi-hole Requirement

Queries from IoT and Xbox reach the Pi-holes with source addresses in `192.168.50.0/24` and `192.168.51.0/24`. By default, Pi-hole answers only local requests and refuses these.

On **both** Pi-holes, set **Settings → DNS → Permit all origins**. The OpenWrt firewall already limits who can reach them.

---

## Allowing IoT to Reach a HOME Server

`allow-iot-to-port` is a template, not a ready script. It opens one hole in the IoT isolation: IoT devices may reach **one** HOME host (`192.168.1.2`) on **one** TCP port. Typical uses are Home Assistant (`8123`) or an MQTT broker (`1883`, or `8883` with TLS).

Replace both `<port>` with the real port, then paste the commands into the router shell. Each run creates a new rule, so running it twice duplicates the rule.

---

## DNS Redirect Validation

IoT and Xbox clients with a hardcoded DNS server (for example `8.8.8.8`) are **redirected** to the Pi-hole. Their queries are not dropped.

The flow of a query to `8.8.8.8:53` is:

1. The chain `iot_xbox_dns_redirect` (prerouting, priority `dstnat`) rewrites the destination to `192.168.1.3:53`. This chain comes from the drop-in `/etc/nftables.d/91-iot-xbox-dns-redirect.nft`.
2. The firewall rule `Allow-IoT-DNS-192.168.1.3` (or `Allow-Xbox-DNS-192.168.1.3`) accepts the redirected query.
3. Conntrack reverses the change on the reply. The client sees the answer as coming from `8.8.8.8`.

Queries sent directly to `192.168.1.3` or `192.168.1.4` are not redirected. Queries to the router itself (`192.168.50.1:53`, `192.168.51.1:53`) are redirected too.

After running the script, first confirm that the redirect chain was created.

1. **Verify DNAT rules**

   ```sh
   nft list chain inet fw4 iot_xbox_dns_redirect
   ```

   Also check:

   ```sh
   fw4 print | grep -E -A5 -B5 'Redirect-(IoT|Xbox)-DNS'
   ```

   Four rules must exist: UDP and TCP for IoT, and UDP and TCP for Xbox. All of them target `dnat ip to 192.168.1.3:53`.

---

2. **Verify IoT VLAN firewall**

   ```sh
   nft list chain inet fw4 forward_iot
   ```

   Look for rules related to:

   ```text
   dport 53      # DNS to the Pi-holes (accept)
   dport 853     # DNS-over-TLS to WAN (reject)
   ```

---

3. **Verify Xbox VLAN firewall**

   ```sh
   nft list chain inet fw4 forward_xbox
   ```

   Look for rules related to:

   ```text
   dport 53      # DNS to the Pi-holes (accept)
   dport 853     # DNS-over-TLS to WAN (reject)
   ```

---

4. **Test static DNS configuration — IoT**

   This test must be executed **from a device connected to the IoT network**, not directly from the router.

   Configure the device to manually use a static DNS server, such as:

   ```text
   8.8.8.8
   ```

   Then execute:

   ```sh
   nslookup openwrt.org 8.8.8.8
   ```

   Repeat with:

   ```sh
   nslookup openwrt.org 1.1.1.1
   ```

   And:

   ```sh
   nslookup openwrt.org 9.9.9.9
   ```

   ### Expected Result

   All three queries should complete successfully. The device must not return an error simply because it uses an external/static DNS server. The queries must appear in the query log of the Pi-hole at `192.168.1.3`.

   ```mermaid
   graph TD
       IoT[IoT Device] -->|DNS Request: 8.8.8.8:53| OpenWrt[OpenWrt Router]
       OpenWrt -->|DNAT Interception| PiHole[Local Pi-hole: 192.168.1.3:53]
   ```

---

5. **Test static DNS configuration — Xbox**

   From a device on the Xbox VLAN, execute:

   ```sh
   nslookup xbox.com 8.8.8.8
   ```

   Then:

   ```sh
   nslookup xbox.com 1.1.1.1
   ```

   And:

   ```sh
   nslookup xbox.com 9.9.9.9
   ```

   Also validate directly against the local Pi-hole instances:

   ```sh
   nslookup xbox.com 192.168.1.3
   ```

   ```sh
   nslookup xbox.com 192.168.1.4
   ```

   ### Expected Result

   All DNS tests must resolve correctly. Specifically, manual DNS servers such as `8.8.8.8`, `1.1.1.1`, and `9.9.9.9` should continue to function seamlessly via interception.

---

6. **Confirm redirection using tcpdump**

   While executing queries on the IoT network, capture traffic on the router:

   ```sh
   tcpdump -ni br-iot 'udp port 53 or tcp port 53'
   ```

   For the Xbox VLAN (VLAN 21 by default):

   ```sh
   tcpdump -ni br-lan.21 'udp port 53 or tcp port 53'
   ```

   Re-run a DNS query on the client device while monitoring traffic.

---

7. **Verify nftables counters**

   The redirect chain has no counters. Check the counters of the forward rules instead. A redirected query is counted by the rule that accepts DNS to `192.168.1.3`.

   ```sh
   nft list chain inet fw4 forward_iot
   ```

   ```sh
   nft list chain inet fw4 forward_xbox
   ```

   The counters for the DNS rules should increase as queries are made.

---

8. **Test DNS resolution directly on Pi-hole instances**

   From the router command line:

   ```sh
   nslookup openwrt.org 192.168.1.3
   ```

   ```sh
   nslookup openwrt.org 192.168.1.4
   ```

   Both servers must reply.

---

9. **Target Architecture**

   The resulting network flow operates as follows:

   ```mermaid
   graph TD
       Internet[Internet] --- OpenWrt["OpenWrt Firewall (fw4)"]
       
       subgraph Subnets ["Internal Networks"]
           IoT["VLAN IoT<br/>192.168.50.0/24"]
           Xbox["VLAN Xbox<br/>192.168.51.0/24"]
       end

       OpenWrt --- Subnets

       IoT -->|"Static DNS (e.g., 8.8.8.8)"| DNAT["DNAT Port 53"]
       Xbox -->|"Static DNS (e.g., 1.1.1.1)"| DNAT

       DNAT --> PiHole["Local Pi-hole Servers<br/>192.168.1.3<br/>192.168.1.4"]
   ```

   > **Key Takeaway:** A manually configured static DNS on a client device must not result in blocked queries or errors. OpenWrt intercepts IPv4 queries on port 53 and forwards them to the local Pi-hole DNS instances.

---

10. **Known Limits**

   * **Single redirect target:** redirected queries all go to `192.168.1.3`. If it is down, clients with a hardcoded DNS cannot resolve names. DHCP clients still have `192.168.1.4`.
   * **Existing connections:** a conntrack entry created before the firewall loaded is not redirected until it expires (about 30-180 s for UDP).
   * **IPv6 DNS:** hardcoded IPv6 DNS servers are dropped, not redirected, because IPv6 is disabled on IoT/Xbox. Clients fall back to IPv4.

---

11. **DNS-over-TLS (DoT) Handling**

   DNS-over-TLS utilizes the following ports:

   ```text
   853/TCP
   853/UDP
   ```

   These encrypted connections to the internet are rejected. Most devices then fall back to port 53, which is redirected. DoT to HOME is already blocked by the zone policy. Verify with:

   ```sh
   nft list chain inet fw4 forward_iot
   ```

   And:

   ```sh
   nft list chain inet fw4 forward_xbox
   ```

   Look for rules matching `dport 853`.

---

12. **DNS-over-HTTPS (DoH) Handling**

   The current script **does not block DoH over HTTPS/443**. A device with built-in DoH bypasses the Pi-hole.

   The static DNS test scenario covers:
   * Traditional DNS over UDP/53
   * Traditional DNS over TCP/53
   * DNAT redirection to Pi-hole
   * Manually configured external DNS servers

   It does not intercept or block DoH over HTTPS/443.

---

13. **Information to Collect for Troubleshooting**

   If issues arise, collect and provide the output of these commands:

   ```sh
   nft list chain inet fw4 iot_xbox_dns_redirect
   ```

   ```sh
   nft list chain inet fw4 forward_iot
   ```

   ```sh
   nft list chain inet fw4 forward_xbox
   ```

   ```sh
   fw4 print | grep -E -A10 -B10 'Redirect-(IoT|Xbox)-DNS'
   ```

   And capture packets during a static DNS request:

   ```sh
   tcpdump -ni br-iot 'udp port 53 or tcp port 53'
   ```

   or:

   ```sh
   tcpdump -ni br-lan.21 'udp port 53 or tcp port 53'
   ```

   This helps verify whether outbound requests (`client -> external DNS:53`) are being correctly transformed into `client -> local Pi-hole:53` without triggering a `REJECT` or `DROP`.

   If queries reach the Pi-hole but get no answer, check the [Pi-hole Requirement](#pi-hole-requirement).
