# iLogView

iLogView Core keeps a history of your HomeKit readings on a server you run. Pair the iLogView app on your iPhone or iPad to send data. Use the web panel to browse accessories and see how their readings change over time.

The current test release is **v0.1.0-beta.31**. [View the prerelease](https://github.com/dzikypl/iLogView/releases/tag/v0.1.0-beta.31) · [Browse GitHub Releases](https://github.com/dzikypl/iLogView/releases).

[Install on macOS](#install-on-macos) · [Install on Linux](#install-on-linux) · [Update](#update) · [Roll back](#roll-back-an-update)

## HomeKit monitoring

With iLogView 1.0 (63), you can use the same HomeKit accessory on several iPhones and iPads. Under **Devices**, name each device and enable its accessories and services. When an accessory cannot be identified uniquely, choose the correct assignment in the panel before enabling it. One monitoring device per home is usually enough. Starting monitoring on several devices can duplicate readings in the shared history.

Under **Accessories**, open an accessory and use the trash button to delete an optional characteristic. Confirming removes its current value, readings and errors. The service switch in iOS turns yellow if only some characteristics remain, or gray when the last one is removed. Turn the service off and back on in iOS to collect all its characteristics again. Deleted readings stay deleted.

### Scenes and automations

Update the server to **beta.31** and use iLogView **1.0 (69)** in TestFlight. On the iPhone or iPad, choose a home and turn on scene sync or logging in Settings. You can leave all accessories unselected. Excluding a scene stops future sync and logging for that scene. Previous history stays on the server.

Open **Data → Scenes** to see observed scene runs. The server stores when a scene ran, without its list of actions. If two devices report the same run, each contributes an entry. **Data → Automations** shows updates reported by HomeKit. An edit can also trigger an update, so an entry does not confirm that an automation ran.

## Requirements

- A Mac with Apple silicon or an Intel processor, or a Linux host on amd64 or arm64.
- Bash, curl and `mktemp`. If Python 3.9 or later is unavailable, the installer also uses `tar`, `stat` and either `shasum` or `sha256sum`.
- A running local Docker Engine, Docker Buildx, and Docker Compose 2.20 or later.
- A terminal for the first install, internet access for downloads, and an available TCP port. The default HTTP port is `8080`.

The installer uses a local Python interpreter if available. Otherwise it downloads a standalone interpreter for your platform and checks its SHA-256 digest before running it. It keeps the verified archive in `~/.ilogview-installer-cache` for offline rollback. Chromium and Node.js run inside the separate preview container. You can leave the host's Python and browser installations unchanged.

## Install

### Install on macOS

Your Mac runs the server. The iLogView app on an iPhone or iPad collects HomeKit readings. Keep the Mac awake and Docker running while you use the server.

Start [Docker Desktop for Mac](https://docs.docker.com/desktop/setup/install/mac-install/) or [Colima](https://colima.run/docs/installation/) with the Docker CLI, Compose and Buildx installed. Both run Linux containers for you, so you don't need to set up a separate Linux VM.

We've tested the installer with Colima on Apple silicon. Testing on a physical Intel Mac and with Docker Desktop is still pending.

Open Terminal on the Mac. Download the [macOS installer](./install-macos.sh) and check the requirements.

```bash
curl -fsSL https://raw.githubusercontent.com/dzikypl/iLogView/main/install-macos.sh -o "$HOME/install-macos.sh" &&
  /bin/bash "$HOME/install-macos.sh" --check
```

The check is read-only. Install any missing tools it lists, then run the check again. If Docker is running but the check can't reach it, use `docker context ls` to confirm that the selected context points to a local Unix socket (`unix://`).

Once the check passes, install the current beta in `~/ilogview`.

```bash
/bin/bash "$HOME/install-macos.sh" --release 0.1.0-beta.31
```

At the URL prompt, check the suggested address against your Mac's IP address. In **System Settings → Network**, select Wi-Fi or Ethernet and open **Details → TCP/IP**. [Finish setup and pair your device](#finish-setup-and-pair-your-device).

### Install on Linux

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

### Finish setup and pair your device

Enter a server URL your iPhone or iPad can reach on your local network. For example, if the server's IP address is `192.168.1.50`, enter `http://192.168.1.50:8080`. On the phone, `localhost` and `127.0.0.1` refer to the phone itself.

The installer downloads, verifies, and extracts the signed release ZIP inside a Docker container.

Set and confirm the admin password. Use at least 12 characters and at most 72 bytes. In this beta, `Nowe hasło` asks for a new password and `Powtórz hasło` asks you to repeat it.

Open the printed URL in a browser on your computer and sign in as `admin` with the password you set. Before pairing, open the same URL in Safari on the iPhone or iPad. If the login page doesn't load, check that both devices are on the same local network and that the server accepts connections on the chosen port.

In the web panel, open **Devices** (**Urządzenia** in Polish), generate a pairing QR code and scan it in the iLogView app.

## Update

**On macOS**, the first update that adds the preview service requires the current [macOS installer](./install-macos.sh). Download it to your home directory and run `cd "$HOME" && /bin/bash "$HOME/install-macos.sh" --update`. Older installers cannot verify the additional files. For later updates and rollbacks, use the saved copy in `~/ilogview/install.sh`. The `install.sh` at the root of this repository is for Linux.

```bash
cd "$HOME" && /bin/bash "$HOME/ilogview/install.sh" --update
```

**On Linux**, download the current Linux installer and run it from your home directory.

```bash
cd "$HOME" && curl -fsSL https://raw.githubusercontent.com/dzikypl/iLogView/main/install.sh -o ilogview-installer.sh && bash ./ilogview-installer.sh --update
```

On both platforms, run `--update` once to update Core and all installed modules with compatible updates in your signed catalog. The installer also checks modules when Core is already up to date. It keeps each module enabled or disabled as before. To install an optional module for the first time, open **Modules** in the web panel. The default installation directory is `~/ilogview`.

If a newer release is available, the installer shows your current version and the proposed version. Press Enter to cancel, or confirm to continue. It then asks whether to save a rollback copy of your current installation. Press Enter to make the copy. A scheduled or non-interactive check can report the available version. Applying an update requires a terminal.

The installer prepares the application and preview images while your panel is running. If you request a rollback copy, it saves the previous application image and the preview image when present. It stops the services while copying the database, settings, installed modules and application files in storage. The panel is unavailable while services stop, data is copied and the new version starts. The copy also includes the installation's managed HTTPS certificates and configuration when present. Allow enough disk space for the new copy alongside the existing one. If the requested copy fails, the installer reports the error and restarts the services that were running.

There is one rollback copy per installation, stored beside it (by default `~/ilogview.rollback/`). It contains your HomeKit data and application key. Its directories have mode `0700` and its saved files `0600`. If you skip the copy, the installer names any existing copy that it will remove after the update succeeds. You will then have no rollback copy for this update.

To select a specific published release, pass its version.

```bash
cd "$HOME" && bash "$HOME/ilogview/install.sh" --update 0.1.0-beta.31
```

For a custom installation directory, append `--directory "/path/to/ilogview"` to the update command. Run the downloaded installer **outside** the installation directory. The same command also resumes an earlier update interrupted by a working-directory (`getwd`) error.

### Roll back an update

If an upgrade fails after a rollback copy was made, the installer offers to restore it immediately. If you discover a problem later, run:

```bash
cd "$HOME" && bash "$HOME/ilogview/install.sh" --rollback
```

Check the version and time shown before confirming. **Restoring replaces the current data with the saved data. Readings and changes made after that time will be lost.** The installer restores the previous release, starts the services and checks the panel. It can do this without accessing GitHub. An interrupted restore can be retried. The copy is removed once the restored installation passes its checks.

If the installation directory is unavailable after an interruption, use the recovery script stored with the copy:

```bash
bash "$HOME/ilogview.rollback/install.sh" --rollback --directory "$HOME/ilogview"
```

## Modules

After the update, check the installed versions under **Modules** (**Moduły** in Polish). With the default catalog, an existing Dashboards installation should show **1.53.0**. If a module update fails, resolve the reported problem and run `--update` again. [Browse the module packages](./modules/).

Use a different signed HTTPS catalog by setting `ILOGVIEW_CATALOG_URL` when you run the installer. The choice is saved for future updates. Passing an empty value selects the signed catalog bundled with Core.

```bash
cd "$HOME" && ILOGVIEW_CATALOG_URL=https://catalog.example/catalog.json bash "$HOME/ilogview/install.sh" --update
cd "$HOME" && ILOGVIEW_CATALOG_URL= bash "$HOME/ilogview/install.sh" --update
```

On **Linux** with beta.26 or later, you can also switch to the bundled catalog without downloading a Core release. On macOS, use the saved `install.sh` command above with an empty `ILOGVIEW_CATALOG_URL`.

```bash
ILOGVIEW_CATALOG_URL= bash ~/ilogview/runtime.sh
```

Core reports a catalog error if a configured remote source is unavailable. Your installed modules still work.

### Design dashboards with an AI agent

Enable **Dashboards 1.53.0** first. Then install and enable **MCP 1.3.1** under **Modules** and open **MCP** to connect your agent. The agent can edit drafts and review previews with sample data. Review custom widgets before activating them, as they can contain JavaScript. Only you can activate those widgets and publish the dashboard.

### Pair an iPhone or iPad with Dashboards

With **Dashboards 1.53.0** installed and enabled, open **Devices**, generate a new pairing QR code and scan it on the iPhone or iPad using iLogView **1.0 (50)** or later. After pairing, the app saves this installation’s public key and uses it to verify the assigned board. An existing pairing with a working key continues to work after the update.

For build **1.0 (49)** or an existing pairing that is missing its key, copy the public key printed by `--update` into **Settings → Server → Dashboard signing key** once on that device. If the module is disabled, enable **Dashboards** under **Modules → Installed**. The private key stays in the server’s storage volume.

### Dashboard actions

With iLogView **1.0 (69)** and **Dashboards 1.53.0**, choose a synced HomeKit scene for a Switch, Light, Device or switch column button. Each press runs the scene once. For Apple Shortcuts, enter the exact name of a shortcut on the paired device.

In **Camera → Action button**, choose an accessory or scene and place the button on the left, in the center or on the right. Choose a tap, confirmation or hold. Hold times use whole seconds starting at 1. On the full-screen camera, release before the ring closes to cancel. Publish the board to try the action on your device. The web preview leaves controls inactive.

### Cameras and offline dashboards

Use iLogView 1.0 (63) for these features. In the web editor, add a **Camera** widget and choose a HomeKit camera enabled on the target device or configure an RTSP, HLS or MJPEG stream over a secure connection to the panel. You can set a HomeKit event to open the camera full screen for 1–300 seconds.

Open the published board once while connected. If the server goes offline, the app keeps the board and uses local HomeKit readings, controls and reachable cameras. History, server data and scheduled board changes resume when the server returns. A device learns of revoked server access when it reconnects.

## For developers

Build a panel module with a form controller or write a PHP widget that displays a HomeKit battery reading. Both guides include the complete class and instructions for trying it on a test installation. [For developers](./developers/).
