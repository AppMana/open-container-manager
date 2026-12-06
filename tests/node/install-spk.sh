#!/bin/sh
# Lay an SPK out the way DSM 7.2 installs it, then run postinst as the
# package user. Usage: install-spk <file.spk>
set -eu
spk=$1
P=/var/packages/OpenContainerManager
work=$(mktemp -d)
tar -C "$work" -xf "$spk"
mkdir -p /volume1/@appstore/OpenContainerManager /volume1/@appconf/OpenContainerManager /volume1/@appdata/OpenContainerManager "$P"
tar -C /volume1/@appstore/OpenContainerManager -xzf "$work/package.tgz"
cp -R "$work/INFO" "$work/scripts" "$work/conf" "$P/"
ln -sfn /volume1/@appstore/OpenContainerManager "$P/target"
ln -sfn /volume1/@appconf/OpenContainerManager "$P/etc"
ln -sfn /volume1/@appdata/OpenContainerManager "$P/var"
chown -R sc-opencontainermanager:sc-opencontainermanager /volume1/@appconf/OpenContainerManager /volume1/@appdata/OpenContainerManager
# usr-local-linker
for b in docker docker-compose dockerd containerd ctr runc; do
    ln -sfn "$P/target/usr/bin/$b" "/usr/local/bin/$b"
done
mkdir -p /usr/local/lib
ln -sfn "$P/target/lib/docker" /usr/local/lib/docker
log=$(mktemp)
chmod 666 "$log"
runuser -u sc-opencontainermanager -- env SYNOPKG_PKGNAME=OpenContainerManager SYNOPKG_PKG_STATUS=INSTALL \
    SYNOPKG_PKGVAR="$P/var" SYNOPKG_TEMP_LOGFILE="$log" "$P/scripts/preinst"
runuser -u sc-opencontainermanager -- env SYNOPKG_PKGNAME=OpenContainerManager SYNOPKG_PKG_STATUS=INSTALL \
    SYNOPKG_PKGVAR="$P/var" SYNOPKG_TEMP_LOGFILE="$log" "$P/scripts/postinst"
cat "$log"
rm -rf "$work" "$log"
