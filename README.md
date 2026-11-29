# iLogView

iLogView Core keeps a history of your HomeKit readings on a server you run. Pair the iLogView app on your iPhone or iPad to send data. Use the web panel to browse accessories and see how their readings change over time.

The current test release is **v0.1.0-beta.25**. [View the prerelease](https://github.com/dzikypl/iLogView/releases/tag/v0.1.0-beta.25) · [Browse GitHub Releases](https://github.com/dzikypl/iLogView/releases).

## Requirements

- A Linux host on amd64 or arm64.
- Bash, Python 3.9 or later, curl, and standard Linux utilities including `mktemp`.
- A running local Docker Engine, Docker Buildx, and Docker Compose 2.20 or later.
- A terminal for the first install, internet access for downloads, and an available TCP port. The default HTTP port is `8080`.

## Install

Download the installer on your Linux host.

```bash
curl -fsSL -o install.sh https://raw.githubusercontent.com/dzikypl/iLogView/main/install.sh
```

Check the host requirements before installing.

```bash
bash install.sh --check
```

The check is read-only and lists any missing requirements. Install any missing tools yourself and resolve the other reported issues. Run `bash install.sh --check` again. Once the check passes, run the installer in your terminal.

```bash
bash install.sh
```

Enter a server URL your iPhone or iPad can reach over the network. If your server's LAN address is `192.168.1.50`, enter `http://192.168.1.50:8080`.

The installer downloads, verifies, and extracts the signed release ZIP inside a Docker container.

Set and confirm the admin password. Use at least 12 characters and at most 72 bytes. In this beta, `Nowe hasło` asks for a new password and `Powtórz hasło` asks you to repeat it.

The installer prints the web panel URL and port. Open that URL and sign in as `admin` with the password you set. In **Devices** (**Urządzenia** in Polish), generate a QR code to pair the iLogView app.

## Update

The default installation directory is `~/ilogview`. Run the installed script to update to the latest release.

```bash
bash ~/ilogview/install.sh --update
```

To select a specific release, pass its version.

```bash
bash ~/ilogview/install.sh --update 0.1.0-beta.25
```

Updates keep your admin password, data, and Docker volumes. The installer rejects downgrades.

## Modules

Open **Modules** (**Moduły** in Polish) in the web panel. Choose a package from the built-in catalog and install it there. [Browse the module packages](./modules/).
