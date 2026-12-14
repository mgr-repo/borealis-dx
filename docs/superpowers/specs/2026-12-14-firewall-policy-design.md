# Firewall Policy Design

**Status:** Revised after architecture, security, and ublue Aurora review
**Date:** 2026-12-14

## Context

The image is based on `ghcr.io/ublue-os/aurora-dx:latest` (Universal Blue
Aurora DX / Fedora Workstation). Out of the box, two layers broaden host
network exposure:

1. **Firewalld `FedoraWorkstation` zone:**
   - Fedora's vendor `/usr/lib/firewalld/zones/FedoraWorkstation.xml` allows
     `dhcpv6-client`, `ssh`, `samba-client`, TCP and UDP ports `1025–65535`,
     and intra-zone `<forward/>`.
   - Upstream `ublue-os/aurora` (`build_scripts/base/16-override-install.sh`)
     additionally runs `firewall-offline-cmd --service=samba --service=samba-client`,
     which bakes an `/etc/firewalld/zones/FedoraWorkstation.xml` override into
     the base image (deployed as `/usr/etc/firewalld/zones/FedoraWorkstation.xml`)
     that also opens Samba server ports.
2. **Container port publishing (Docker CE and rootful Podman):**
   - `aurora-dx` enables IP forwarding and ships Docker CE and Podman.
   - Rootless Podman respects `firewalld`'s `INPUT` chain, so locking down
     `FedoraWorkstation` blocks external access to rootless Podman ports.
   - However, Docker CE (`dockerd`) and rootful Podman (`netavark`) insert
     NAT/FORWARD rules that **bypass `firewalld`'s `INPUT` chain**. Publishing
     a port with `-p 8080:80` or Compose `ports: ["8080:80"]` binds `0.0.0.0`
     by default and exposes the container service to the entire LAN/Wi-Fi even
     when `FedoraWorkstation` drops unsolicited inbound traffic.

The desired behavior is to minimize attack surface by default—both on clean
installations and on existing installations with no local customizations—while
keeping developer tools (Docker, Podman, libvirt, devcontainers, sshuttle)
working with container services restricted to this machine (`127.0.0.1`) by
default. Locally modified `/etc` configurations must not be silently
overwritten on upgrade; existing machines with custom firewalld rules get an
explicit `ujust firewall-rules-reset` command to opt into the image defaults.

## Requirements

- Apply the strict firewalld policy automatically on clean installations **and**
  on existing installations whose `/etc/firewalld/zones/FedoraWorkstation.xml`
  has not been locally customized (leveraging ostree's 3-way `/etc` merge).
- Preserve locally customized `/etc/firewalld` overrides (and any locally
  customized `/etc/docker/daemon.json` or `/etc/containers/` overrides) during
  image upgrades.
- Support printing to network printers, including local-network printer
  discovery (`mdns`); do not configure this machine as a print server.
- Preserve KDE Connect over the network (`kdeconnect`).
- Do not allow inbound SSH, enable `sshd`, allow Samba server or NetBIOS
  (`samba`, `samba-client`), retain the `1025–65535` high-port range, or
  enable intra-zone forwarding (`<forward/>`) or masquerading in
  `FedoraWorkstation`.
- Keep Docker, Podman, libvirt, and developer workflows functional, and ensure
  ports published by Docker and Podman without an explicit host bind IP are
  accessible only from this machine (`127.0.0.1`) by default.
- Scope firewalld rules to interfaces assigned to `FedoraWorkstation`. This is
  not a source-CIDR allowlist; untrusted networks (such as public Wi-Fi)
  should be assigned to the `public` or `drop` zone per connection in
  NetworkManager / KDE Network Settings.
- Provide a manually invoked `ujust firewall-rules-reset` command for existing
  installations with local firewalld customizations. It must back up all local
  firewalld configuration to the invoking user's home directory (`0600`, owned
  by that user) before performing a full firewalld reset and restarting
  `docker.service` if currently active.

`~/.ssh/config` configures outbound SSH client connections; it does not enable
incoming SSH. Incoming SSH requires a server listening (normally `sshd`, which
remains disabled) and a firewall rule.

## Approaches considered

1. **Replace `/usr/lib/firewalld/zones/FedoraWorkstation.xml`, remove Aurora's
   baked `/etc/firewalld/zones/FedoraWorkstation.xml` override, and configure
   `127.0.0.1` default port binding for Docker & Podman — selected.**
   - Removing Aurora's `/etc/firewalld/zones/FedoraWorkstation.xml` (and
     `.old`) in the image build is **mandatory**: otherwise `/etc` continues to
     shadow `/usr/lib/firewalld/zones/FedoraWorkstation.xml` on both clean
     installs and upgrades.
   - With `/etc/firewalld/zones/FedoraWorkstation.xml` removed from the image's
     `/usr/etc`, ostree's 3-way `/etc` merge automatically removes the
     unmodified Aurora override on existing machines during `bootc upgrade`
     (activating the strict `/usr/lib` default), while preserving the file on
     machines where the user modified it locally.
   - Setting default port-binding IPs to `127.0.0.1` in Docker and Podman keeps
     container workflows (`localhost:<port>`, `docker compose`, devcontainers,
     outbound container networking) working cleanly while ensuring published
     ports do not bypass `firewalld` by default, and still permits explicit
     `-p 0.0.0.0:HOST:CONTAINER` opt-in when LAN access is intentionally needed.
2. **Alternative not selected: Add a new zone and make it the default.** This
   preserves Fedora's zone definition but adds default-zone and NetworkManager
   assignment complexity without improving upgrade semantics.
3. **Alternative not selected: Mutate local `/etc/firewalld` automatically on
   first boot.** This risks clobbering machine-specific firewall rules and
   conflicts with ostree's declarative `/usr` + 3-way `/etc` model.
4. **Alternative not selected: Block Docker published ports solely via custom
   `DOCKER-USER` / nftables rules.** Maintaining custom forward hooks across
   Docker and firewalld reloads is brittle and makes per-container overrides
   awkward compared to binding published ports to `127.0.0.1` by default.

## Policy

### 1. Firewalld vendor zone (`FedoraWorkstation`)

Install a project-managed `FedoraWorkstation.xml` into
`/usr/lib/firewalld/zones/FedoraWorkstation.xml` (`0644 root:root`) and remove
`/etc/firewalld/zones/FedoraWorkstation.xml` and
`/etc/firewalld/zones/FedoraWorkstation.xml.old` from the image during build.

The zone permits only:

- `dhcpv6-client` — DHCPv6 client traffic (UDP 546, `fe80::/64`).
- `mdns` — multicast DNS (UDP 5353, `224.0.0.251` / `ff02::fb`) for
  local-network printer discovery.
- `kdeconnect` — KDE Connect's TCP/UDP port range (`1714–1764`). Note the
  exact firewalld service name has **no hyphen**
  (`/usr/lib/firewalld/services/kdeconnect.xml`).

Do not include the `1025–65535` TCP/UDP port range, `ssh`, `samba`,
`samba-client`, inbound CUPS/IPP, `<forward/>`, or `<masquerade/>`.

- Printing to a network printer is outbound client-initiated; inbound CUPS/IPP
  is unnecessary unless the machine is intentionally sharing a printer, and
  `cups-browsed.service` remains disabled.
- Removing `<forward/>` disables intra-zone packet forwarding between
  interfaces in `FedoraWorkstation`—a meaningful hardening win on `aurora-dx`
  where IP forwarding is enabled for containers. Docker (`docker` zone +
  `docker-forwarding` policy), libvirt (`libvirt` / `libvirt-routed` zones),
  and NetworkManager hotspots (`nm-shared` zone) use their own dedicated zones
  and policies.
- Preserve `/etc/firewalld/firewalld.conf -> firewalld-workstation.conf`
  (`DefaultZone=FedoraWorkstation`, `FirewallBackend=nftables`,
  `IPv6_rpfilter=loose`).

The zone is interface-scoped and does not restrict service sources to a
particular subnet. On untrusted networks (such as public Wi-Fi), users should
assign the Wi-Fi connection profile to the `public` or `drop` firewall zone in
KDE System Settings → Networks so `kdeconnect` and `mdns` are not exposed.

### 2. Localhost-only container port publishing defaults

#### Docker CE (`/etc/docker/daemon.json`)

Ship `/etc/docker/daemon.json` (`0644 root:root`) in the image:

```json
{
  "ip": "127.0.0.1",
  "default-network-opts": {
    "bridge": {
      "com.docker.network.bridge.host_binding_ipv4": "127.0.0.1"
    }
  }
}
```

- `"ip": "127.0.0.1"` sets the default host bind address for the default
  `bridge` (`docker0`) network.
- `"default-network-opts"` applies `host_binding_ipv4=127.0.0.1` to all newly
  created user-defined bridge networks (including `docker compose up` project
  networks and `docker network create`).
- Installed as `/etc/docker/daemon.json` rather than a `docker.service` CLI
  flag drop-in so user edits to `daemon.json` never collide with daemon flags
  and prevent `dockerd` from starting.
- Via ostree's 3-way `/etc` merge, clean installs and existing installs without
  a custom `/etc/docker/daemon.json` receive this file automatically on
  upgrade; existing custom `daemon.json` files are preserved.
- **Upgrade caveat:** User-defined Docker bridge networks created *before* this
  config takes effect keep their original options until recreated (e.g.,
  `docker compose down && docker compose up`). Explicit
  `-p 0.0.0.0:HOST:CONTAINER` overrides the default when external access is
  intentionally required.

#### Podman (`/usr/share/containers/containers.conf.d/50-borealis-localhost-ports.conf`)

Ship a vendor drop-in under `/usr/share/containers/containers.conf.d/`
(`0644 root:root`):

```toml
[network]
default_host_ips = ["127.0.0.1"]
```

- As a `/usr` vendor drop-in, it activates automatically on clean installs and
  all upgrades for both rootless and rootful Podman, without touching `/etc`.
- Users can override it in `/etc/containers/containers.conf(.d)`,
  `~/.config/containers/containers.conf(.d)`, or per container via explicit
  `-p 0.0.0.0:HOST:CONTAINER`.

## Existing installations

Existing installations that have **not** modified
`/etc/firewalld/zones/FedoraWorkstation.xml` or `/etc/docker/daemon.json`
locally receive the strict firewalld zone and localhost-only container defaults
automatically on `bootc upgrade` (via ostree 3-way `/etc` merge and `/usr`
vendor files).

For existing installations that **do** have local `/etc/firewalld`
customizations—or want a clean reset to image defaults—provide a manually
invoked `ujust firewall-rules-reset` recipe backed by a script under
`/usr/share/ublue-os/just/scripts/`.

### Reset script behavior and safety invariants

1. **Unprivileged & interactive invocation guard:** Refuse to run if launched
   as root (`[[ $EUID -eq 0 ]]`) so backups never land in `/root`, and abort if
   stdin is not an interactive TTY (`[[ ! -t 0 ]]`).
2. **Disclosure & confirmation (before `sudo`):** Clearly explain that:
   - All local `/etc/firewalld` overrides, custom zones, policies, services,
     ipsets, helpers, icmptypes, and direct rules will be removed.
   - Reloading `firewalld` discards runtime-only firewall rules (including
     active rootful Podman/netavark rules).
   - If `docker.service` is currently active, it will be restarted after the
     reload so Docker recreates its `docker` zone and `docker-forwarding`
     policy (briefly interrupting running container networking).
   - Ask for explicit confirmation before requesting elevation.
3. **Sudo elevation:** Authenticate with `sudo -v` only after confirmation;
   fail clearly without making any changes if elevation is denied.
4. **User-owned, mode-`0600` backup:** Create a timestamped archive of
   `/etc/firewalld` in the invoking user's `$HOME` by streaming from root to
   stdout and writing as the unprivileged user under `umask 077`
   (e.g., `sudo tar -C /etc -czf - firewalld > "$backup_path"`). This avoids
   root writing or `chown`ing inside `$HOME`, guarantees `0600` permissions
   (matching the sensitivity of `0750 root:root` `/etc/firewalld/*` dirs), and
   leaves the file owned by the invoking user. Verify archive readability
   (`tar -tzf "$backup_path" >/dev/null`) and print its location. Abort without
   modifying configuration if creation or verification fails.
5. **Root-only rollback snapshot:** Before mutating `/etc/firewalld`, create a
   root-only temporary snapshot (`0700 root:root`, cleaned up on exit)
   preserving permissions, ownership, symlinks, and SELinux contexts so
   rollback never reads back from user-writable `$HOME`.
6. **Reset `/etc/firewalld` without `firewall-cmd --reset-to-defaults`:**
   Do **not** invoke `firewall-cmd --reset-to-defaults`, because firewalld's
   built-in reset overwrites `firewalld.conf` with hardcoded fallback defaults
   (`DefaultZone=public` and `IPv6_rpfilter=strict`), breaking Fedora
   Workstation's `firewalld-workstation.conf` (`DefaultZone=FedoraWorkstation`,
   `IPv6_rpfilter=loose`, needed for VPNs/Tailscale/containers). Instead, with
   `sudo`:
   - Remove user-managed XML and `.old` files inside
     `/etc/firewalld/{zones,policies,services,helpers,icmptypes,ipsets}` and
     `/etc/firewalld/direct.xml*`, preserving the directories, their
     `0750 root:root` permissions, and `firewalld_etc_rw_t` SELinux labels.
   - Restore `/etc/firewalld/firewalld-workstation.conf` from
     `/usr/etc/firewalld/firewalld-workstation.conf` if missing or altered, and
     ensure `/etc/firewalld/firewalld.conf` symlinks to
     `firewalld-workstation.conf`.
   - Ensure SELinux labels on `/etc/firewalld` are intact
     (`restorecon -RF /etc/firewalld`).
7. **Reload, verify, and atomic rollback on failure:** Reload firewalld
   (`sudo firewall-cmd --reload`) and verify `firewall-cmd --get-default-zone`
   returns `FedoraWorkstation`. If reload or verification fails, restore
   `/etc/firewalld` from the root-only snapshot, run
   `restorecon -RF /etc/firewalld`, reload `firewalld`, and exit non-zero with
   a clear error message pointing to the saved backup in `$HOME`.
8. **Restore Docker zone when active:** If
   `systemctl is-active --quiet docker.service`, restart `docker.service` with
   `sudo systemctl restart docker.service` so `dockerd` immediately recreates
   `/etc/firewalld/zones/docker.xml` and
   `/etc/firewalld/policies/docker-forwarding.xml` and restores container bridge
   networking. Report explicitly if restarting Docker fails. (When Docker is
   not running, `docker.socket` activation recreates the zone automatically on
   next `docker` invocation.)

The command must not run automatically, alter NetworkManager connection
profiles, modify `/etc/docker/daemon.json`, or enable/disable `sshd`.
Interfaces explicitly assigned to another zone by NetworkManager remain
assigned there. Users with a pre-existing custom `/etc/docker/daemon.json`
should merge `"ip": "127.0.0.1"` and `"default-network-opts"` from
`/usr/etc/docker/daemon.json` manually if desired.

## Repository integration

- Add `files/firewalld/zones/FedoraWorkstation.xml`.
- Add `files/docker/daemon.json`.
- Add `files/containers/containers.conf.d/50-borealis-localhost-ports.conf`.
- Add an ordered build task `build_files/tasks/05-configure-firewall.sh`
  (running **after** package-install tasks `01–04` and **before**
  `17-cleanup.sh`) to:
  - Install `FedoraWorkstation.xml` (`0644`) into
    `/usr/lib/firewalld/zones/FedoraWorkstation.xml`.
  - Remove `/etc/firewalld/zones/FedoraWorkstation.xml` and
    `/etc/firewalld/zones/FedoraWorkstation.xml.old`.
  - Install `daemon.json` (`0644`) into `/etc/docker/daemon.json`.
  - Install `50-borealis-localhost-ports.conf` (`0644`) into
    `/usr/share/containers/containers.conf.d/50-borealis-localhost-ports.conf`.
  - Run build-time fail-fast validation checks (see Validation below).
- Add `files/scripts/firewall-rules-reset.sh` and `files/ujust/firewall.just`,
  import `firewall.just` from `files/ujust/60-custom.just`, and install both in
  `build_files/tasks/02-install-just-scripts.sh`.
- Document the automatic defaults, ostree `/etc` upgrade behavior,
  `ujust firewall-rules-reset`, container `127.0.0.1` port-binding defaults
  (including explicit `-p 0.0.0.0:...` opt-in and recreating older Compose
  networks), and assigning untrusted Wi-Fi connections to `public`/`drop` in
  `README.md`.

## Validation

### Build-time checks (fail the image build on error)

Inside `build_files/tasks/05-configure-firewall.sh` (plus `bootc container lint`
in `Containerfile`):

- Run `firewall-offline-cmd --check-config`.
- Assert `[[ ! -e /etc/firewalld/zones/FedoraWorkstation.xml ]]`.
- Assert `firewall-offline-cmd --get-default-zone` equals `FedoraWorkstation`.
- Assert `firewall-offline-cmd --zone=FedoraWorkstation --list-all` contains
  only `dhcpv6-client`, `mdns`, and `kdeconnect`, with no open ports,
  `forward: no`, and `masquerade: no`.
- Validate `/etc/docker/daemon.json` syntax with `jq empty`.

### Repository linting

- Run `just check` (validates `Justfile` and `files/ujust/*.just` formatting
  and syntax).
- Run `just lint` (`shellcheck` across all `*.sh` scripts, including
  `05-configure-firewall.sh` and `firewall-rules-reset.sh`).

### Runtime / VM verification

- **Clean install & upgrade:** Verify clean installs and unmodified existing
  installs automatically get the strict `FedoraWorkstation` zone and
  `127.0.0.1` container defaults, while locally modified
  `/etc/firewalld/zones/FedoraWorkstation.xml` and `/etc/docker/daemon.json`
  are preserved across upgrades.
- **Container port exposure:** Verify `docker run -p 8080:80`, a fresh
  `docker compose` stack, rootless `podman run -p 8080:80`, and rootful
  `sudo podman run -p 8080:80` all bind `127.0.0.1:8080` only (reachable from
  the host, unreachable from another LAN host), and verify explicit
  `-p 0.0.0.0:8080:80` works when intentionally specified.
- **DX networking compatibility:** Verify Docker container internet egress,
  inter-container DNS, `libvirt`, and `teamspace-sshuttle.sh` (including
  `--docker`) work with `<forward/>` removed from `FedoraWorkstation`.
- **Reset script edge cases:** Verify refusal when run as root or without a
  TTY, abort on declined confirmation or denied `sudo`, `0600` user-owned
  backup creation and verification, preservation of `IPv6_rpfilter=loose` and
  `DefaultZone=FedoraWorkstation`, SELinux-preserving rollback on simulated
  reload failure, and automatic `docker.service` restart restoring `docker.xml`
  / `docker-forwarding.xml` when Docker is active.

