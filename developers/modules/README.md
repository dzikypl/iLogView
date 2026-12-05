# Build a panel module

Hello Panel adds a page to the iLogView menu. Use a test instance and sign in as `admin`. This guide uses Core `0.1.0-beta.26`. A fresh installation uses Polish. With the Languages module enabled, you can also follow the English labels below. [Install Core](../../README.md#install) · [Example source](examples/hello-panel/).

## Build the ZIP

Clone the public repository to get the example.

```bash
git clone --depth 1 https://github.com/dzikypl/iLogView.git
cd iLogView
```

From the root of the checkout, build the package with `zip` and inspect it with `unzip`.

```bash
version=1.0.0
archive="$(mktemp -d)/hello-panel-$version.zip"
(
  cd developers/modules/examples/hello-panel &&
  zip -X "$archive" module.json bootstrap.php routes.php lang/pl.json lang/en.json views/index.blade.php
)
unzip -l "$archive"
```

The first line of the listing shows the full path to the ZIP in a temporary directory. Select that file when uploading. Check that `module.json` sits at the root of the ZIP alongside the other files and directories.

## Install and enable

1. In the web panel, open **Modules** (**Moduły**) and click **Add module** (**Dodaj moduł**).
2. Select `hello-panel-1.0.0.zip` in **Module package** (**Paczka modułu**). Review the files before checking the box that begins **I trust the author of this package** (**Ufam autorowi tej paczki**). PHP modules run with the application's access to its data and permissions.
3. Click **Install package** (**Zleć instalację**). Go to **Operations** (**Operacje**) and use **Refresh** (**Odśwież**) until the `hello-panel` operation shows **Completed** (**Zakończona**). The standard Docker installation runs the module worker automatically. If you manage your own source installation, run `php artisan ilogview:modules:work` from the application directory as the installation user. If the operation fails, look for the error in its row.
4. Open **Installed** (**Zainstalowane**). Find **Hello Panel** (**Przykładowy panel**) at version `1.0.0` and click **Enable** (**Włącz**).
5. In the main menu, open **Hello Panel** (**Przykładowy panel**). On a phone, first use **Open menu** (**Otwórz menu**). At `/m/hello-panel`, the page heading matches the menu label and the page reads **The module is running.** (**Moduł działa.**).

## How the files fit together

| File | Purpose |
| --- | --- |
| [`module.json`](examples/hello-panel/module.json) | Declares the package ID, version, compatible Core and PHP versions, and the menu entry. The entry points to the local route name `index` and uses an icon already shipped with Core. |
| [`routes.php`](examples/hello-panel/routes.php) | Maps `GET /` within the module to its Blade view. Core adds the URL prefix `/m/hello-panel` and the route name prefix `module.hello-panel.`. It also checks panel authentication and whether the module is enabled. |
| [`views/index.blade.php`](examples/hello-panel/views/index.blade.php) | Uses the shared `layouts.control` layout. The layout renders the title as the page heading and provides the responsive menu. |
| [`bootstrap.php`](examples/hello-panel/bootstrap.php) | Registers the `hello-panel` text domain with Core. `ui_text()` reads the title and message from [`lang/pl.json`](examples/hello-panel/lang/pl.json) and [`lang/en.json`](examples/hello-panel/lang/en.json). Polish is the fallback. The manifest uses the same title key for the menu. |

## Try an update

1. In `module.json`, change `version` to `1.0.1` and keep `id` as `hello-panel`. In `lang/pl.json`, change `message` to `Moduł został zaktualizowany.`. In `lang/en.json`, change it to `The module was updated.`.
2. Run the ZIP commands again with `version=1.0.1`. Upload `hello-panel-1.0.1.zip` through **Add module** (**Dodaj moduł**) and wait for **Completed** (**Zakończona**) on **Operations** (**Operacje**).
3. In **Installed** (**Zainstalowane**), check that `hello-panel` is at `1.0.1` and shows **Enabled** (**Włączony**). Open the same main menu entry. The page at `/m/hello-panel` now reads **The module was updated.** (**Moduł został zaktualizowany.**).

Once you have checked the updated page, you can delete both locally built ZIP files. Keep the example source for your next change.

## Start your own module

Copy the example directory and choose a unique ID, such as `room-report`. In the copy, replace `hello-panel` with that ID in `module.json`, `bootstrap.php`, `routes.php` and the Blade view. Set the display name in the manifest and both language files, then change the view and its text to suit your page. Build a ZIP from that directory and follow the same installation steps. With the ID `room-report`, your page opens at `/m/room-report`.
