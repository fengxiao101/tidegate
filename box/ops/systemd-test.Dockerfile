# Debian with systemd as PID 1: the box's other platform (Raspberry Pi OS is
# Debian), for exercising ops/install.sh's systemd branch for real.
#
#   docker build -f box/ops/systemd-test.Dockerfile -t tidegate-systemd:local box
#   docker run -d --privileged --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
#       --tmpfs /run --tmpfs /run/lock tidegate-systemd:local
#
# --privileged and the cgroup mount are what systemd needs to run as init in a
# container; they reach only the Linux VM inside colima, never the Mac.
FROM debian:stable-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        systemd systemd-sysv nftables python3 dnsmasq iproute2 procps \
 && rm -rf /var/lib/apt/lists/*
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
