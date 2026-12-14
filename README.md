# Borealis DX

This repository contains a custom Universal Blue Aura DX-based distro built for testing and experimentation.
It is a fork of the Universal Blue `image-template` for bootc container images.

- Based on Universal Blue Aurora: https://github.com/ublue-os/aurora
- Built from the Universal Blue `image-template` pattern for custom bootc images
- Intended for testing, development, and experimentation with the Aurora DX stack

## About this repo

`borealis-dx` is my experimentation environment for building a custom Universal Blue Aurora DX.

This repo includes:
- `Containerfile` for defining the custom image build
- `build_files/build.sh` for install-time package additions and distro customizations
- `Justfile` for local build, image management, and VM workflows
- `disk_config/` for optional ISO and VM image generation
- GitHub Actions workflows for building, signing, and publishing the OCI image


## Getting started

1. Review `Containerfile` and `build_files/build.sh` to understand what is installed and configured.
2. Use the `Justfile` commands to build and test the image locally.
3. If you want to generate bootable media, update `disk_config/iso.toml` and run the disk build workflow.

## Firewall & Container Networking Defaults

`borealis-dx` tightens the default workstation firewall and container port-publishing rules compared to stock Fedora Workstation / Aurora DX:

- **Hardened `FedoraWorkstation` zone (`/usr/lib/firewalld/zones/FedoraWorkstation.xml`):**
  - Permits only `dhcpv6-client`, `mdns` (local-network printer discovery), and `kdeconnect` (TCP/UDP `1714–1764`).
  - Removes the stock `1025–65535` TCP/UDP port range, `ssh`, `samba`, `samba-client`, and intra-zone `<forward/>`.
  - Aurora's baked `/etc/firewalld/zones/FedoraWorkstation.xml` override is removed from the image so clean installs—and existing installs that have not modified `FedoraWorkstation.xml` locally—receive the strict defaults automatically via ostree's 3-way `/etc` merge.
  - **Untrusted networks (public Wi-Fi):** `FedoraWorkstation` is interface-scoped, not source-CIDR restricted, so `mdns` and `kdeconnect` remain reachable on any network using the default zone. Assign untrusted Wi-Fi profiles to the `public` or `drop` zone in **KDE System Settings → Networks**.
- **Localhost-only container port defaults (`127.0.0.1`):**
  - **Docker CE (`/etc/docker/daemon.json`):** Binds ports published without an explicit host IP (`-p 8080:80`, Compose `ports: ["8080:80"]`) to `127.0.0.1` on both the default `bridge` and newly created user-defined bridge networks. Existing user-defined Compose networks created before upgrading must be recreated (`docker compose down && docker compose up`) to inherit the new default.
  - **Podman (`/usr/share/containers/containers.conf.d/50-borealis-localhost-ports.conf`):** Sets `default_host_ips = ["127.0.0.1"]` for both rootless and rootful Podman.
  - To intentionally expose a container port to the LAN, specify an explicit bind address such as `-p 0.0.0.0:8080:80`.
- **Resetting customized existing installations (`ujust firewall-rules-reset`):**
  - Machines with local `/etc/firewalld` overrides keep those overrides across upgrades.
  - Run `ujust firewall-rules-reset` as your regular user (do not use `sudo`) to create a verified `0600` backup archive of `/etc/firewalld` in `$HOME`, clear local firewalld overrides, restore `FedoraWorkstation` (`IPv6_rpfilter=loose`), reload `firewalld`, and restart `docker.service` if it is currently running so Docker recreates its `docker` zone and forwarding policy.
  - If you have a pre-existing custom `/etc/docker/daemon.json`, merge `"ip": "127.0.0.1"` and `"default-network-opts"` from `/usr/etc/docker/daemon.json` manually if desired.


---

## Links

- Universal Blue Aurora: https://github.com/ublue-os/aurora
- Universal Blue `image-template`: https://github.com/ublue-os/bootc
- bootc project: https://github.com/bootc-dev/bootc
