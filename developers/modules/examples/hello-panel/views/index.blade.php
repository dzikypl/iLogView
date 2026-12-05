@extends('layouts.control')

@section('title', ui_text('hello-panel.name'))

@section('content')
    <p class="page-description">{{ ui_text('hello-panel.message') }}</p>
@endsection
