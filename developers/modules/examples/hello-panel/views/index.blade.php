@extends('layouts.control')

@section('title', ui_text('hello-panel.name'))

@section('content')
    <p class="hint">{{ ui_text('hello-panel.message') }}</p>

    <form method="post" action="{{ route('module.hello-panel.preview') }}" class="form">
        @csrf
        <div class="form-field">
            <label for="name">{{ ui_text('hello-panel.form.name') }}</label>
            <input id="name" name="name" type="text" autocomplete="given-name" required maxlength="60"
                value="{{ $oldName }}" @error('name') aria-invalid="true" aria-describedby="name-error" @enderror>
            @error('name')
                <p id="name-error" class="field-error">{{ $message }}</p>
            @enderror
        </div>
        <div class="actions">
            <button type="submit">{{ ui_text('hello-panel.form.preview') }}</button>
        </div>
    </form>

    @if ($previewName !== null)
        <p class="notice break" role="status">{{ ui_text('hello-panel.form.greeting', ['name' => $previewName]) }}</p>
    @endif
@endsection
