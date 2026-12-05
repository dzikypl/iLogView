<?php

use App\UI\Text;

require_once __DIR__.'/src/HelloPanelController.php';

app(Text::class)->registerDomain('hello-panel', __DIR__.'/lang');
