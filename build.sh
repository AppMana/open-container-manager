#!/bin/sh
# Build the OpenContainerManager SPK from the releases pinned in versions.env.
#
#   ./build.sh               x86_64 and aarch64
#   ./build.sh x86_64        one architecture
#
# Downloads are cached in .cache/ and checked against the pinned SHA-256.
# The output is reproducible: file order, owners and timestamps are fixed
# (SOURCE_DATE_EPOCH, default the last commit time).
set -eu

cd "$(dirname "$0")"
ROOT=$(pwd)
# shellcheck source=versions.env
. "$ROOT/versions.env"

PACKAGE=OpenContainerManager
VERSION=$DOCKER_VERSION-$PACKAGE_REVISION
CACHE=$ROOT/.cache
BUILD=$ROOT/build
DIST=$ROOT/dist
REPO_URL=https://github.com/AppMana/open-container-manager

if [ -z "${SOURCE_DATE_EPOCH:-}" ]; then
    SOURCE_DATE_EPOCH=$(git -C "$ROOT" log -1 --format=%ct 2>/dev/null || echo 0)
fi
export SOURCE_DATE_EPOCH
export LC_ALL=C TZ=UTC

# DSM 7.2 platform names, as Synology's toolchains group them.
ARCH_X86_64="apollolake avoton braswell broadwell broadwellnk broadwellnkv2 broadwellntbap bromolow denverton epyc7002 geminilake geminilakenk grantley icelaked kvmx64 purley r1000 r1000nk v1000 v1000nk"
ARCH_AARCH64="rtd1296 rtd1619b armada37xx"

download() {
    url=$1 sha=$2 out=$CACHE/$3
    mkdir -p "$CACHE"
    if [ ! -f "$out" ] || ! echo "$sha  $out" | sha256sum -c --status; then
        curl -fsSL --retry 3 -o "$out.part" "$url"
        mv "$out.part" "$out"
    fi
    echo "$sha  $out" | sha256sum -c --quiet || { echo "SHA-256 mismatch: $url" >&2; exit 1; }
}

repro_tar() {
    # repro_tar <output> <dir> <members...>
    out=$1 dir=$2
    shift 2
    tar -C "$dir" --sort=name --format=gnu --owner=0 --group=0 --numeric-owner \
        --mtime="@$SOURCE_DATE_EPOCH" -cf "$out" "$@"
}

build_arch() {
    arch=$1
    case "$arch" in
        x86_64)
            docker_sha=$DOCKER_SHA256_X86_64 compose_sha=$COMPOSE_SHA256_X86_64 buildx_sha=$BUILDX_SHA256_X86_64
            compose_asset=docker-compose-linux-x86_64 buildx_asset=buildx-$BUILDX_VERSION.linux-amd64
            platforms=$ARCH_X86_64
            ;;
        aarch64)
            docker_sha=$DOCKER_SHA256_AARCH64 compose_sha=$COMPOSE_SHA256_AARCH64 buildx_sha=$BUILDX_SHA256_AARCH64
            compose_asset=docker-compose-linux-aarch64 buildx_asset=buildx-$BUILDX_VERSION.linux-arm64
            platforms=$ARCH_AARCH64
            ;;
        *) echo "unknown architecture $arch" >&2; exit 2 ;;
    esac

    download "https://download.docker.com/linux/static/stable/$arch/docker-$DOCKER_VERSION.tgz" \
        "$docker_sha" "docker-$DOCKER_VERSION-$arch.tgz"
    download "https://github.com/docker/compose/releases/download/$COMPOSE_VERSION/$compose_asset" \
        "$compose_sha" "$compose_asset-$COMPOSE_VERSION"
    download "https://github.com/docker/buildx/releases/download/$BUILDX_VERSION/$buildx_asset" \
        "$buildx_sha" "$buildx_asset"

    work=$BUILD/$arch
    rm -rf "$work"
    mkdir -p "$work/spk" "$work/target/usr/bin" "$work/target/lib/docker/cli-plugins"

    cp -R "$ROOT/package/target/." "$work/target/"
    tar -C "$work" -xzf "$CACHE/docker-$DOCKER_VERSION-$arch.tgz"
    for f in "$work"/docker/*; do
        install -m 755 "$f" "$work/target/usr/bin/"
    done
    rm -rf "$work/docker"
    install -m 755 "$CACHE/$compose_asset-$COMPOSE_VERSION" "$work/target/lib/docker/cli-plugins/docker-compose"
    install -m 755 "$CACHE/$buildx_asset" "$work/target/lib/docker/cli-plugins/docker-buildx"
    ln -s ../../lib/docker/cli-plugins/docker-compose "$work/target/usr/bin/docker-compose"
    chmod 755 "$work/target/bin/ocm"
    find "$work/target" -type d -exec chmod 755 {} +
    find "$work/target" -type f ! -perm -u+x -exec chmod 644 {} +
    find "$work/target" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +

    (cd "$work/target" && repro_tar "$work/package.tar" "$work/target" .)
    gzip -n -9 -c "$work/package.tar" > "$work/spk/package.tgz"
    chmod 644 "$work/spk/package.tgz"
    rm "$work/package.tar"

    extractsize=$(du -sk --apparent-size "$work/target" | cut -f1)
    checksum=$(md5sum "$work/spk/package.tgz" | cut -d' ' -f1)
    compose_short=${COMPOSE_VERSION#v}
    buildx_short=${BUILDX_VERSION#v}
    cat > "$work/spk/INFO" <<EOF
package="$PACKAGE"
version="$VERSION"
displayname="Open Container Manager"
description="Upstream Docker Engine $DOCKER_VERSION with containerd, runc, Docker Compose $compose_short and Buildx $buildx_short, in place of Synology Container Manager. Swarm works, container logs use the local driver with rotation, and existing images, containers, volumes and Swarm state are kept."
arch="$platforms"
os_min_ver="7.2-64561"
maintainer="Open Container Manager contributors"
maintainer_url="$REPO_URL"
helpurl="$REPO_URL"
support_url="$REPO_URL/issues"
distributor="Open Container Manager contributors"
distributor_url="$REPO_URL"
install_conflict_packages="ContainerManager Docker"
startable="yes"
thirdparty="yes"
silent_upgrade="no"
extractsize="$extractsize"
checksum="$checksum"
EOF

    cp -R "$ROOT/package/scripts" "$ROOT/package/conf" "$ROOT/package/WIZARD_UIFILES" "$work/spk/"
    cp "$ROOT/package/PACKAGE_ICON.PNG" "$ROOT/package/PACKAGE_ICON_256.PNG" "$work/spk/"
    chmod 755 "$work/spk/scripts"/*
    find "$work/spk" -type d -exec chmod 755 {} +
    find "$work/spk/conf" "$work/spk/WIZARD_UIFILES" "$work/spk/INFO" "$work/spk"/*.PNG -type f -exec chmod 644 {} +
    find "$work/spk" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +

    mkdir -p "$DIST"
    spk=$DIST/$PACKAGE-$arch-$VERSION.spk
    repro_tar "$spk" "$work/spk" INFO package.tgz scripts conf WIZARD_UIFILES PACKAGE_ICON.PNG PACKAGE_ICON_256.PNG
    echo "built $spk"
}

if [ $# -eq 0 ]; then
    set -- x86_64 aarch64
fi
for arch in "$@"; do
    build_arch "$arch"
done
(cd "$DIST" && sha256sum ./*.spk | sed 's| \./| |' > SHA256SUMS && cat SHA256SUMS)
