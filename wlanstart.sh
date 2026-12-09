#!/bin/bash -e

# Check if running in privileged mode
if [ ! -w "/sys" ] ; then
    echo "[Error] Not running in privileged mode."
    exit 1
fi

# Default values
true ${INTERFACE:=wlan0}
true ${SUBNET:=192.168.254.0}
true ${AP_ADDR:=192.168.254.1}
true ${SSID:=docker-ap}
true ${CHANNEL:=11}
true ${WPA_PASSPHRASE:=passw0rd}
true ${HW_MODE:=g}
true ${DRIVER:=nl80211}
true ${HT_CAPAB:=[HT40-][SHORT-GI-20][SHORT-GI-40]}
true ${MODE:=host}
true ${AP_ISOLATE:=0}
: ${APP_DOMAIN:?APP_DOMAIN must be set}
: ${APP_PORTS:?APP_PORTS must be set}

# Attach interface to container in guest mode
if [ "$MODE" == "guest"  ]; then
    echo "Attaching interface to container"

    CONTAINER_ID=$(cat /proc/self/cgroup | grep -o  -e "/docker/.*" | head -n 1| sed "s/\/docker\/\(.*\)/\\1/")
    CONTAINER_PID=$(docker inspect -f '{{.State.Pid}}' ${CONTAINER_ID})
    CONTAINER_IMAGE=$(docker inspect -f '{{.Config.Image}}' ${CONTAINER_ID})

    docker run -t --privileged --net=host --pid=host --rm --entrypoint /bin/sh ${CONTAINER_IMAGE} -c "
        PHY=\$(echo phy\$(iw dev ${INTERFACE} info | grep wiphy | tr ' ' '\n' | tail -n 1))
        iw phy \$PHY set netns ${CONTAINER_PID}
    "

    ip link set ${INTERFACE} name wlan0

    INTERFACE=wlan0
fi

ISOLATE_LINE=""
if [ "${AP_ISOLATE}" = "1" ] ; then
    ISOLATE_LINE="ap_isolate=1"
fi

if [ ! -f "/etc/hostapd.conf" ] ; then
    cat > "/etc/hostapd.conf" <<EOF
interface=${INTERFACE}
driver=${DRIVER}
ssid=${SSID}
hw_mode=${HW_MODE}
channel=${CHANNEL}
wpa=2
wpa_passphrase=${WPA_PASSPHRASE}
wpa_key_mgmt=WPA-PSK
wpa_pairwise=CCMP
rsn_pairwise=CCMP
wpa_ptk_rekey=600
ieee80211n=1
ht_capab=${HT_CAPAB}
wmm_enabled=1
${ISOLATE_LINE}
max_num_sta=30
EOF

fi

# unblock wlan
rfkill unblock wlan

echo "Setting interface ${INTERFACE}"

# Setup interface
ip link set ${INTERFACE} up
ip addr flush dev ${INTERFACE}
ip addr add ${AP_ADDR}/24 dev ${INTERFACE}

# NAT settings
echo "NAT settings ip_dynaddr, ip_forward"

for i in ip_dynaddr ip_forward ; do
  if [ $(cat /proc/sys/net/ipv4/$i) ]; then
    echo $i already 1
  else
    echo "1" > /proc/sys/net/ipv4/$i
  fi
done

cat /proc/sys/net/ipv4/ip_dynaddr
cat /proc/sys/net/ipv4/ip_forward

# --- Dedicated iptables chains (safe for Docker coexistence) ---
echo "Setting up AP firewall rules..."

# Create or flush dedicated chains — never touch global chains
for chain in AP_INPUT AP_FORWARD; do
  iptables -N $chain 2>/dev/null || iptables -F $chain
done
for chain in AP_POSTROUTING; do
  iptables -t nat -N $chain 2>/dev/null || iptables -t nat -F $chain
done

# Hook into main chains (idempotent)
iptables -C INPUT -j AP_INPUT 2>/dev/null || iptables -I INPUT -j AP_INPUT
iptables -C FORWARD -j AP_FORWARD 2>/dev/null || iptables -I FORWARD -j AP_FORWARD
iptables -t nat -C POSTROUTING -j AP_POSTROUTING 2>/dev/null || \
  iptables -t nat -I POSTROUTING -j AP_POSTROUTING

# --- INPUT: only allow DHCP, DNS and Django from WiFi clients ---
iptables -A AP_INPUT -i ${INTERFACE} -p udp --dport 67 -j ACCEPT
iptables -A AP_INPUT -i ${INTERFACE} -p udp --dport 53 -j ACCEPT
iptables -A AP_INPUT -i ${INTERFACE} -p tcp --dport 53 -j ACCEPT
iptables -A AP_INPUT -i ${INTERFACE} -m state --state ESTABLISHED,RELATED -j ACCEPT
iptables -A AP_INPUT -i ${INTERFACE} -j DROP

# Docker-published ports are DNATed and bypass INPUT; only the game (published host port 80) is allowed from WiFi
if iptables -L DOCKER-USER -n >/dev/null 2>&1; then
  iptables -D DOCKER-USER -i ${INTERFACE} -p tcp --dport 8000 -j ACCEPT 2>/dev/null || true
  iptables -C DOCKER-USER -i ${INTERFACE} -o docker0 -j DROP 2>/dev/null || iptables -I DOCKER-USER -i ${INTERFACE} -o docker0 -j DROP
  iptables -C DOCKER-USER -i ${INTERFACE} -o br-+ -j DROP 2>/dev/null || iptables -I DOCKER-USER -i ${INTERFACE} -o br-+ -j DROP
  for port in $(sed 's/,/ /g' <<<"${APP_PORTS}"); do
    iptables -C DOCKER-USER -i ${INTERFACE} -p tcp -m conntrack --ctorigdstport ${port} -j ACCEPT 2>/dev/null || iptables -I DOCKER-USER -i ${INTERFACE} -p tcp -m conntrack --ctorigdstport ${port} -j ACCEPT
  done
fi

# --- FORWARD: WiFi clients reach only the published app port; no route beyond the AP ---
for port in $(sed 's/,/ /g' <<<"${APP_PORTS}"); do
  iptables -A AP_FORWARD -i ${INTERFACE} -p tcp -m conntrack --ctorigdstport ${port} -j ACCEPT
done
iptables -A AP_FORWARD -o ${INTERFACE} -m state --state ESTABLISHED,RELATED -j ACCEPT
iptables -A AP_FORWARD -i ${INTERFACE} -j DROP
iptables -A AP_FORWARD -o ${INTERFACE} -j DROP

# --- IPv6: block everything from WiFi ---
if command -v ip6tables >/dev/null 2>&1; then
  ip6tables -N AP_INPUT 2>/dev/null || ip6tables -F AP_INPUT
  ip6tables -C INPUT -j AP_INPUT 2>/dev/null || ip6tables -I INPUT -j AP_INPUT
  ip6tables -A AP_INPUT -i ${INTERFACE} -p udp --dport 67 -j ACCEPT
  ip6tables -A AP_INPUT -i ${INTERFACE} -m state --state ESTABLISHED,RELATED -j ACCEPT
  ip6tables -A AP_INPUT -i ${INTERFACE} -j DROP
fi

echo "Configuring DHCP server .."

mkdir -p /var/lib/misc

echo "Starting DHCP server .."
(
  while true; do
    dnsmasq --keep-in-foreground --no-resolv --bind-interfaces \
      --interface=${INTERFACE} \
      --address=/${APP_DOMAIN}/${AP_ADDR} \
      --dhcp-authoritative \
      --dhcp-range=${SUBNET::-1}100,${SUBNET::-1}200,255.255.255.0,12h \
      --dhcp-option=option:router,${AP_ADDR} \
      --dhcp-option=option:dns-server,${AP_ADDR} \
      --dhcp-leasefile=/var/lib/misc/dnsmasq.leases \
      --log-facility=- --log-dhcp || true
    echo "dnsmasq exited, restarting in 2s" >&2
    sleep 2
  done
) &

echo "Starting HostAP daemon ..."
/usr/sbin/hostapd /etc/hostapd.conf
