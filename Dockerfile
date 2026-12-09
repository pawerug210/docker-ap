FROM alpine

LABEL maintainer="Jaka Hudoklin <offlinehacker@users.noreply.github.com>"

RUN apk add --no-cache bash hostapd iptables ip6tables iproute2 iw dnsmasq
ADD wlanstart.sh /bin/wlanstart.sh

ENTRYPOINT [ "/bin/wlanstart.sh" ]
