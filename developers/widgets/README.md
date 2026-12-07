# Build a Dashboard widget class

`BatteryLevelWidget` adds a read-only tile for a HomeKit accessory's battery level. It uses the value renderer in Dashboards 1.36.1. The gallery demonstrates the tile with a sample value of 72%. A dashboard uses the latest reading from the source you assign to that tile.

The class belongs in the Dashboard module package, where Dashboards can discover it. Prepare and install a local copy of the package on a separate test installation before following the steps below. [Try the example](try-it.md)

## The complete class

The file is named [BatteryLevelWidget.php](examples/battery-level/BatteryLevelWidget.php). In the module package it lives at `src/BatteryLevelWidget.php`.

```php
<?php

namespace ILogViewModule\Dashboards;

final class BatteryLevelWidget extends WidgetComponent
{
    protected const TYPE = 'example-battery-level';
    protected const CATEGORY = 'readings';
    protected const ICON = 'battery';
    protected const ORDER = 15;
    protected const NAME = ['en' => 'Battery level', 'pl' => 'Poziom baterii'];
    protected const DESCRIPTION = [
        'en' => 'The latest battery percentage from a HomeKit accessory.',
        'pl' => 'Ostatni odczyt poziomu baterii z akcesorium HomeKit.',
    ];
    protected const RENDERER = 'value';
    protected const EXAMPLE = ['value' => 72, 'unit' => '%'];
    protected const ROLES = [
        [
            'key' => 'value',
            'binding' => 'source',
            'access' => 'read',
            'permissions' => ['readable'],
            'characteristics' => ['68'],
            'formats' => ['uint8'],
            'required' => true,
        ],
    ];

    protected function fields(): array
    {
        return [
            ['key' => 'sources', 'type' => 'sources', 'required' => true, 'max' => 1],
        ];
    }

    public function issues(array $settings, array $sources, ?array $target): array
    {
        $issue = self::sourceIssue($settings, $sources);

        return $issue === null ? [] : ['sources' => $issue];
    }
}
```

## How Dashboards finds and describes the class

Dashboards scans the module's `src/` directory for `*Widget.php` files in `ILogViewModule\Dashboards`. Match the filename to the class name, start with an uppercase letter, and use letters and digits in the class name. The class must be a concrete `WidgetComponent` that Dashboards can instantiate without arguments. Give `TYPE` a unique ID of up to 40 characters, starting with a lowercase ASCII letter and using lowercase ASCII letters, digits, hyphens or underscores. The ID is saved with each tile, so keep it stable when editing the class. Duplicate IDs exclude both definitions from the catalog.

| Constant | What it defines |
| --- | --- |
| `TYPE` | The ID `example-battery-level`, which ties a saved tile to this class. |
| `CATEGORY` | Groups the widget in the gallery. Use `controls`, `readings`, `weather`, `clock`, `timers` or `layout` for a native class. Active uploads from **My widgets / Moje widżety** use `mine`. This class appears in **Readings / Odczyty**. [Gallery labels and how to add a category](categories-and-icons.md#gallery-categories). |
| `ICON` | Sets the default title icon of a new tile. `battery` is a built-in ID. [Built-in icon IDs](categories-and-icons.md#built-in-icons) · [Use your own PNG on the tile](categories-and-icons.md#use-your-own-png-on-the-tile) · [Set a gallery thumbnail](categories-and-icons.md#use-a-file-for-the-gallery-thumbnail). |
| `ORDER` | Catalog sort order. `15` places the widget after the built-in value tile (`10`) and before the state tile (`20`). |
| `NAME`, `DESCRIPTION` | English and Polish text for the gallery. |
| `RENDERER` | `value` selects the built-in numeric readout and its markup. |
| `EXAMPLE` | A demo value and unit for the gallery and the editor's sample. The live unit comes from the registered characteristic. |
| `ROLES` | The definition of the `value` role. `binding: source` and `access: read` describe a reading. `permissions` requires a readable characteristic, `characteristics` selects the HomeKit battery type `'68'`, and `formats` requires `uint8`. `required` marks the role as required. [Find a HomeKit characteristic code](#find-a-homekit-characteristic-code). |

The gallery, editor and display use the inherited `metadata(bool $includeThumbnail = true, string $locale = 'pl'): array`. `ComponentCatalog` requests the descriptor for the gallery and editor. `Display` requests it without thumbnails for the rendered board. The descriptor contains the localized name and description, renderer, roles, example, defaults and settings fields. The class supplies no thumbnail image, so the gallery renders its sample with the same `value` renderer.

The constants and `fields()` are protected because the base class reads them while building that descriptor. The catalog calls the public `issues()` method on the resulting widget instance when it checks a draft. You provide those two methods in your class and inherit the standard metadata and source-matching behavior from `WidgetComponent`.

The `value` renderer supplies the tile's HTML. A native class uses `RENDERER` to select a rendering path registered in the module. For a visual variation, `RULES` can add CSS scoped to this widget's root and descendants. This example uses the standard renderer styles.

## Find a HomeKit characteristic code

Apple assigns a type to each standard characteristic in the HomeKit Accessory Protocol (HAP). In Apple's table, search for `BatteryLevel`. Its hexadecimal code is `0x68` and its full type UUID is `00000068-0000-1000-8000-0026BB765291`. Every accessory that exposes this standard battery reading uses the same type. The reading itself might be 72%. [Apple's table of HAP codes, with Battery Level highlighted](https://github.com/apple/HomeKitADK/blob/fb201f98f5fdc7fef6a455054f08b59cca5d1ec8/HAP/HAPCharacteristicTypes.c#L97) · [Apple's catalog of characteristic names and meanings](https://developer.apple.com/documentation/homekit/characteristic-types).

In the widget's `characteristics` array, write each short code as a **quoted uppercase hexadecimal string**. Drop the `0x` prefix and leading zeros, and keep the hexadecimal digits. For example, write `'68'` for battery percentage and `'6B'` for ambient light. The matcher compares these strings strictly.

| What the widget reads | Entry in the role |
| --- | --- |
| Battery percentage | `'characteristics' => ['68']` |
| Low-battery warning | `'characteristics' => ['79']` |
| Charging state | `'characteristics' => ['8F']` |
| Current temperature | `'characteristics' => ['11']` |
| Relative humidity | `'characteristics' => ['10']` |
| Ambient light level | `'characteristics' => ['6B']` |

To check a particular accessory, open the browser's **Network** panel and reload the dashboard editor while signed in. Open the response to `GET /m/dashboards/api/devices/{deviceId}/inventory?widgets=1`. If a different collector supplies the reading, select it under **Reading sources** and inspect its `/inventory` request. Find the accessory and characteristic in the `inventory` array. Read `uuid` for the type, `format` for the value format and `readable` for read access. For example, a readable temperature row with format `float` calls for `'characteristics' => ['11']` and `'formats' => ['float']`. The nearby `characteristicUUID` identifies that particular instance and `characteristicId` is its local database ID.

For a full type UUID ending in `-0000-1000-8000-0026BB765291`, take the first eight digits and drop their leading zeros to get the key. The Dashboards 1.36.1 source matcher derives short keys from the standard suffix.

## How a reading reaches the tile

1. **`fields(): array`** returns the field definitions for this class. The base class uses them to build the descriptor sent to the editor and to determine which settings and how many sources the tile can store. The field named `sources` has type `sources`, so the editor shows **Reading sources** and saves the chosen IDs under `settings.sources`. `required` marks the field as needed and `max: 1` allows a single source.
2. **`acceptsSource(array $source): bool`** is inherited. While checking a draft or resolving a display, Dashboards passes it a resolved inventory row, including `readable`, `format` and the characteristic type in `uuid`. The method returns `true` for a readable `uint8` battery-level characteristic. Core's `CharacteristicValuePresenter::typeKey()` reduces the standard full HomeKit type UUID `00000068-0000-1000-8000-0026BB765291` to `68`. The server also checks that the saved IDs still match the inventory entry before using it.
3. **`issues(array $settings, array $sources, ?array $target): array`** is called by `ComponentCatalog` when it checks whether the board is ready. `$settings` contains the saved settings for this tile. `$sources` contains the inventory rows that resolved and passed `acceptsSource()`. `$target` is a resolved control target when applicable and is unused by this read-only tile. The inherited `sourceIssue()` returns `missing` when no source was saved, `stale` when the saved source failed to resolve or match, and `null` when the assignment is valid. `issues()` puts any failure under the `sources` key and returns `[]` for a valid assignment. A draft can retain an unresolved selection for editing. Publication requires a valid assignment.

In Dashboards 1.36.1, the source picker filters on readability and format. It can also list another readable `uint8` characteristic, such as a light's brightness. Choose **Battery Level**. The server enforces the battery type during the readiness check and omits readings from sources that fail it. A correctly assigned source can still have no current reading. That tile remains empty in the board preview until a value arrives. `0` is a valid reading.

## Add the tile and try a change

1. On the test installation, enable Dashboards for a paired device. Its collector or another paired collector needs a registered HomeKit **Battery Level** characteristic.
2. Open or create a draft for the device. Draw an empty tile on the grid, then select its **Choose a tile type** button. With a keyboard, focus the grid and press **Enter** to create the tile, then press **Enter** again to open the focused button. In **Readings**, open **Battery level** to see the 72% example and choose **Add widget**.
3. Hover over the tile or select it by touch, then open **Tile settings**. With a keyboard, tab to **Settings for Battery level**. Under **Reading sources**, choose the **HomeKit characteristic** named **Battery Level** and select **Use source**. Select **Save draft**.
4. Open **Preview draft** in the editor toolbar to check the real reading. A reading of `72` or `0` displays as `72 %` or `0 %` at ordinary sizes. In very small tiles the renderer can show just the number. If the assigned source has no reading yet, the value area is blank.

In the default Polish interface, look for **Odczyty → Poziom baterii → Dodaj widżet** in the gallery. Use **Ustawienia kafelka → Źródła odczytu** to assign the reading, then **Zapisz szkic** and **Podgląd szkicu** to check it.

To see which part of the class controls the demo, change `EXAMPLE['value']` from `72` to `45` and upload the next local package version. The gallery sample becomes `45 %`. The board preview still uses the assigned accessory's latest reading. [Rebuild and try your edit](try-it.md#try-your-next-edit).
