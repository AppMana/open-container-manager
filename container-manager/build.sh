#!/bin/sh
# Build the Container Manager upstream engine kit: Docker Engine, containerd,
# runc, Compose and Buildx as Docker publishes them, the db log driver plugin
# and the scripts that put them under an installed Container Manager.
#
#   container-manager/build.sh [x86_64|aarch64]
set -eu

cd "$(dirname "$0")/.."
ROOT=$(pwd)
. "$ROOT/versions.env"
ARCH=${1:-x86_64}
CACHE=$ROOT/.cache
DIST=$ROOT/dist
export LC_ALL=C TZ=UTC
if [ -z "${SOURCE_DATE_EPOCH:-}" ]; then
    SOURCE_DATE_EPOCH=$(git -C "$ROOT" log -1 --format=%ct 2>/dev/null || echo 0)
fi

case "$ARCH" in
    x86_64)
        docker_sha=$DOCKER_SHA256_X86_64 compose_sha=$COMPOSE_SHA256_X86_64 buildx_sha=$BUILDX_SHA256_X86_64
        compose_asset=docker-compose-linux-x86_64 buildx_asset=buildx-$BUILDX_VERSION.linux-amd64 goarch=amd64
        ;;
    aarch64)
        docker_sha=$DOCKER_SHA256_AARCH64 compose_sha=$COMPOSE_SHA256_AARCH64 buildx_sha=$BUILDX_SHA256_AARCH64
        compose_asset=docker-compose-linux-aarch64 buildx_asset=buildx-$BUILDX_VERSION.linux-arm64 goarch=arm64
        ;;
    *) echo "unknown architecture $ARCH" >&2; exit 2 ;;
esac

download() {
    url=$1 sha=$2 out=$CACHE/$3
    mkdir -p "$CACHE"
    if [ ! -f "$out" ] || ! echo "$sha  $out" | sha256sum -c --status; then
        curl -fsSL --retry 3 -o "$out.part" "$url"
        mv "$out.part" "$out"
    fi
    echo "$sha  $out" | sha256sum -c --quiet || { echo "SHA-256 mismatch: $url" >&2; exit 1; }
}

download "https://download.docker.com/linux/static/stable/$ARCH/docker-$DOCKER_VERSION.tgz" \
    "$docker_sha" "docker-$DOCKER_VERSION-$ARCH.tgz"
download "https://github.com/docker/compose/releases/download/$COMPOSE_VERSION/$compose_asset" \
    "$compose_sha" "$compose_asset-$COMPOSE_VERSION"
download "https://github.com/docker/buildx/releases/download/$BUILDX_VERSION/$buildx_asset" \
    "$buildx_sha" "$buildx_asset"

name=container-manager-upstream-$DOCKER_VERSION-$PACKAGE_REVISION-$ARCH
work=$ROOT/build/$name
rm -rf "$work"
mkdir -p "$work/bin" "$work/dblog/rootfs" "$work/apparmor"

tar -C "$ROOT/build" -xzf "$CACHE/docker-$DOCKER_VERSION-$ARCH.tgz"
for f in "$ROOT"/build/docker/*; do
    install -m 755 "$f" "$work/bin/"
done
rm -rf "$ROOT/build/docker"
install -m 755 "$CACHE/$compose_asset-$COMPOSE_VERSION" "$work/bin/docker-compose"
install -m 755 "$CACHE/$buildx_asset" "$work/bin/docker-buildx"

docker build -q --platform "linux/$goarch" -t ocm-dblog:build "$ROOT/container-manager/dblog" >/dev/null
cid=$(docker create --platform "linux/$goarch" ocm-dblog:build /dblog)
docker cp -q "$cid:/dblog" "$work/dblog/rootfs/dblog"
docker rm "$cid" >/dev/null
cp "$ROOT/container-manager/dblog/config.json" "$work/dblog/config.json"
cp "$ROOT/package/target/share/apparmor/docker-default" "$work/apparmor/docker-default"
install -m 755 "$ROOT/container-manager/install.sh" "$ROOT/container-manager/cmup" "$work/"
cp "$ROOT/container-manager/upstream-engine.conf" "$work/"
printf 'Docker %s, Compose %s, Buildx %s, kit revision %s\n' \
    "$DOCKER_VERSION" "$COMPOSE_VERSION" "$BUILDX_VERSION" "$PACKAGE_REVISION" > "$work/VERSION"

find "$work" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
mkdir -p "$DIST"
out=$DIST/$name.tar.gz
tar -C "$ROOT/build" --sort=name --format=gnu --owner=0 --group=0 --numeric-owner \
    --mtime="@$SOURCE_DATE_EPOCH" -cf - "$name" | gzip -n -9 > "$out"
(cd "$DIST" && sha256sum "$name.tar.gz" > "$name.tar.gz.sha256")
echo "$out"
