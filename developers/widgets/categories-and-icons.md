# Choose a widget category and icon

In Dashboards 1.36.1, `CATEGORY` tells the widget gallery where to list a class. `ICON` supplies the default symbol when someone adds a tile. The Battery Level example uses these two lines. [Complete widget class](examples/battery-level/BatteryLevelWidget.php).

```php
protected const CATEGORY = 'readings';
protected const ICON = 'battery';
```

## Gallery categories

Choose a category ID for `CATEGORY` based on what your widget does. The gallery uses the following labels.

| Category ID | English | Polish | Typical widget |
| --- | --- | --- | --- |
| `controls` | Controls | Sterowanie | A switch or dimmer |
| `readings` | Readings | Odczyty | A value, state or chart |
| `weather` | Weather | Pogoda | A forecast |
| `clock` | Clock | Zegar | A clock face |
| `timers` | Timers | Timers | A countdown |
| `layout` | Layout | Układ | A text panel |
| `mine` | Mine | Moje | An active widget imported through My widgets / Moje widżety |

Two other buttons have special meanings. **All / Wszystkie** lists widgets across categories. **Sets / Zestawy** groups widgets that share a `STYLE`. A battery widget with `CATEGORY = 'readings'` appears under both **Readings** and **All**, subject to the current search and accessory filter. You can also give it its own gallery button. [Add an Energy category](#add-an-energy-category).

## Built-in icons

For a value tile, choose one of these 19 IDs to show the same symbol in the gallery and on the board. Use the ID as the value of `ICON`.

| Theme | IDs |
| --- | --- |
| Devices and power | `battery`, `bulb`, `device-desktop`, `plug`, `toggle-left` |
| Home and safety | `alert-triangle`, `door`, `home`, `layers-intersect`, `shield-check`, `window` |
| Readings and climate | `chart-line`, `droplet`, `propeller`, `radar`, `sun`, `temperature`, `wind` |
| Appearance | `palette` |

For example, `protected const ICON = 'temperature';` selects the thermometer. The editor and standalone board load these SVG paths from Core's `public/icons/` directory. Both lists are in `views/index.blade.php` and `views/display.blade.php`. [Released Dashboards module](../../modules/dashboards-1.36.1.zip).

The renderer looks up SVG paths by ID. A filename such as `battery.svg`, a URL, a favicon or a CSS class such as `fa-solid fa-battery-full` cannot supply those paths. Dropping another SVG in `public/icons/` alone does not register its name. Use `protected const ICON = null;` to leave the built-in symbol empty. When testing a changed default, insert a fresh tile. Existing tiles keep the icon saved in their settings.

On the value renderer the icon sits in the title area. Very small tiles can hide that area. Clocks, timers, weather, text and FaceTime tiles, and the Glass and Rotary styles, draw their own faces and skip the standard title icon.

## Prepare a local copy

The following examples modify the Battery Level class in a test copy of Dashboards. Start in the public repository root and keep this Bash session open. The commands use `unzip`, `zip` and `jq`.

```bash
upstream=modules/dashboards-1.36.1.zip
work=$(mktemp -d "${TMPDIR:-/tmp}/ilogview-gallery.XXXXXXXX")
module_dir="$work/module"
unzip -q "$upstream" -d "$module_dir"
cp developers/widgets/examples/battery-level/BatteryLevelWidget.php "$module_dir/src/"
```

### Add an Energy category

1. In `$module_dir/src/BatteryLevelWidget.php`, change the existing declaration to `protected const CATEGORY = 'energy';`. At this point **All** can find the widget. The gallery creates its filter buttons from a separate list.
2. In `$module_dir/assets/widget-gallery.js`, add `energy` to the existing `categories` array. Its position determines the button order.

   ```js
   const categories = ['all', 'controls', 'readings', 'energy', 'weather', 'clock', 'timers', 'layout', 'sets', 'mine'];
   ```

3. The gallery looks up button text using `gallery_group_<id>`. Add `"gallery_group_energy": "Energy"` to the existing JSON object in `$module_dir/languages/en.json` and `"gallery_group_energy": "Energia"` to the one in `$module_dir/languages/pl.json`. Keep the surrounding properties and separate them with commas.

The battery widget reads from an accessory, so leave `standaloneCategories` as shipped. The gallery keeps the accessory selector available in **Energy**. For a category of standalone widgets, such as clocks, adding its ID to `standaloneCategories` also clears and hides that selector when the user opens the category.

### Use your own PNG on the tile

In `$module_dir/src/BatteryLevelWidget.php`, replace the original `ICON` line with the block below. It draws a small battery to the right of the reading. The included bytes come from the [sample battery-mark.png](examples/battery-level/battery-mark.png).

```php
protected const ICON = null;
protected const ASSETS = [
    'badge' => 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAAASUlEQVR4nGNgGAWjYBSMAiSQ9PTYf1rioeMAaoQmWeYOOgdQK4gHjQMIqh11wKgDhr0DcMmTrpBEMPQcQCs8+B0wCkbBKBiRAABirBJGWItE1QAAAABJRU5ErkJggg==',
];
protected const RULES = [
    '& .panels-display-content' =>
        'background-image:var(--widget-badge);background-repeat:no-repeat;'
        .'background-position:right min(.5rem, 5cqw) center;background-size:min(20cqw, 1.5rem) auto;'
        .'padding-inline-end:min(28cqw, 2rem)',
];
```

To supply your own drawing, run the following command with PHP CLI. Change the final argument to the path to your PNG, then paste the printed line between the quotes of the `badge` value. The image bytes travel inside the PHP class.

```bash
php -r '
    $bytes = file_get_contents($argv[1]);
    if ($bytes === false) exit(1);
    echo "data:image/png;base64,", base64_encode($bytes), PHP_EOL;
' developers/widgets/examples/battery-level/battery-mark.png
```

`ASSETS` accepts Base64 data URIs for PNG, WebP, JPEG, GIF and AVIF. Use the MIME type of your actual file, for example `image/jpeg` for a JPEG. For an SVG or ICO drawing, export it to one of these raster formats first. Dashboards turns the `badge` key into the CSS variable `--widget-badge`. In `RULES`, `&` means this widget's root and `.panels-display-content` is the value renderer's content area. Use `var(--widget-badge)` to draw it. Direct `url(...)` declarations are filtered out. This artwork belongs to the class and does not add an entry to the tile's icon picker.

### Use a file for the gallery thumbnail

For a static gallery card, save a WebP image in the module as `$module_dir/assets/example-battery-level.webp` and add `protected const LOCAL_THUMBNAIL = true;` to the class. The filename matches `TYPE`. The gallery displays this file on the card. Opening the card still shows the live sample, and the board uses the class's tile renderer. Without a thumbnail the card also uses the live sample.

## Build and check your changes

From the same Bash session, build a local package. These commands start from the original ZIP and overlay the files used above. You can try the category and artwork independently.

```bash
version=1.36.1-dev.3
package="$work/dashboards-$version.zip"
jq --arg version "$version" '.version = $version' "$module_dir/module.json" > "$work/module.json"
mv "$work/module.json" "$module_dir/module.json"
cp "$upstream" "$package"
(
  cd "$module_dir" || exit 1
  files=(module.json src/BatteryLevelWidget.php assets/widget-gallery.js languages/en.json languages/pl.json)
  if [[ -f assets/example-battery-level.webp ]]; then
    files+=(assets/example-battery-level.webp)
  fi
  zip -q -X "$package" "${files[@]}"
)
unzip -tq "$package"
printf 'Upload %s\n' "$package"
```

Upload the printed ZIP through **Modules → Add module** on a fresh self-hosted Core `0.1.0-beta.26` test instance or one running the earlier `1.36.1-dev.1` or `1.36.1-dev.2` exercise. The official `1.36.1` sorts above these development versions. [Installation and activation steps](try-it.md#install-and-show-the-reading).

Reopen a paired device's dashboard editor. In a draft, choose **Add widget** from the **Battery level** gallery detail under **Energy** (**Energia → Poziom baterii** in Polish). With the PNG example applied, look for the graphic to the right of the sample value. Assign **Battery Level** as the reading source, save and open **Preview draft** to see it beside the accessory's actual reading. If you kept the original category, use **Readings / Odczyty**.
