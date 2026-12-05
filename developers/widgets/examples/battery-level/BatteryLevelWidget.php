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
