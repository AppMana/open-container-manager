#!/bin/sh
# Run Synology Container Manager, web interface included, on the upstream
# Docker Engine, containerd, runc, Compose and Buildx.
#
#   sudo ./install.sh            install or update the engine under Container Manager
#   sudo ./install.sh uninstall  put Synology's engine back
#   sudo ./install.sh stage /volume1
#                                before Container Manager is installed on that
#                                volume: put the kit and drop-in in place, so
#                                its first start already runs this engine
#
# Container Manager stays the genuine, Synology-signed package. This kit sits
# next to it, at <volume>/@appstore/ContainerManager-upstream, and a systemd
# drop-in makes pkg-ContainerManager-dockerd run the kit's dockerd. The
# package's own engine binaries become hard links into the kit, so its web
# interface, tools and Compose projects use the same engine.
set -eu

PKG=ContainerManager
UNIT=pkg-ContainerManager-dockerd
DROPIN_DIR=/etc/systemd/system/$UNIT.service.d
DROPIN=$DROPIN_DIR/upstream-engine.conf
ENGINE="containerd containerd-shim-runc-v2 ctr docker docker-init docker-proxy dockerd runc"
PATH=/usr/syno/bin:/usr/syno/sbin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

die() {
    echo "install.sh: $*" >&2
    exit 1
}

[ "$(id -u)" = 0 ] || die "run as root (sudo)"
SRC=$(dirname "$(readlink -f "$0")")
if [ "${1:-}" = stage ]; then
    [ -d "${2:-}" ] || die "usage: install.sh stage <volume>, e.g. /volume1"
    [ -f /var/packages/$PKG/INFO ] && die "Container Manager is installed: run install.sh without arguments"
    KIT=${2%/}/@appstore/$PKG-upstream
else
    [ -f /var/packages/$PKG/INFO ] || die "Container Manager is not installed (see: install.sh stage)"
    TARGET=$(readlink -f /var/packages/$PKG/target)
    KIT=$(dirname "$TARGET")/$PKG-upstream
    BIN=$TARGET/usr/bin
    BACKUP=$KIT/synology-bin
fi

stop_package() {
    synopkg stop $PKG >/dev/null 2>&1 || true
    systemctl stop $UNIT 2>/dev/null || true
}

start_package() {
    systemctl daemon-reload
    synopkg start $PKG >/dev/null || true
    i=0
    until "$BIN/docker" version >/dev/null 2>&1; do
        i=$((i + 1))
        if [ $i -ge 300 ] || systemctl is-failed --quiet $UNIT; then
            die "Container Manager did not start; see: systemctl status $UNIT"
        fi
        sleep 1
    done
}

# Hard links, not symlinks: DSM links the package's binaries into
# /usr/local/bin only when they are files inside the package. Synology's
# extra binaries (aufs, containerd v1 shims) stay; nothing runs them.
link_engine() {
    mkdir -p "$BACKUP"
    for f in $ENGINE docker-compose; do
        p=$BIN/$f
        [ "$p" -ef "$KIT/bin/$f" ] && continue
        # Anything else there is Synology's, from the version now installed.
        [ -e "$p" ] && mv -f "$p" "$BACKUP/$f"
        ln "$KIT/bin/$f" "$p" 2>/dev/null || cp -a "$KIT/bin/$f" "$p"
    done
}

# Container Manager stops and restarts containers one by one through its web
# API around a daemon restart. For Swarm tasks that is wrong both ways: at
# stop Swarm starts replacements that dockerd then kills, and at start the
# old tasks come back next to the new ones. Swarm alone handles its tasks.
SWARM_MARKER='# upstream-engine: leave Swarm tasks to Swarm'
guard_swarm() {
    s=/var/packages/$PKG/scripts/start-stop-status
    grep -qF "$SWARM_MARKER" "$s" && return 0
    n=$(grep -c 'synowebapi --exec api=SYNO.Docker.Container method="\$action"' "$s" || true)
    [ "$n" = 1 ] || die "unrecognized $s; not patching it"
    cp -p "$s" "$KIT/start-stop-status.synology"
    awk -v marker="$SWARM_MARKER" '
        /synowebapi --exec api=SYNO.Docker.Container method="\$action"/ {
            match($0, /^[ \t]*/); ind = substr($0, 1, RLENGTH)
            print ind marker
            print ind "svc=\"$(\"${DockerBin}\" inspect --type container --format '"'"'{{index .Config.Labels \"com.docker.swarm.service.id\"}}'"'"' \"${container}\" 2>/dev/null)\" || continue"
            print ind "if [ -n \"${svc}\" ] && [ \"${svc}\" != \"<no value>\" ]; then continue; fi"
        }
        { print }
    ' "$s" > "$s.new"
    bash -n "$s.new" || die "patched $s does not parse"
    chmod --reference="$s" "$s.new"
    mv "$s.new" "$s"
}

# At every start, start-stop-status runs Synology's closed updater tool to
# rewrite dockerd.json for Synology's engine (it writes storage-driver
# "aufs" on ext4, which upstream Docker does not have). dockerd.json is ours:
# that call goes.
CONF_MARKER='# upstream-engine: dockerd.json is not rewritten at start'
keep_dockerd_json() {
    s=/var/packages/$PKG/scripts/start-stop-status
    grep -qF "$CONF_MARKER" "$s" && return 0
    n=$(grep -c '^[[:space:]]*\$DockerUpdaterBin postinst updatedockerdconf' "$s" || true)
    [ "$n" = 1 ] || die "unrecognized $s; not patching it"
    sed "s|^\([[:space:]]*\)\(\\\$DockerUpdaterBin postinst updatedockerdconf.*\)$|\1$CONF_MARKER\n\1: \2|" "$s" > "$s.new"
    bash -n "$s.new" || die "patched $s does not parse"
    chmod --reference="$s" "$s.new"
    mv "$s.new" "$s"
}

copy_kit() {
    [ -f "$SRC/bin/dockerd" ] || die "$SRC is not an unpacked kit"

    # Run from the installed kit (after a Container Manager update replaced
    # the links), there is nothing to copy.
    if [ "$SRC" != "$KIT" ]; then
        mkdir -p "$KIT"
        rm -rf "$KIT/bin.new"
        cp -a "$SRC/bin" "$KIT/bin.new"
        rm -rf "$KIT/bin"
        mv "$KIT/bin.new" "$KIT/bin"
        rm -rf "$KIT/dblog" "$KIT/apparmor"
        cp -a "$SRC/dblog" "$SRC/apparmor" "$KIT/"
        for f in cmup install.sh; do
            install -m 755 "$SRC/$f" "$KIT/$f"
        done
        cp "$SRC/VERSION" "$SRC/upstream-engine.conf" "$KIT/"
    fi
    mkdir -p "$DROPIN_DIR"
    sed "s|@KIT@|$KIT|g" "$KIT/upstream-engine.conf" > "$DROPIN"
    chmod 644 "$DROPIN"
}

cmd_stage() {
    copy_kit
    systemctl daemon-reload
    echo "kit staged at $KIT; Container Manager installed on this volume will start on it"
}

cmd_install() {
    version=$(sed -n 's/^version="\(.*\)"$/\1/p' /var/packages/$PKG/INFO)
    echo "Container Manager $version"
    copy_kit
    # Before the stop below, so that stop already leaves Swarm tasks alone.
    guard_swarm
    keep_dockerd_json
    stop_package
    link_engine
    echo "$version" > "$KIT/container-manager.version"

    start_package
    echo "engine: $("$BIN/docker" version --format 'Docker {{.Server.Version}}')"
    echo "kit:    $KIT ($(cat "$KIT/VERSION"))"
}

cmd_uninstall() {
    [ -d "$KIT" ] || die "no kit at $KIT"
    stop_package
    rm -f "$DROPIN"
    rmdir "$DROPIN_DIR" 2>/dev/null || true
    for f in $ENGINE docker-compose; do
        [ -e "$BACKUP/$f" ] && mv -f "$BACKUP/$f" "$BIN/$f"
    done
    # The Swarm guard stays: Synology's engine has the same bug.
    rm -f /usr/local/lib/docker/cli-plugins/docker-buildx
    start_package
    echo "engine: $("$BIN/docker" version --format 'Docker {{.Server.Version}}')"
    echo "The kit stays at $KIT; delete it once you no longer need it."
}

case "${1:-install}" in
    install) cmd_install ;;
    uninstall) cmd_uninstall ;;
    stage) cmd_stage ;;
    *) die "usage: install.sh [install|uninstall|stage <volume>]" ;;
esac
