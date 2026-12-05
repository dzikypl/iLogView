<?php

namespace ExampleAuthor\HelloPanel;

use Illuminate\Contracts\View\View;
use Illuminate\Http\RedirectResponse;
use Illuminate\Http\Request;

final class HelloPanelController
{
    public function index(Request $request): View
    {
        $oldName = $request->old('name', '');

        return view('hello-panel::index', [
            'oldName' => is_string($oldName) ? $oldName : '',
            'previewName' => $request->session()->get('hello-panel.preview_name'),
        ]);
    }

    public function preview(Request $request): RedirectResponse
    {
        $validated = $request->validate(
            ['name' => ['required', 'string', 'max:60']],
            [
                'name.required' => ui_text('hello-panel.form.name_required'),
                'name.string' => ui_text('hello-panel.form.name_required'),
                'name.max' => ui_text('hello-panel.form.name_too_long'),
            ],
        );

        return redirect()->route('module.hello-panel.index')
            ->with('hello-panel.preview_name', $validated['name']);
    }
}
