# Build a panel module

Hello Panel adds a page and a greeting form to the iLogView menu. Use a test instance and sign in as `admin`. This guide uses Core `0.1.0-beta.26`. A fresh installation uses Polish. With the Languages module enabled, you can also follow the English labels below. [Install Core](../../README.md#install) · [Example source](examples/hello-panel/) · [Read the complete controller and how it works](controller.md).

## Build the ZIP

Clone the public repository to get the example.

```bash
git clone --depth 1 https://github.com/dzikypl/iLogView.git
cd iLogView
```

From the root of the checkout, build the package with `zip` and inspect it with `unzip`.

```bash
module_id=hello-panel
version=1.1.0
controller=HelloPanelController
archive="$(mktemp -d "${TMPDIR:-/tmp}/ilogview-module.XXXXXXXX")/$module_id-$version.zip"
(
  cd "developers/modules/examples/$module_id" &&
  zip -X "$archive" module.json bootstrap.php routes.php "src/$controller.php" lang/pl.json lang/en.json views/index.blade.php
)
unzip -l "$archive"
```

The first line of the listing shows the full path to the ZIP in a temporary directory. Select that file when uploading. Check that `module.json` sits at the root of the ZIP alongside the other files and directories.

## Install and enable

1. In the web panel, open **Modules** (**Moduły**) and click **Add module** (**Dodaj moduł**).
2. Select `hello-panel-1.1.0.zip` in **Module package** (**Paczka modułu**). Review the files before checking the box that begins **I trust the author of this package** (**Ufam autorowi tej paczki**). PHP modules run with the application's access to its data and permissions.
3. Click **Install package** (**Zleć instalację**). Go to **Operations** (**Operacje**) and use **Refresh** (**Odśwież**) until the `hello-panel` operation shows **Completed** (**Zakończona**). The standard Docker installation runs the module worker automatically. If you manage your own source installation, run `php artisan ilogview:modules:work` from the application directory as the installation user. If the operation fails, look for the error in its row.
4. Open **Installed** (**Zainstalowane**). Find **Hello Panel** (**Przykładowy panel**) at version `1.1.0`. If it is disabled, click **Enable** (**Włącz**).
5. In the main menu, open **Hello Panel** (**Przykładowy panel**). On a phone, first use **Open menu** (**Otwórz menu**). At `/m/hello-panel`, the page heading matches the menu label and the page reads **The module is running.** (**Moduł działa.**). Enter `Ada` in **Name** (**Imię**) and select **Preview greeting** (**Pokaż powitanie**). The panel shows **Hello, Ada!** (**Cześć, Ada!**).

If you already installed version `1.0.0` or `1.0.1`, upload the `1.1.0` ZIP through the same form to update the existing module.

## How the files fit together

| File | Purpose |
| --- | --- |
| [`module.json`](examples/hello-panel/module.json) | Declares the package ID, version, compatible Core and PHP versions, and the menu entry. The entry points to the local route name `index` and uses an icon already shipped with Core. |
| [`bootstrap.php`](examples/hello-panel/bootstrap.php) | Loads the controller class and registers the `hello-panel` text domain with Core. |
| [`routes.php`](examples/hello-panel/routes.php) | Connects `GET /` and `POST /preview` within the module to its controller. Core adds the URL prefix `/m/hello-panel` and the route name prefix `module.hello-panel.`. It also checks panel authentication and whether the module is enabled. |
| [`src/HelloPanelController.php`](examples/hello-panel/src/HelloPanelController.php) | Renders the form, validates the submitted name and redirects to the page with a one-time preview. See the [controller walkthrough](controller.md) for both methods. |
| [`views/index.blade.php`](examples/hello-panel/views/index.blade.php) | Uses the shared `layouts.control` layout. Renders the form, field error and preview. The layout provides the responsive menu and the validation summary. |
| [`lang/pl.json`](examples/hello-panel/lang/pl.json) and [`lang/en.json`](examples/hello-panel/lang/en.json) | Provide the page text, labels and validation messages for `ui_text()`. Polish is the fallback. The manifest uses the title key for the menu as well. |

## Try an update

1. In `module.json`, set `version` to `1.1.1` and keep `id` as `hello-panel`. Edit `message` in both language files so the English page says **The module was updated.** and the Polish page says **Moduł został zaktualizowany.**
2. Run the ZIP commands again with `version=1.1.1`. Upload `hello-panel-1.1.1.zip` through **Add module** (**Dodaj moduł**) and wait for **Completed** (**Zakończona**) on **Operations** (**Operacje**).
3. In **Installed** (**Zainstalowane**), check that `hello-panel` is at `1.1.1` and shows **Enabled** (**Włączony**). Open the same menu entry, check the updated message at `/m/hello-panel` and submit the greeting form again.

Once you have checked the updated page, you can delete both locally built ZIP files. Keep the example source for your next change.

## Start your own module

From the checkout root, copy the example to a directory named for your new module ID and rename the controller file.

```bash
cp -R developers/modules/examples/hello-panel developers/modules/examples/room-report
mv developers/modules/examples/room-report/src/HelloPanelController.php \
  developers/modules/examples/room-report/src/RoomReportController.php
```

1. In the copy, replace every `hello-panel` reference with `room-report`. Look in `module.json`, `bootstrap.php`, `src/RoomReportController.php` and `views/index.blade.php`. This changes the manifest ID, translation keys, view namespace, route names and session key together.
2. In `src/RoomReportController.php`, declare class `RoomReportController` in a unique PHP namespace, such as `ExampleAuthor\RoomReport`. Update the import and both controller references in `routes.php`, and the required filename in `bootstrap.php`.
3. In `module.json`, set the starting version to `1.0.0`, set `name` and `navigation[0].label` to the Polish display name, and set `name` in `lang/pl.json` and `lang/en.json` to the corresponding display names. Adjust the view and its text to suit your module.
4. Run the ZIP commands with `module_id=room-report`, `version=1.0.0` and `controller=RoomReportController`. After installing and enabling `room-report-1.0.0.zip`, open `/m/room-report` to try the form under the new menu entry.
