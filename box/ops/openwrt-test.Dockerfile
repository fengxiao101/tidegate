# Real OpenWrt userland for testing Layer 0: procd, ubus, fw4, a jailed
# dnsmasq, busybox ash. Boot it with /sbin/init as PID 1 (needs --privileged,
# which only reaches the Linux VM, never the Mac).
#
# Packages are installed HERE, at build time, because once procd boots,
# OpenWrt's netifd claims the container's interface as br-lan 192.168.1.1 and
# docker's route is gone.
#
# Exactly the set docs/06 §5 tells a user to install, and no more:
# python3-light plus the three modules it lacks. Router flash is measured in
# megabytes, so the smallest set that works is the useful answer. Build with
# --build-arg MINIMAL=1 to get python3-light alone, which is how the
# installer's missing-module message is tested.
FROM openwrt/rootfs:armsr-armv8-v25.12.6
ARG MINIMAL=0
RUN mkdir -p /var/lock /var/run \
 && apk update \
 && apk add python3-light zoneinfo-core zoneinfo-northamerica \
 && if [ "$MINIMAL" != 1 ]; then \
        apk add python3-logging python3-email python3-urllib; \
    fi \
 && rm -rf /var/cache/apk/*
