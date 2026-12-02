# Frostgrid installer

These scripts install Frostgrid as containers on one Linux host, and later update it. The container images are not part of the installer: it pulls them from a private image registry, with the username and token from your portal account.

Each version is a release of this repository, with a signed archive attached. Install from that archive: its signature is how you know the scripts are the ones we published.

In the commands below, replace the parts in `<angle brackets>`.

## Before you start

- **A Linux host with root access.** The installer knows Ubuntu, Debian, Red Hat Enterprise Linux, CentOS, Rocky Linux, AlmaLinux and Fedora. On any other system it asks whether to continue.
- **Podman.** The installer installs it from the system's package repositories, together with what rootless Podman needs.
- **Outbound HTTPS** from the host to GitHub, for this archive, to `frostgrid.io`, for the key that checks it, and to the image registry, by default `registry.gitlab.com`. The installer also fetches the base images of runtime environments from `registry.access.redhat.com`. If that fetch fails the install goes on, and `./manage.sh pull-base-images` fetches them later.
- **Port 8443/tcp** open to the people who will use Frostgrid. If firewalld is running, the installer opens the port.
- **Your registry username and token**, from the portal.

The installer creates a system user `frostgrid` (UID 1500), keeps everything under `/opt/frostgrid` and writes container logs to `/var/log/frostgrid`.

## 1. Download and verify the installer

```bash
curl --proto '=https' -fLO https://github.com/frostgrid-io/frostgrid-installer/releases/download/<version>/frostgrid-installer-<version>.tar.gz
curl --proto '=https' -fLO https://github.com/frostgrid-io/frostgrid-installer/releases/download/<version>/frostgrid-installer-<version>.tar.gz.sig
```

Both files are attached to the release `<version>`. GitHub also offers a "Source code" download with every release. That one is not signed, so do not install from it.

Every archive is signed. Fetch the public key from our website, which is a different server from GitHub, and check the signature:

```bash
curl --proto '=https' -fLO https://frostgrid.io/keys/installer-signing-key.pub.pem
openssl dgst -sha256 -verify installer-signing-key.pub.pem -signature frostgrid-installer-<version>.tar.gz.sig frostgrid-installer-<version>.tar.gz
```

The answer must be `Verified OK`. On any other answer, do not unpack the archive: download it again, and contact us if it fails a second time. The installer runs as root, so this check is worth the minute it takes.

## 2. Install

```bash
tar xzf frostgrid-installer-<version>.tar.gz
cd frostgrid-installer-<version>/scripts
sudo ./install.sh
```

- **Run it from the `scripts` folder.** The installer finds its configuration files relative to that folder.
- **The version.** Each installer installs its own version: the one in its file `VERSION`, which is also in the archive's name. It checks that the registry has that version before it pulls anything. `--version <version>` names another one, but the scripts and service files are still those of this installer, so take the installer of the version you want instead.
- **If the installer stops,** it says why. Up to the point where it pulls the images, fix what it names and run it again. If it stopped later, after containers were made, clear them first with `sudo ./manage.sh cleanup`, answering yes to both questions, and then run it again: the second question empties the database, which a new run sets up afresh.
- **The registry login.** The images are private, so the installer needs your username and token. Run from a terminal, it asks for them. There are two ways to install without that prompt, for example from a script.

  Hand them over in two variables:

  ```bash
  read -rsp 'Token: ' REGISTRY_PASSWORD; echo
  export REGISTRY_PASSWORD REGISTRY_USER='<username>'
  sudo --preserve-env=REGISTRY_USER,REGISTRY_PASSWORD ./install.sh
  ```

  The first line reads the token without showing it, so it is in no shell history. `sudo` drops exported variables unless it is told to keep them, which is what `--preserve-env` does. A token written on the `sudo` line itself would work too, but every user of the host could read it in the process list while the installer runs.

  Or log in to the registry as root before you start. Podman asks for the username and the token, and the installer copies that login to the user Frostgrid runs as:

  ```bash
  sudo podman login registry.gitlab.com
  sudo ./install.sh
  ```

  With no login and no terminal to ask on, or if the registry refuses the username and token, the installer stops before it pulls anything.
- **Behind a proxy,** give it the same way: `sudo https_proxy=http://<proxy>:<port> ./install.sh`. It is used for the downloads only and is not passed into the Frostgrid containers.

When the installer finishes it prints the address, `https://<host>:8443`. The certificate is self-signed, so the browser warns on the first visit.

## 3. Update

Each version has its own installer archive, and an update uses the scripts and service files of the archive it is run from. So an update starts like an install:

1. Download and verify the archive of the new version, as in step 1.
2. Unpack it and run the update from its `scripts` folder:

   ```bash
   tar xzf frostgrid-installer-<new version>.tar.gz
   cd frostgrid-installer-<new version>/scripts
   sudo ./manage.sh update
   ```

The update takes the host to the version of the installer it is run from. Before it stops anything, it prints the registry it will use, checks the login and checks that every image of that version is there. If one of these fails, Frostgrid keeps running as it was. The new version must be higher than the installed one. The database is backed up to `/opt/frostgrid/backups` before its container is replaced.

The login stored at install time is used again, so an update normally asks for nothing.

## Renewing a token

A token is needed only to pull images. An installed Frostgrid keeps running when its token expires; the next update is what fails, with `Cannot read ... from the registry. Check the login.`

Give the new token once, with the update:

```bash
read -rsp 'New token: ' REGISTRY_PASSWORD; echo
export REGISTRY_PASSWORD REGISTRY_USER='<username>'
sudo --preserve-env=REGISTRY_USER,REGISTRY_PASSWORD ./manage.sh update
```

A username and token given this way replace the stored login. If the registry refuses them, the update stops and nothing on the host has changed.

## Using another registry

By default the images come from our registry, `registry.gitlab.com/frostgrid/frostgrid`. Two settings point the installer and the update at another one, for example a mirror inside your network:

- `FROSTGRID_REGISTRY`: the registry and the project that hold the images, without `https://`.
- `FROSTGRID_REGISTRY_TLS_VERIFY=false`: only for a registry on your own network whose certificate cannot be checked. Leave it out in every other case: without the check, the token goes to whichever server answers.

For example, for a registry at `registry.example.internal:5050` with the images under `mirror/frostgrid`:

```
FROSTGRID_REGISTRY=registry.example.internal:5050/mirror/frostgrid
FROSTGRID_REGISTRY_TLS_VERIFY=false
```

- **At install,** give them on the `sudo` line: `sudo FROSTGRID_REGISTRY=... FROSTGRID_REGISTRY_TLS_VERIFY=false ./install.sh`. The installer writes them to `/opt/frostgrid/configs/env.production`, and every later update reads them there.
- **On a host that is already installed,** add the two lines to `/opt/frostgrid/configs/env.production` before the next update.

A value given on the command line wins over the line in `env.production`.

## Day to day

Run these from the `scripts` folder, as root:

| Command | What it does |
|---|---|
| `./manage.sh status` | Shows the state of every service |
| `./manage.sh logs <service>` | Follows one service's log: `postgres`, `valkey`, `action-runner`, `backend`, `celery` or `frontend` |
| `./manage.sh restart` | Restarts Frostgrid |
| `./manage.sh troubleshoot` | Prints the state of the pod and its containers, and the last lines of each container's log |

The open-source notices of the container images come with each version: the installer puts them under `/opt/frostgrid/compliance`.

## Licence

Copyright 2026 Frostgrid.

The scripts in this repository are licensed under the Apache License, Version 2.0: see `LICENSE`. That licence covers these scripts only. The Frostgrid container images are not open source, and their use is covered by your licence agreement with us. Nothing here gives a right to the Frostgrid name or logo.
