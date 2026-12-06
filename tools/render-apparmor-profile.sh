#!/bin/sh
# Render dockerd's docker-default AppArmor profile for DOCKER_VERSION with the
# moby/profiles code vendored in that release, as dockerd itself renders it on
# DSM (no /etc/apparmor.d: no ABI line, @{PROC} inline, no abstractions).
# Writes package/target/share/apparmor/docker-default. Needs curl and Go 1.22+.
set -eu
cd "$(dirname "$0")/.."
# shellcheck source=versions.env
. ./versions.env
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/apparmor"
for f in template.go apparmor.go; do
    curl -fsSL --retry 3 -o "$work/apparmor/$f" \
        "https://raw.githubusercontent.com/moby/moby/docker-v$DOCKER_VERSION/vendor/github.com/moby/profiles/apparmor/$f"
done
cp tools/apparmor/render.go.in "$work/apparmor/render.go"
cp tools/apparmor/main.go.in "$work/main.go"
printf 'module render\n\ngo 1.22\n' > "$work/go.mod"
(cd "$work" && GOFLAGS=-mod=mod go run . > profile)
mv "$work/profile" package/target/share/apparmor/docker-default
echo "rendered package/target/share/apparmor/docker-default for Docker $DOCKER_VERSION"
