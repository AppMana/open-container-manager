# A DSM-shaped systemd host for testing the built package: iptables-legacy
# (as on DSM), jq, an "administrators" group, pkg-volume.target and a
# pkgctl-OpenContainerManager.service that runs the package's
# start-stop-status as the package user, the way Package Center does.
FROM debian:trixie
RUN apt-get update \
 && apt-get install -y --no-install-recommends systemd systemd-sysv iptables jq curl ca-certificates iproute2 procps kmod \
 && rm -rf /var/lib/apt/lists/* \
 && update-alternatives --set iptables /usr/sbin/iptables-legacy \
 && update-alternatives --set ip6tables /usr/sbin/ip6tables-legacy \
 && groupadd administrators \
 && groupadd sc-opencontainermanager \
 && useradd -r -g sc-opencontainermanager -d /var/packages/OpenContainerManager/home sc-opencontainermanager \
 && systemctl mask getty.target systemd-logind.service systemd-udevd.service
COPY pkg-volume.target pkgctl-OpenContainerManager.service /etc/systemd/system/
COPY install-spk.sh /usr/local/sbin/install-spk
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
