# Inside the Hello Panel controller

Hello Panel handles two requests. Opening the page sends a GET request that renders the form. Submitting the form sends a POST request that validates the name and redirects the browser back to the page. [Build and install the example](README.md).

## Complete class

This is the class installed with the example. [Source file](examples/hello-panel/src/HelloPanelController.php).

```php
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
```

## When the class loads

On application startup, Core reads the registry of installed packages. For Hello Panel, it runs `bootstrap.php`, registers `views/` under the `hello-panel::` namespace and loads `routes.php`. The bootstrap uses `require_once` to load the class file and registers the text domain for Polish and English. Core can load these files as soon as the package is installed. It checks whether the module is enabled when the browser requests a module route. [Bootstrap](examples/hello-panel/bootstrap.php).

The route file registers the class and method for each request. Core adds `/m/hello-panel` to the paths and `module.hello-panel.` to the route names. The manifest uses the short name `index` for its menu entry. Blade and the controller use the full route names for the form action and redirect. [Routes](examples/hello-panel/routes.php) · [Manifest](examples/hello-panel/module.json).

The PHP namespace `ExampleAuthor\HelloPanel` gives the controller its own name among installed modules. The three `use` statements let its method signatures refer to the request, view and redirect types by their short names. Both methods are public so Laravel can call them. Each URL comes from an explicit route registration.

```php
Route::get('/', [HelloPanelController::class, 'index'])->name('index');
Route::post('/preview', [HelloPanelController::class, 'preview'])->name('preview');
```

| Browser request | Route name | Controller method |
| --- | --- | --- |
| `GET /m/hello-panel` | `module.hello-panel.index` | `index` |
| `POST /m/hello-panel/preview` | `module.hello-panel.preview` | `preview` |

Core applies the panel's session, authentication and active data scope to both routes. The POST also uses the panel's CSRF protection. Once these checks pass, Laravel calls the route method and supplies `$request`, the `Illuminate\Http\Request` for that HTTP request. This class needs only that argument and has no constructor.

## `index(Request $request): View`

`index` runs when the administrator opens the menu entry and when the browser follows a redirect back to the page. It returns an implementation of `Illuminate\Contracts\View\View`. The `view()` helper selects `views/index.blade.php` through the module's view namespace and passes it two values.

- `oldName` comes from the previous request's validation failure. A prior value can be missing or be an array submitted by a client. The method passes a string to Blade in either case so the input remains safe to render.
- `previewName` comes from the one-time session key `hello-panel.preview_name`. It is `null` on a regular visit and holds the submitted name on the request immediately after a successful preview.

The template uses `layouts.control` for the panel shell. Its form posts to `route('module.hello-panel.preview')`, and `@csrf` renders the hidden token field. The `label` points to the `name` input. On a validation error, `@error('name')` displays the inline message and associates it with the input through `aria-describedby`. The common layout also displays and focuses the validation summary. When `previewName` is present, `ui_text()` inserts it into the localized greeting, and Blade's `{{ ... }}` echoes the result as escaped text. [Blade view](examples/hello-panel/views/index.blade.php) · [Polish strings](examples/hello-panel/lang/pl.json) · [English strings](examples/hello-panel/lang/en.json).

## `preview(Request $request): RedirectResponse`

`preview` receives the form's input in `$request`. The first argument to `validate()` defines the rules for the `name` field. `required` rejects empty input, `string` rejects values such as arrays, and `max:60` limits the length of the string to 60 characters. The second argument maps failures to module text keys resolved with `ui_text()`.

On a successful form submission, `validate()` returns the validated input. The method returns an `Illuminate\Http\RedirectResponse` to the named page route. Its `with()` call flashes the validated name to the session for the next request. The browser then opens the page with GET, so refreshing it sends another GET and the greeting disappears.

On a failed browser submission, `validate()` throws a validation exception. Laravel redirects back to the form and flashes the validation errors and previous input. The method stops before it reaches the success redirect. The controller reads the flashed input on the next GET and the template displays the error from Laravel's error bag.

## Try both paths

1. Open **Hello Panel** (**Przykładowy panel**) from the menu, enter `Ada` and select **Preview greeting** (**Pokaż powitanie**). The browser returns to `/m/hello-panel` and displays **Hello, Ada!** (**Cześć, Ada!**). Refresh the page to clear the greeting.
2. Enter three spaces and submit. Laravel trims the input before validation, so `required` rejects it. The form shows **Enter your name.** (**Wpisz imię.**) in the summary and under the input. Enter a name and submit again to see the greeting.

The form also has a 60-character limit. The HTML `maxlength` attribute limits typing, and the controller checks every submission. A request containing 61 letters returns the form with the previous input and **Enter 60 characters or fewer.** (**Wpisz maksymalnie 60 znaków.**).

## Extend the example

When you copy the example, use a unique module ID and an independent PHP namespace. Use the module ID consistently for the view namespace, named routes, text domain and session keys. The [copy-and-rename steps](README.md#start-your-own-module) show every reference to update.

For a page that needs application data, perform database and file operations inside the route handler using the active data scope. Use `App\Data\DataDB` or a model based on `App\Models\DataModel` for database access, and `app(\App\Data\DataContext::class)->files()` for scoped files. Keep data operations out of `bootstrap.php`, which runs before the request's data scope is active.

If your module needs periodic work, a separate `worker.php` can return a callback that takes no arguments. Core's `php artisan ilogview:modules:tick` runs that callback for enabled, prepared modules inside the active data scope. Keep the work safe to retry after an interruption.
