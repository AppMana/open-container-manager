#!/bin/sh
# Lint every shell script in the repository with shellcheck (the local
# binary if present, otherwise the koalaman/shellcheck image).
set -eu
cd "$(dirname "$0")/.."
set -- build.sh update-versions.sh tools/*.sh package/target/bin/ocm package/scripts/* tests/*.sh tests/node/*.sh
if command -v shellcheck >/dev/null 2>&1; then
    shellcheck -x -s sh "$@"
else
    docker run --rm -v "$PWD:/mnt:ro" -w /mnt koalaman/shellcheck:stable -x -s sh "$@"
fi
echo "shellcheck: $# files clean"
