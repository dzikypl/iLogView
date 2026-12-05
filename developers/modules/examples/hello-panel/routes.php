<?php

use Illuminate\Support\Facades\Route;
use ExampleAuthor\HelloPanel\HelloPanelController;

Route::get('/', [HelloPanelController::class, 'index'])->name('index');
Route::post('/preview', [HelloPanelController::class, 'preview'])->name('preview');
