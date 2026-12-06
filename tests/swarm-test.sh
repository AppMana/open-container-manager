#!/bin/sh
# Commands in single quotes run inside the test nodes.
# shellcheck disable=SC2016
# End-to-end test of a built SPK on two DSM-shaped systemd hosts (privileged
# containers): install as DSM lays it out, migrate a Container Manager
# config that uses the db log driver, register, start through the pkgctl
# unit, migrate a container left on the db driver, form a two-node Swarm and
# check an overlay network across both nodes and the ingress routing mesh.
#
#   tests/swarm-test.sh [dist/OpenContainerManager-x86_64-<version>.spk]
#   KEEP=1 tests/swarm-test.sh     leave the nodes running afterwards
set -eu

cd "$(dirname "$0")/.."
# shellcheck source=versions.env
. ./versions.env
SPK=${1:-dist/OpenContainerManager-x86_64-$DOCKER_VERSION-$PACKAGE_REVISION.spk}
IMAGE=ocm-test-node
NET=ocm-test-net
NODES="ocm-node1 ocm-node2"
MEMORY=${MEMORY:-4g}
BUSYBOX=busybox:1.37

[ -f "$SPK" ] || { echo "missing $SPK; run ./build.sh x86_64" >&2; exit 1; }

cleanup() {
    if [ "${KEEP:-}" != 1 ]; then
        # shellcheck disable=SC2086
        docker rm -f -v $NODES >/dev/null 2>&1 || true
        docker network rm "$NET" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
on() { node=$1; shift; docker exec "$node" "$@"; }
sh_on() { node=$1; shift; docker exec "$node" sh -c "$*"; }

wait_for() {
    # wait_for <description> <seconds> <command...>
    what=$1 secs=$2
    shift 2
    i=0
    until "$@" >/dev/null 2>&1; do
        i=$((i + 1))
        [ "$i" -lt "$secs" ] || fail "timed out waiting for $what"
        sleep 1
    done
}

cleanup
docker build -q -t "$IMAGE" tests/node >/dev/null
docker network create "$NET" >/dev/null
for n in $NODES; do
    docker run -d --name "$n" --hostname "$n" --privileged --cgroupns=private \
        --memory="$MEMORY" --network "$NET" -v /volume1 -v /lib/modules:/lib/modules:ro \
        --tmpfs /run --tmpfs /run/lock --tmpfs /tmp "$IMAGE" >/dev/null
done
for n in $NODES; do
    wait_for "systemd on $n" 60 sh_on "$n" 'systemctl is-system-running | grep -qE "running|degraded"'
    docker cp "$SPK" "$n:/root/ocm.spk"
done

# node1 carries a Container Manager installation's leftovers.
sh_on ocm-node1 '
    mkdir -p /var/packages/ContainerManager/etc /var/packages/ContainerManager/var /volume1/@docker /usr/local/bin
    ln -s /volume1/@docker /var/packages/ContainerManager/var/docker
    cat > /var/packages/ContainerManager/etc/dockerd.json <<EOF
{"data-root":"/var/packages/ContainerManager/var/docker","log-driver":"db","registry-mirrors":[],"containerd":"/run/containerd/containerd.sock"}
EOF
    ln -s /var/packages/ContainerManager/target/usr/bin/containerd-shim /usr/local/bin/containerd-shim'

for n in $NODES; do
    on "$n" install-spk /root/ocm.spk | grep -q "ocm register" || fail "postinst did not print the register step on $n"
done
pass "install and postinst"

if on ocm-node1 systemctl start pkgctl-OpenContainerManager.service 2>/dev/null; then
    fail "package started before registration"
fi
on ocm-node1 systemctl reset-failed pkgctl-OpenContainerManager.service
pass "start refused before registration"

for n in $NODES; do
    on "$n" /var/packages/OpenContainerManager/target/bin/ocm register
done
CFG=/var/packages/OpenContainerManager/etc/daemon.json
on ocm-node1 jq -e '.["log-driver"] == "local" and .["log-opts"]["max-size"] == "20m" and (has("containerd") | not)
    and .["data-root"] == "/volume1/@docker" and .["registry-mirrors"] == [] and .group == "administrators"' "$CFG" >/dev/null \
    || fail "imported daemon.json: $(on ocm-node1 cat "$CFG")"
on ocm-node1 test ! -L /usr/local/bin/containerd-shim || fail "stale Container Manager link kept"
on ocm-node2 jq -e '.["data-root"] == "/volume1/@docker" and .["log-driver"] == "local"' "$CFG" >/dev/null \
    || fail "default daemon.json: $(on ocm-node2 cat "$CFG")"
pass "register: config imported from Container Manager, defaults elsewhere"

for n in $NODES; do
    on "$n" systemctl start pkgctl-OpenContainerManager.service
    on "$n" systemctl is-active --quiet pkg-OpenContainerManager-dockerd.service || fail "dockerd not active on $n"
    on "$n" docker version --format '{{.Server.Version}}' | grep -qx "$DOCKER_VERSION" || fail "unexpected engine on $n"
done
on ocm-node1 docker info --format '{{.Driver}} {{.LoggingDriver}} {{.DockerRootDir}}'
pass "dockerd $DOCKER_VERSION running under the pkgctl unit"

on ocm-node1 docker compose version >/dev/null || fail "compose plugin"
on ocm-node1 docker buildx version >/dev/null || fail "buildx plugin"
on ocm-node1 docker-compose version >/dev/null || fail "docker-compose link"
pass "compose and buildx plugins"

# A container created under Container Manager keeps "db" in its hostconfig.
on ocm-node1 docker run -d --name legacy --restart=always "$BUSYBOX" sh -c 'echo legacy-log-line; sleep 1d' >/dev/null
id=$(on ocm-node1 docker inspect -f '{{.Id}}' legacy)
on ocm-node1 systemctl stop pkgctl-OpenContainerManager.service
on ocm-node1 systemctl is-active --quiet pkg-OpenContainerManager-dockerd.service && fail "dockerd still running after package stop"
sh_on ocm-node1 "f=/volume1/@docker/containers/$id/hostconfig.json; jq -c '.LogConfig = {Type: \"db\", Config: {}}' \$f > \$f.new && mv \$f.new \$f"
on ocm-node1 systemctl start pkgctl-OpenContainerManager.service
wait_for "legacy container" 30 sh_on ocm-node1 'docker inspect -f "{{.State.Running}}" legacy | grep -qx true'
on ocm-node1 docker inspect -f '{{.HostConfig.LogConfig.Type}}' legacy | grep -qx local || fail "legacy container log driver not migrated"
wait_for "legacy log line" 30 sh_on ocm-node1 'docker logs legacy 2>&1 | grep -q legacy-log-line'
pass "package stop/start; db log driver migrated and docker logs works"

ip1=$(on ocm-node1 docker info >/dev/null && docker inspect -f "{{(index .NetworkSettings.Networks \"$NET\").IPAddress}}" ocm-node1)
ip2=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$NET\").IPAddress}}" ocm-node2)
on ocm-node1 docker swarm init --advertise-addr "$ip1" >/dev/null
token=$(on ocm-node1 docker swarm join-token -q worker)
on ocm-node2 docker swarm join --token "$token" "$ip1:2377" >/dev/null
wait_for "two ready nodes" 60 sh_on ocm-node1 '[ "$(docker node ls --format "{{.Status}}" | grep -c Ready)" = 2 ]'
pass "two-node Swarm formed"

on ocm-node1 docker network create -d overlay --attachable ocm-overlay >/dev/null
on ocm-node1 docker service create -q --name web --network ocm-overlay --replicas 2 --replicas-max-per-node 1 \
    -p 8080:80 "$BUSYBOX" httpd -f -p 80 -h /etc >/dev/null
wait_for "web 2/2" 120 sh_on ocm-node1 'docker service ls --filter name=web --format "{{.Replicas}}" | grep -q "^2/2"'
on ocm-node1 docker service ps web --format '{{.Node}} {{.CurrentState}}'
[ "$(on ocm-node1 docker service ps web --filter desired-state=running --format '{{.Node}}' | sort -u | wc -l)" = 2 ] \
    || fail "web tasks are not on both nodes"

# Every task by its overlay address, from a container on node1: one of them
# is on node2, reached over VXLAN.
names=$(on ocm-node1 docker run --rm --network ocm-overlay "$BUSYBOX" sh -c '
    for ip in $(nslookup tasks.web 2>/dev/null | sed -n "/^Name:/{n;s/^Address: *//p;}"); do
        wget -T 5 -qO- "http://$ip/hostname" || exit 1
    done' | sort -u)
[ "$(echo "$names" | wc -l)" = 2 ] || fail "overlay: reached [$names]"
pass "overlay network across both nodes (VXLAN)"

seen=$(on ocm-node1 sh -c "for i in 1 2 3 4 5 6 7 8; do curl -s -m 5 http://$ip2:8080/hostname; done" | sort -u)
[ "$(echo "$seen" | wc -l)" = 2 ] || fail "routing mesh: reached [$seen]"
pass "ingress routing mesh on node2 reaches tasks on both nodes"

on ocm-node1 docker service logs web >/dev/null 2>&1 || fail "docker service logs"
for p in 2377/tcp 7946/tcp 7946/udp 4789/udp; do
    port=${p%/*} proto=${p#*/}
    flag=-lnt
    [ "$proto" = udp ] && flag=-lnu
    on ocm-node1 ss $flag | grep -q ":$port " || fail "nothing listening on $p"
done
pass "Swarm ports 2377/tcp, 7946/tcp+udp, 4789/udp"

on ocm-node2 systemctl restart pkgctl-OpenContainerManager.service
wait_for "web 2/2 after node2 restart" 120 sh_on ocm-node1 'docker service ls --filter name=web --format "{{.Replicas}}" | grep -q "^2/2"'
pass "Swarm service converges after a package restart"

on ocm-node1 /var/packages/OpenContainerManager/target/bin/ocm status
echo "ALL PASSED"
