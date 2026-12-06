# Open Container Manager

A Synology DSM 7.2+ package that replaces Synology's Container Manager with
the upstream Docker Engine static binaries, so current Docker features,
Docker Swarm and Compose work on a Synology NAS.

| Component | Version | Source |
| --- | --- | --- |
| Docker Engine (`dockerd`, `docker`, `docker-proxy`, `docker-init`) | 29.10.1 | [download.docker.com](https://download.docker.com/linux/static/stable/) |
| containerd, `containerd-shim-runc-v2`, `ctr` | 2.4.2 | the same bundle |
| runc | 1.5.3 | the same bundle |
| Docker Compose plugin | 5.8.1 | [docker/compose](https://github.com/docker/compose/releases) |
| Docker Buildx plugin | 0.39.1 | [docker/buildx](https://github.com/docker/buildx/releases) |

`versions.env` pins every artifact with the SHA-256 that upstream publishes
for it. Packages are built for x86_64 and aarch64 (DSM 7.2 platforms).

There are two ways to run it:

- **Container Manager with the upstream engine** (recommended): keep
  Synology's genuine, signed Container Manager, web interface included, and
  run it on the engine above. See
  [Container Manager with the upstream engine](#container-manager-with-the-upstream-engine).
- **The `OpenContainerManager` package**: a standalone package that replaces
  Container Manager, without its web interface. Described in the rest of
  this README.

## Container Manager with the upstream engine

`container-manager/build.sh` builds a kit, `container-manager-upstream-<version>-<arch>.tar.gz`,
attached to each release. It holds the binaries above, a `db` log driver
plugin and the scripts that put them under an installed Container Manager.
It contains nothing of Synology's. Container Manager itself cannot be
rebuilt: DSM installs a package that runs as root only when Synology has
signed it.

```sh
tar -xzf container-manager-upstream-29.10.1-2-x86_64.tar.gz
sudo sh container-manager-upstream-29.10.1-2-x86_64/install.sh
```

- **Where it goes.** The kit is copied next to the package, to
  `<volume>/@appstore/ContainerManager-upstream`. A systemd drop-in,
  `/etc/systemd/system/pkg-ContainerManager-dockerd.service.d/upstream-engine.conf`,
  makes Container Manager's dockerd unit run the kit's `dockerd`. The
  package's own engine binaries become hard links to the kit's, so the web
  interface, Compose projects, `/usr/local/bin/docker` and Synology's tools
  all use the same engine. Synology's originals are kept in the kit's
  `synology-bin`.
- **Logs.** Container Manager's web interface reads container logs straight
  from `<data-root>/containers/<id>/log.db`, a SQLite FTS4 database that
  Synology's own dockerd writes with its `db` log driver. Upstream Docker has
  no such driver, so the kit ships one as a managed plugin named `db`
  (`container-manager/dblog`): it writes the same database, schema and
  timestamps, and serves `docker logs` and `docker service logs` from it.
  Logs written by Synology's engine and by the plugin share one file. On the
  first start, before the plugin exists, dockerd runs on the `local` driver,
  installs the plugin and restarts itself on `db`.
- **Swarm.** Around every daemon restart Container Manager stops and starts
  containers one by one through its web API, Swarm tasks included: at stop
  Swarm starts replacements that dockerd then kills, and at start terminal
  tasks come back next to their replacements. `install.sh` adds a guard to
  `start-stop-status` that leaves Swarm tasks to Swarm (the original is kept
  as `start-stop-status.synology` in the kit), and dockerd's start hook drops
  Swarm tasks from the list Container Manager replays.
- **`dockerd.json`.** At every start `start-stop-status` runs Synology's
  closed `tool/updater postinst updatedockerdconf`, which rewrites
  `dockerd.json` for Synology's engine: on ext4 it writes the `aufs` storage
  driver, which upstream Docker removed. `install.sh` disables that call in
  `start-stop-status`. If `aufs` is configured anyway, the start hook runs
  dockerd on the driver whose data exists (`vfs`, or `overlay2`).
- **What else the start hook does** (`cmup prestart`): loads the
  `docker-default` AppArmor profile from a file (DSM's `apparmor_parser`
  crashes reading it from stdin), sets `DOCKER_INSECURE_NO_IPTABLES_RAW` on
  kernels without `iptable_raw`, sets `DOCKER_MIN_API_VERSION=1.24` for the
  web interface's older API calls, and writes the runtime configuration
  `/run/containermanager/dockerd.json` from Container Manager's
  `dockerd.json`: absolute `data-root`, no external `containerd` socket, and
  a 120 s `shutdown-timeout` unless one is set.
- **Container Manager updates.** An update replaces the package's files. The
  drop-in stays, so dockerd keeps running the kit's engine and never an
  older one on newer data. Run `sudo sh <volume>/@appstore/ContainerManager-upstream/install.sh`
  afterwards to link the binaries and guard `start-stop-status` again.
- **Installing Container Manager onto existing data.** When Container Manager
  is not installed yet but the data root was last used by a newer engine
  (for example after the `OpenContainerManager` package), stage the kit
  first, so that Container Manager's first start already runs it:
  `sudo sh install.sh stage /volume1`, then install Container Manager from
  Package Center, then run `sudo sh <volume>/@appstore/ContainerManager-upstream/install.sh`.
- **Removing it.** `sudo sh <volume>/@appstore/ContainerManager-upstream/install.sh uninstall`
  removes the drop-in and puts Synology's binaries back. Synology's engine
  is older than the data it then reads; the `db` logs stay readable.

Tested by hand in an XPEnology DSM 7.2.2 VM (kernel 4.4, btrfs volume) with
Container Manager 24.0.2-1543: the web interface's container, log, image,
network and project calls, Compose and Buildx, a reboot, stage and install
onto existing data, uninstall and reinstall, and Swarm services across
package stops and starts. Installed on a DS1821+ with DSM 7.4.1 Update 2,
Container Manager 24.0.2-1707 and an ext4 volume, with 22 Swarm services.

## Relationship to Synology's package

The package is named `OpenContainerManager` and declares
`install_conflict_packages="ContainerManager Docker"`. Container Manager (or
the legacy Docker package) is uninstalled first; uninstalling it without
asking it to delete its data keeps the Docker data, and this package reuses
it. `synopkg install` does not enforce the conflict, so `ocm register`
refuses to run while another package's Docker daemon is active.

- **Data root.** `ocm register` finds the directory Container Manager used
  (normally `/volume1/@docker`, behind
  `/var/packages/ContainerManager/var/docker`) and keeps it as `data-root`,
  so images, containers, volumes, networks and Swarm state carry over.
- **Settings.** Container Manager's `dockerd.json` is imported (registry
  mirrors, storage driver, address pools and so on), with three changes:
  Synology's `db` log driver becomes `local` with rotation, an external
  `containerd` socket is dropped (dockerd runs its own containerd, whose
  state lives under the data root) and `data-root` becomes an absolute path.
  The result is checked with `dockerd --validate` before it is used.
- **Containers.** Containers created by Container Manager keep their
  configuration. Any whose `hostconfig.json` still names the `db` log driver
  are switched to the configured driver before dockerd starts (upstream
  Docker has no `db` driver, so such containers would not start). The
  original file is kept next to it as `hostconfig.json.db-log-driver`.
- **What goes away.** Container Manager's web interface, its project
  (compose) manager, image update checks, terminal daemon and event watcher
  are Synology software and are not part of this package. Use `docker` and
  `docker compose` over SSH, or a web UI that runs as a container. Compose
  projects that Container Manager created are ordinary compose files in the
  `docker` shared folder: `docker compose -f /volume1/docker/<project>/compose.yaml up -d`.
- **Restarts at boot.** Container Manager restarted every container that was
  running at shutdown, including Swarm tasks, through its own API. Here,
  dockerd's restart policies decide, as on any Docker host, and Swarm alone
  manages Swarm tasks. `ocm status` lists standalone containers that have no
  restart policy; give them one (`docker update --restart unless-stopped <name>`).

## How it works

DSM 7 runs package scripts as an unprivileged package user, and dockerd must
run as root. The package therefore ships a systemd unit,
`pkg-OpenContainerManager-dockerd.service`, which an administrator installs
once with `ocm register`. It is `RequiredBy` and `PartOf` the
`pkgctl-OpenContainerManager.service` unit that Package Center generates, so
starting or stopping the package in Package Center (or with `synopkg`)
starts or stops dockerd, at boot and at shutdown included. On stop, dockerd
stops its containers and then its own containerd.

Before every start, `ocm prestart` (run by the unit as root):

- creates the data root if it is missing;
- loads the kernel modules for bridge, macvlan, VXLAN overlay networks and
  the IPVS routing mesh, through DSM's `iptablestool`, when the module files
  exist;
- sets `DOCKER_INSECURE_NO_IPTABLES_RAW=1` when the kernel has no iptables
  `raw` table (DSM kernels do not ship `iptable_raw`; Docker 28+ uses it only
  to drop packets addressed directly to container IPs from other hosts);
- loads Docker's `docker-default` AppArmor profile when AppArmor is enabled
  (see below);
- sets the iptables `FORWARD` policy to `ACCEPT`, as Container Manager does;
- migrates containers off the `db` log driver.

`daemon.json` sets `ip-forward-no-drop`, so dockerd does not change the
`FORWARD` policy either.

## AppArmor

DSM boots with AppArmor enabled. dockerd then confines containers with its
`docker-default` profile and loads that profile by piping it to
`apparmor_parser`. DSM's parser (2.9) crashes when it reads a profile from
standard input, so every container start fails with "AppArmor enabled on
system but the docker-default profile could not be loaded". (Container
Manager's own dockerd uses a profile Synology ships precompiled instead.)

The package carries the exact profile dockerd generates on DSM, rendered by
`tools/render-apparmor-profile.sh` from the `moby/profiles` code vendored in
the bundled Docker release, and `ocm prestart` loads it from the file. dockerd
finds it loaded and uses it unchanged. CI fails if the committed profile
differs from what the pinned release renders.

## Logging

- **Container logs** use the `local` driver with `max-size 20m` and
  `max-file 5`: compressed, rotated, at most 100 MB per container, and
  readable with `docker logs` and `docker service logs`. Set another driver
  in `daemon.json` if you prefer (for example `json-file` with the same
  options, or `syslog`).
- **dockerd's own log.** DSM keeps the systemd journal in RAM and does not
  forward it to syslog, so with Container Manager the daemon log was lost at
  every reboot. This package sends dockerd's output to syslog (identifier
  `dockerd`), and the package's syslog-ng rule writes it to
  `/var/packages/OpenContainerManager/var/log/dockerd.log`, rotated by DSM's
  logrotate at 10 MB, five files kept. It is not duplicated into
  `/var/log/messages`.

## Docker Swarm

- **Ports.** 2377/tcp (managers), 7946/tcp and udp (node communication) and
  4789/udp (VXLAN overlay traffic). If the DSM firewall is on, allow them:
  *Control Panel > Security > Firewall > Edit Rules > Create > Select from a
  list of built-in applications*, and pick the four "Docker Swarm" entries
  this package registers. Do not expose these ports to the internet.
- **Kernel.** DSM ships `vxlan`, `ip_vs`, `ip_vs_rr`, `xt_ipvs`, `veth`,
  `bridge` and `br_netfilter` as module files; `ocm prestart` loads them.
  Encrypted overlay networks (`--opt encrypted`) need IPsec modules that
  DSM kernels may not have.
- **Firewall reloads.** Changing DSM firewall rules rewrites the iptables
  `FORWARD` chain and removes the jumps Docker inserted there. Restart the
  package afterwards (`synopkg restart OpenContainerManager`) so dockerd
  installs them again.

## Storage driver

DSM kernels have no `overlay` module, so `overlay2` is unavailable. On a
Btrfs volume dockerd picks the `btrfs` driver, on ext4 `vfs`. A data root
that already holds images keeps the driver it was created with, and a
`storage-driver` set in Container Manager's configuration is kept. The
containerd image store is disabled (`features.containerd-snapshotter:
false`) because its default snapshotter needs `overlay` as well; images
stay in the existing store.

## Install

Requirements: DSM 7.2 or later, SSH access as an administrator, and enough
downtime for all containers to stop and start.

1. Back up what you cannot lose. Upstream Docker reads Container Manager's
   data, but going back to Container Manager's older engine afterwards is a
   downgrade, which Docker does not support (see Rollback). On a Btrfs volume
   a copy of the data root is cheap:
   `sudo synopkg stop ContainerManager && sudo cp -a --reflink=always /volume1/@docker /volume1/@docker.before-ocm`.
2. Download `OpenContainerManager-<arch>-<version>.spk` from the
   [releases](https://github.com/AppMana/open-container-manager/releases)
   and check it against `SHA256SUMS`, or build it (below).
3. Uninstall Container Manager, keeping its data: in Package Center leave
   the option to delete its data unticked, or over SSH:
   `sudo synopkg stop ContainerManager && sudo synopkg uninstall ContainerManager`.
   This keeps `/volume1/@docker`, the `docker` shared folder and its
   `dockerd.json`.
4. Install this package: Package Center > Manual Install (with *Settings >
   Trust Level* set to *Any publisher*), or over SSH:
   `sudo synopkg install OpenContainerManager-<arch>-<version>.spk`.
5. Register the Docker Engine service and start the package:

   ```sh
   sudo /var/packages/OpenContainerManager/target/bin/ocm register
   sudo synopkg start OpenContainerManager
   sudo /var/packages/OpenContainerManager/target/bin/ocm status
   ```

`docker`, `docker compose`, `docker buildx` and `docker-compose` are linked
into `/usr/local/bin` and `/usr/local/lib/docker` while the package runs.
DSM's `sudo` does not search `/usr/local/bin`; use `sudo /usr/local/bin/docker`
or add yourself to `administrators` and run `docker` without `sudo`.
Members of the `administrators` group can use the Docker socket, as with
Container Manager.

If an earlier attempt left Container Manager's dockerd running, or you added
your own systemd drop-ins or boot scripts for Container Manager
(`pkg-ContainerManager-dockerd.service.d`, `/usr/local/etc/rc.d`), remove
them first: `ocm register` refuses to run while another Docker daemon is
active.

## Upgrade

Install the newer `.spk` over the installed one (Package Center or
`sudo synopkg install`), then run `sudo /var/packages/OpenContainerManager/target/bin/ocm register`
again. It is idempotent: it keeps `daemon.json` and refreshes the systemd
unit if the new package changed it. Containers with a restart policy and
Swarm services come back on the new engine.

## Rollback

To an earlier Open Container Manager version:

```sh
sudo synopkg stop OpenContainerManager
sudo synopkg uninstall OpenContainerManager
sudo synopkg install OpenContainerManager-<arch>-<older-version>.spk
sudo /var/packages/OpenContainerManager/target/bin/ocm register
sudo synopkg start OpenContainerManager
```

Uninstalling keeps the data root and `daemon.json`.

To Synology Container Manager:

```sh
sudo synopkg stop OpenContainerManager
sudo /var/packages/OpenContainerManager/target/bin/ocm unregister
sudo synopkg uninstall OpenContainerManager
```

then install Container Manager from Package Center. It links its data root to
`/volume1/@docker` again. Its engine is older than the one that last wrote
the data, so restore the copy from step 1 of the install if anything does
not start: with both packages stopped,
`sudo mv /volume1/@docker /volume1/@docker.ocm && sudo mv /volume1/@docker.before-ocm /volume1/@docker`.
Containers that this package migrated to the `local` log driver keep it
(Docker has had the `local` driver since 18.09).

## Build

On Linux with `curl`, GNU `tar`, `gzip`, `sha256sum` and `jq`:

```sh
./build.sh            # dist/OpenContainerManager-{x86_64,aarch64}-<version>.spk and SHA256SUMS
./build.sh x86_64     # one architecture
```

Downloads are cached in `.cache/` and verified against `versions.env`. The
build is reproducible: file order, ownership and timestamps are fixed, and
timestamps come from `SOURCE_DATE_EPOCH` (default: the last commit's time),
so the same commit gives byte-identical packages.

To move to newer upstream releases:

```sh
./update-versions.sh                            # latest stable Engine, Compose and Buildx
DOCKER_VERSION=29.10.1 ./update-versions.sh     # a specific Engine version
```

It rewrites `versions.env` with the SHA-256 files upstream publishes and
re-renders the AppArmor profile for the new Engine (this step needs Go 1.22
or later). The
package version is `<Docker version>-<revision>`; the revision restarts at 1
for a new Engine and goes up when only the plugins change. Bump
`PACKAGE_REVISION` by hand for a packaging-only change. A weekly workflow
opens a pull request when upstream moves.

## Test

```sh
tests/shellcheck.sh
tests/swarm-test.sh
```

`tests/swarm-test.sh` installs the built x86_64 package into two
DSM-shaped systemd hosts (privileged containers with iptables-legacy, the
DSM package layout, an unprivileged package user and a stand-in for the
`pkgctl` unit). It checks that the package refuses to start before
registration, that `ocm register` imports a Container Manager configuration
using the `db` driver, that a container left on the `db` driver starts with
the migrated driver and `docker logs` works, and then forms a two-node
Swarm and checks an overlay network across both nodes, the ingress routing
mesh, the Swarm ports and recovery after a package restart. CI runs both,
and builds twice to check reproducibility.

## Files

| Path | Purpose |
| --- | --- |
| `/var/packages/OpenContainerManager/etc/daemon.json` | dockerd configuration, kept across upgrades and uninstall |
| `/var/packages/OpenContainerManager/var/log/dockerd.log` | dockerd log |
| `/etc/systemd/system/pkg-OpenContainerManager-dockerd.service` | the service `ocm register` installs |
| `/var/packages/OpenContainerManager/target/bin/ocm` | `register`, `unregister`, `status`, `migrate-logs` |

## License

Apache License 2.0. Docker Engine, containerd, runc, Docker Compose and
Docker Buildx are distributed under their own licenses (Apache 2.0).
