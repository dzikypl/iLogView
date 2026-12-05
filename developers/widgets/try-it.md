# Run the Battery Level widget

Use an isolated self-hosted Core `0.1.0-beta.26` instance with a fresh module registry. Dashboards `1.17.0` discovers native widget classes inside its own package. For this exercise, build a local copy with the example class and install it through the module manager. [Complete widget class and method guide](./README.md).

## Build the local package

Clone the public repository, or open an existing checkout containing the example and the original Dashboards package. Run these commands from its root in Bash with `zip`, `unzip` and `jq`.

```bash
(
  set -e
  upstream=modules/dashboards-1.17.0.zip
  build=$(mktemp -d "${TMPDIR:-/tmp}/ilogview-widget.XXXXXXXX")
  version=1.17.0-dev.1
  package="dashboards-$version.zip"

  mkdir "$build/src"
  cp "$upstream" "$build/$package"
  cp developers/widgets/examples/battery-level/BatteryLevelWidget.php "$build/src/"
  unzip -p "$upstream" module.json | jq --arg version "$version" '.version = $version' > "$build/module.json"

  cd "$build"
  zip -q -X "$package" module.json src/BatteryLevelWidget.php
  unzip -tq "$package"
  printf 'Upload %s/%s\n' "$PWD" "$package"
)
```

The copy keeps the module ID `dashboards`, adds `src/BatteryLevelWidget.php` and uses the local version `1.17.0-dev.1`. Core accepts upgrades to higher versions. If the test instance already runs the official `1.17.0`, use a fresh instance for this exercise. [Original Dashboards package](../../modules/dashboards-1.17.0.zip).

## Install and show the reading

1. Sign in as `admin`. Open **Modules → Add module** (**Moduły → Dodaj moduł**). Select the ZIP at the printed path, confirm that you trust its code and submit it. This is the local package you just built.
2. In **Operations** (**Operacje**), refresh until the module worker reports **Completed** (**Zakończona**). In **Installed** (**Zainstalowane**), enable **Dashboards** (**Dashboardy**) and check that its installed version is `1.17.0-dev.1`.
3. Open a dashboard draft for a paired device with Dashboards enabled. Choose a space on the grid, open the gallery and look for **Battery level** (**Poziom baterii**). Its gallery example uses a sample value of 72.
4. Insert the widget and assign a readable **Battery Level** characteristic from a paired HomeKit accessory. Save the draft and open its preview to see the accessory's latest reading. The percentage in the gallery and the reading on your board can differ.

## Try your next edit

Edit the example PHP file in your checkout. For a visible test, change the gallery sample from `72` to `45` in `EXAMPLE`. In the build command, change `version=1.17.0-dev.1` to `version=1.17.0-dev.2`, rebuild, and upload the new ZIP through **Add module**. Once the operation is complete, reopen the gallery. The sample now shows 45 and the board still uses the assigned accessory's own reading. Keep `TYPE` stable so saved tiles continue to use your class.

After installation you can delete the temporary build directory printed by the command. Keep the PHP source for your next change. Installing an official Dashboards update later replaces the local module code. Rebuild and test your class against that package if you want to carry it forward.
