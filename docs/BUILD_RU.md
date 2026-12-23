# Сборка и проверки

[English](BUILD.md) · **Русский**

## Сборка

Выполняйте команды из корня репозитория с Python 3.11 или новее. Если не
указано иное, примеры рассчитаны на PowerShell. Задайте путь к новому
каталогу внутри существующего. Если каталог назначения уже есть, даже
пустой, сборка остановится.

```powershell
$buildOut = Join-Path ([IO.Path]::GetTempPath()) "aether-build-$(New-Guid)"
python tools/build.py --out $buildOut
```

Скрипт сохраняет установочный ZIP, архив для разработки и `manifest.json`
в каталоге, указанном в `--out`. По умолчанию это
`dist/aether-architect/<version>/`. Храните опубликованные ZIP отдельно от
сборок для разработки и тестов.

- В установочный ZIP входят только файлы из `src/aether-architect/`,
  указанные в [списке файлов сборки](../tools/package-files.txt).
- Архив для разработки содержит все файлы из списка и установочный ZIP.
  Обновляйте список, когда добавляете или удаляете файлы из любого архива.
- В манифесте указаны контрольные суммы обоих архивов, версия из
  [info.json](../src/aether-architect/info.json) и `upstream_sha256` из
  [UPSTREAM.json](../src/aether-architect/UPSTREAM.json). Исходный архив
  AutoPrint Fixed доступен в истории Git по адресу
  `v0.6.0:vendor/autoprint-fixed_0.2.2.zip`.

Скрипт сверяет лицензии мода и репозитория, проверяет заголовки и размеры
значков в формате PNG и обе локализации. Перед испытаниями в Factorio
запустите офлайн-тесты.

```powershell
python -m unittest discover -s tests
```

Тесты собирают мод во временной копии, проверяют содержимое ZIP и повторно
собирают мод из распакованного архива для разработки.

### Проверка релиза

Используйте отдельную рабочую копию на согласованной ревизии. Выполните
команды PowerShell из её корня, чтобы создать `source.json` по
[списку файлов сборки](../tools/package-files.txt). Для каждого файла
в массив `tree` попадают путь `path` от корня репозитория с разделителями
`/`, поле `mode` со значением `"100644"`, размер в байтах (`bytes`) и хеш
`sha256` в нижнем регистре. Кодировка файла — UTF-8 без BOM.

```powershell
$releaseWork = Join-Path ([IO.Path]::GetTempPath()) "aether-release-$(New-Guid)"
New-Item -ItemType Directory -Path $releaseWork -ErrorAction Stop | Out-Null
$sourceManifest = Join-Path $releaseWork 'source.json'
$tree = @(
    foreach ($path in (Get-Content -LiteralPath 'tools/package-files.txt' -Encoding UTF8 -ErrorAction Stop)) {
        $file = Get-Item -LiteralPath $path -ErrorAction Stop
        [ordered]@{
            path = $path
            mode = '100644'
            bytes = $file.Length
            sha256 = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
        }
    }
)
$json = [ordered]@{ tree = $tree } | ConvertTo-Json -Depth 4 -Compress
[IO.File]::WriteAllText($sourceManifest, $json, [Text.UTF8Encoding]::new($false))
$manifestSha256 = (Get-FileHash -LiteralPath $sourceManifest -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
git rev-parse HEAD
$manifestSha256
```

Сохраните ревизию и `$manifestSha256` вместе с результатом сборки. Выполните
следующие команды в той же оболочке и рабочей копии. Версия должна совпадать
с указанной в `info.json` и в первой записи `changelog.txt`. Для `--out`
выберите новый каталог за пределами проекта. Его родительский каталог
должен существовать.

```powershell
$modVersion = (Get-Content -Raw -LiteralPath 'src/aether-architect/info.json' | ConvertFrom-Json).version
$releaseOut = Join-Path $releaseWork 'verified-install'
python tools/release_check.py --manifest $sourceManifest --manifest-sha256 $manifestSha256 --version $modVersion --out $releaseOut
```

В оболочке POSIX укажите в `SOURCE_MANIFEST` путь к тому же `source.json`,
в `SOURCE_MANIFEST_SHA256` — сохранённый хеш файла, а в `MOD_VERSION` —
версию из `info.json`.

```sh
python tools/release_check.py --manifest "$SOURCE_MANIFEST" --manifest-sha256 "$SOURCE_MANIFEST_SHA256" --version "$MOD_VERSION" --out ../verified-release
```

Скрипт сверяет содержимое исходных файлов до и после двух независимых
сборок. Он побайтно сравнивает архивы и манифесты обеих сборок, затем
сохраняет установочный ZIP, `manifest.json` и `reproducibility.json` в
каталоге `--out`. Не заменяйте опубликованный ZIP другой сборкой той же
версии. Для репозитория, игры и Mod Portal используйте единый
[журнал изменений Factorio на английском](../src/aether-architect/changelog.txt).
Для каждого релиза готовьте отдельные
[заметки для GitHub Releases](CONTRIBUTING_RU.md#заметки-к-релизу).

## Испытания в Factorio

Aether Architect работает в Factorio 2.1 с Space Age и без него. Для
испытаний используйте Factorio 2.1.24 или более позднюю версию серии 2.1.
Выберите подходящую проверку в [списке стендов](../tests/README_RU.md).

| Стенд в `tools/` | Что проверяется | Space Age | Отчёт JSON |
| --- | --- | --- | --- |
| `stability_check.py` | Исходники или ZIP | Включён | `stability-acceptance.json` |
| `blueprint_check.py` | Исходники или ZIP | Включён | `blueprints-acceptance.json` или `gui-<locale>-acceptance.json` |
| `supply_check.py` | Исходники или ZIP | Включён, если не задан `--base-only` | `supply-<options>.json` |
| `solver_material_check.py` | Только исходники | Отключён | `userdata/script-output/solver-material.json` |
| `material_routing_check.py` | Только ZIP | Отключён | Обязательный путь `--out` |

### Настройка отдельного профиля

В Windows стенды ищут `bin/x64/factorio.exe` в каталоге
`C:\Program Files (x86)\Steam\steamapps\common\Factorio`, в Linux —
`bin/x64/factorio` в `/opt/factorio`. Если игра установлена в другом
каталоге, укажите `--factorio <directory>` или задайте `FACTORIO_ROOT`.
Для консольных проверок подойдёт серверная версия без графики.
Для проверок с `--locale` нужен графический клиент в режиме Sandbox.

При каждом запуске стенд создаёт отдельный профиль `aa-*` в каталоге
`aether-architect` системной временной папки. Чтобы изменить корневой
каталог, укажите абсолютный путь в `AETHER_RUNTIME`. Не используйте основной
профиль, сохранения и установленные моды в тестах. Для ручных проверок в
Sandbox и редакторе карт тоже используйте временный профиль.

```powershell
$env:AETHER_RUNTIME = 'D:\Factorio-dev\aether-architect'
```

Стенды выводят путь к отчёту. В таблице приведены пути по умолчанию от корня
профиля. Для `--out <new-report.json>` укажите новый файл в существующем
каталоге. Стенд расчёта ресурсов всегда сохраняет отчёт в своём профиле
и не принимает `--out`.

### Выбор сборки

Для проверки установочного ZIP передавайте `--package <path-to-zip>` и
`--package-sha256 <expected-sha256>` вместе. Возьмите хеш из поля
`install_zip.sha256` в `manifest.json` этой сборки. Перед созданием профиля
стенд проверяет хеш и сверяет имя архива, а также имя и версию мода внутри
архива с `info.json` в рабочей копии. Для проверки текущих исходников
пропустите оба параметра, если стенд это поддерживает.

Для повторной проверки опубликованного релиза используйте отдельную
рабочую копию на его теге, исходный ZIP и манифест этой сборки. Даже при
одинаковой версии содержимое файлов может различаться. Уточните параметры
выбранной ревизии с помощью `--help`. Например, в `v0.7.1` стенды чертежей,
стабильности и выпуска принимали `--package` без аргумента и брали ZIP из
`dist/aether-architect/0.7.1/`. Если стенд не принимает `--package-sha256`,
сверьте контрольную сумму ZIP перед запуском.

Используйте `$buildOut` из [примера сборки](#сборка). Для проверенного
релиза задайте `$buildOut = $releaseOut`
или укажите каталог с выбранным ZIP и манифестом. Сохраните `$package` и
`$packageSha256` для следующих примеров. Последняя команда проверяет
расчёт ресурсов по исходникам.

```powershell
$manifest = Get-Content -Raw -LiteralPath (Join-Path $buildOut 'manifest.json') -Encoding UTF8 | ConvertFrom-Json
$package = Join-Path $buildOut $manifest.install_zip.name
$packageSha256 = $manifest.install_zip.sha256
python tools/stability_check.py --package $package --package-sha256 $packageSha256
python tools/blueprint_check.py --package $package --package-sha256 $packageSha256
python tools/solver_material_check.py
```

Стенд стабильности проверяет лимит в 2 000 машин, поэтапную сборку фабрик
и буровых полей, книги чертежей, отмену и очистку после сбоев. Он также
проверяет ошибки обогрева на Аквило и сравнение площадей при компактной
компоновке с экспортом и без него. При успешной
[удалённой сборке](../src/aether-architect/README_RU.md#удалённые-сборки)
одной схемы через очередь в режимах «Обычная» и «Компактная» с
`blueprint_out=false` обработчик получает сводку. Параметр
`blueprint_out=true` добавляет строку чертежа и число объектов.
В журнале заданий ожидаемые отказы при проверке маршрутов
помечаются как `refused`, а неожиданные исключения — как `bug`.

Стенд чертежей проверяет экспорт, повторный импорт, размещение, доступность
входов и метки выходов. Стенд расчёта ресурсов проверяет на тестовых
прототипах выбор рецептов и машин, количество машин и потоки ресурсов.

### Проверка планировщика и создание скриншотов

Запустите графические проверки на обоих языках. При проверке ZIP стенд
распаковывает его в отдельном профиле и добавляет тестовый код в эту копию.

```powershell
python tools/blueprint_check.py --package $package --package-sha256 $packageSha256 --locale en
python tools/blueprint_check.py --package $package --package-sha256 $packageSha256 --locale ru
```

Стенд вызывает обработчики планировщика для ввода целей, смены единиц и
машин, настройки внешнего снабжения и сегментов, отмены, диагностики и
выдачи чертежей. Он также проверяет удаление игрока и принадлежность
временных поверхностей. Для английского языка используется окно 1280 × 900
при масштабе 100 %, для русского — 1024 × 768 при 125 %. Скриншоты
сохраняются в `userdata/script-output/` профиля, указанного в отчёте.

Чтобы получить одинаковые по размеру скриншоты для публикации, запустите
проверку текущих исходников с профилем для скриншотов на обоих языках.

```powershell
python tools/blueprint_check.py --locale en --screenshot-profile
python tools/blueprint_check.py --locale ru --screenshot-profile
```

В этом профиле используются окно 1100 × 1000 при масштабе 100 %, быстрый
конвейер и быстрый манипулятор. Для производства электросхем в примере
выбран сборочный автомат 2. Снимок `factory-example.png` сохраняется со
скрытым игровым интерфейсом. Перед публикацией обрежьте снимки планировщика
по внешней границе окна Aether Architect. В кадр не должны попасть игровой
интерфейс, панель быстрых действий, мини-карта, чат и окружающая карта.

### Проверка обновления

Для проверки обновления до версии 0.7.3 используйте отдельные копии
сохранений, созданных с опубликованным ZIP версии 0.7.2. Оставьте оригиналы
без изменений. Повторная загрузка той же версии проверяет восстановление
очереди.

1. Оставьте задание на генерацию незавершённым. После загрузки с новым ZIP
   проверьте смену версии и однократную отмену задания. Для удалённой сборки
   убедитесь, что на временной поверхности очищена область сборки. Проверьте,
   что планировщик оставил старые поверхности без изменений, если не смог
   подтвердить их принадлежность. Сверьте цели, настройки и выбранные вручную
   рецепты. Запустите генерацию заново и проверьте чертёж.
2. Оставьте готовый чертёж в ожидании выдачи при заполненном инвентаре
   и занятом курсоре. После обновления освободите место или очистите курсор,
   откройте планировщик и выберите **Забрать чертёж**. Повторите проверку
   с готовой книгой и кнопкой **Забрать книгу чертежей**. В обоих случаях
   убедитесь, что результат выдан ровно один раз и повторно не предлагается
   после открытия планировщика или загрузки сохранения.

## Проверка Lua

В примере для Windows используются Lua 5.2, LuaLS и определения API Factorio
2.1.24. В чистой рабочей копии нет LuaLS и определений API. Подготовьте
`dev-tools/luals/bin/lua-language-server.exe` и `dev-tools/factorio-api-2.1.24/`
в каталоге `AETHER_RUNTIME`. Если переменная не задана, используйте каталог
`aether-architect` в системной временной папке. Выполните команды из корня
рабочей копии каждой ревизии с одинаковыми версиями LuaLS и определений API.

```powershell
$aetherRuntime = if ($env:AETHER_RUNTIME) { $env:AETHER_RUNTIME } else {
    Join-Path ([IO.Path]::GetTempPath()) 'aether-architect'
}
$dev = (Resolve-Path -LiteralPath (Join-Path $aetherRuntime 'dev-tools')).Path
$mod = (Resolve-Path -LiteralPath 'src/aether-architect').Path
$api = (Resolve-Path -LiteralPath (Join-Path $dev 'factorio-api-2.1.24')).Path
$log = Join-Path $dev "luals-log-$(New-Guid)"
New-Item -ItemType Directory -Path $log -ErrorAction Stop | Out-Null
$config = Join-Path $log 'check-config.json'
$luaConfig = @{ 'runtime.version' = 'Lua 5.2'; 'workspace.library' = @($api); 'workspace.checkThirdParty' = $false } |
    ConvertTo-Json
[IO.File]::WriteAllText($config, $luaConfig, [Text.UTF8Encoding]::new($false))
& "$dev/luals/bin/lua-language-server.exe" "--check=$mod" "--configpath=$config" "--logpath=$log" "--metapath=$dev/luals-meta" --checklevel=Warning --check_format=json
```

LuaLS записывает `check.json` в новый каталог `$log` и возвращает код 1,
если есть сообщения выбранного уровня или выше. Сравните их с сообщениями
для исходной ревизии затронутого кода Lua. Команды определяют пути к
библиотекам при запуске, поэтому их можно повторить после переноса каталога.

## Сравнение времени работы очереди

Сравните два успешных [замера выпуска](#внешнее-снабжение-и-выпуск)
с `--queued`. Используйте одну версию мода, один стенд, одинаковые
сценарии и условия.
Запускайте каждую сборку из рабочей копии, где файлы Lua побайтно совпадают
с проверяемым модом. `perf_compare.py` принимает только отчёты с
`"source_matches_tested_lua": true`. При первом запуске укажите
`--out before.json`, при втором — `--out after.json` или подставьте в команду
пути к готовым отчётам.

```powershell
python tools/perf_compare.py before.json after.json --require-same-outcome
```

Скрипт сверяет указанные в отчётах версии движка и мода, список активных
модов, сценарии, настройки и длительность замеров. Он показывает изменения
времени по сценариям и этапам без запуска Factorio. С параметром
`--require-same-outcome` также должны совпадать контрольные суммы чертежей,
объём работы маршрутизатора и средние показатели производства и отбора
за весь замер. Без этого параметра различия попадают в `outcome_changes`.
Отдельно сверьте точную сборку движка, версию стенда, настройки проверки
точности, фактическую подачу и отбор за пять интервалов.

## Внешнее снабжение и выпуск

Используйте `$package` и `$packageSha256` из раздела
[«Выбор сборки»](#выбор-сборки). Стенд повторно импортирует каждый чертёж,
подаёт сырьё через отмеченные входы и раздельно измеряет производство и
отбор. Без `--mode` он проверяет режимы «Обычная» и «Компактная».
Чтобы выбрать несколько сценариев для одной поверхности, повторите `--case`.

```powershell
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --case battery-chain --measure-minutes 16 --accuracy --require-target
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --case chemical100 --mode classic --queued --measure-minutes 16 --accuracy --require-target
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --case chemical100 --mode compact --queued --measure-minutes 16 --accuracy --require-target
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --planet vulcanus --case molten-copper-export --case molten-iron-export-reuse --measure-minutes 40 --accuracy --require-target
```

С параметром `--queued` оба режима используют очередь генерации планировщика.
В отчёте показана длительность шагов по этапам, включая медиану (P50),
95-й процентиль (P95) и максимум. В `wait_ms` указано время от начала расчёта
до получения чертежа стендом. Графические проверки отдельно измеряют время
работы интерфейса.

Параметр `--planet` выбирает сценарии для Наувиса, Вулкана, Фульгоры, Глебы
или Аквило. Для сценария `casting-lava-reuse` на Вулкане задайте
`--measure-minutes 60`, чтобы проверить дополнительную цель в один каменный
блок в минуту. На Аквило нагревательные башни подают тепло через отмеченные
тепловые входы. Стенд проверяет температуру и размораживание, а также
убеждается, что проверка схемы выявляет отсутствие входа.

### Проверка базовой игры и God Module

Параметр `--base-only` отключает дополнения и проверяет, нет ли лишних
модов в `active_mods`. Убедитесь, что в отчёте указано `"space_age": false`.
Первая команда запускает оба режима через очередь. Вторая запускает режим
«Обычная» напрямую и сравнивает два способа выбора обычного манипулятора —
по умолчанию и вручную. Целевой выпуск составляет 300 единиц медного кабеля
в минуту.

```powershell
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --queued --base-only --case circuits --case chemical100 --accuracy --require-target
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --base-only --case cable-default --case cable-explicit --mode classic --warmup-minutes 5 --measure-minutes 10 --accuracy --require-target
```

Проверяйте God Module отдельно. Параметр `--base-only` несовместим с
`--planet` и `--god-module`. Для сценария God Module нужны исходные рецепты
мода на тестовой поверхности. Подставьте путь к локальному ZIP God Module.

```powershell
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --queued --case god-module --god-module "D:\Factorio-dev\god-module_0.2.18.zip" --warmup-minutes 50 --measure-minutes 16 --accuracy --require-target
```

В сценариях `four-input-module`, `five-input-armor` и `five-input-silo`
проверяются все входы для предметов в стандартных рецептах.

### Как читать результаты замеров

Перед замером дождитесь заполнения конвейеров и буферов машин. По умолчанию
прогрев занимает 20 игровых минут, а замер — 10 минут. Для
`--warmup-minutes` и `--measure-minutes` можно задать от 1 до 60 минут
для каждого этапа. Сравнивайте сборки с одинаковым временем прогрева.
Для быстрой диагностики вместо своих интервалов используйте `--quick`.
Прогрев займёт 5 минут, замер — 2 минуты. Для проверки установившегося
выпуска нужен более долгий замер.

- С параметром `--accuracy` средний отбор должен укладываться в ±5 % от
  целевого выпуска, а фактическое производство должно достигать минимум
  95 % цели. Запас, накопленный во время прогрева, не заменяет производство.
  Стенд также проверяет минимальный отбор за пять равных интервалов с
  допуском на одну партию на границе интервала. Если одна партия превышает
  5 % ожидаемого количества за весь замер, продлите замер. При выпуске
  одного предмета в минуту партиями по одному предмету замер после прогрева
  должен длиться не менее 20 минут.
- С параметром `--require-target` команда завершится с ошибкой, если хотя бы
  один сценарий не пройдёт проверку. Используйте оба параметра, чтобы
  нарушение требований к точности приводило к ошибке.

Стенд измеряет отбор на штатных выходах. Строки чертежей сохраняются в
`userdata/script-output/` профиля, указанного в отчёте.

Если обычный подход к жидкостному входу занят, изолированная пара подземных
труб может вывести вход внутрь фабрики. После повторного импорта проверьте
метку, две свободные клетки подхода, оба конца подземной пары и отсутствие
смешения жидкостей. В сценарии `battery-chain` также проверяется изоляция
сетей. Для проверки в условиях Наувиса в базовой игре используйте
`--queued --base-only`. Если важна конкретная скорость подачи, отдельно
ограничьте и запишите фактическую подачу в тестовом профиле. Обычный стенд
не ограничивает подачу попутного нефтяного газа до расчётного значения.

## Проверка маршрутизации сопродуктов

Режимы планировщика, ограничения и поля отчёта описаны в
[справке по разводке ресурсов](MATERIAL_ROUTING_RU.md). Измеряйте выпуск
отдельно от расчётных потоков. Ограничивайте суммарную подачу по всем
входам одного ресурса. Держите свободными основной выход и отмеченные
выходы для излишков.

`tests/game/material_ports.lua` и `tools/material_routing_check.py`
повторно импортируют чертёж, дозируют подачу по игровым тикам и измеряют
отбор. Используйте ZIP и хеш из раздела [«Выбор сборки»](#выбор-сборки).
Первые четыре сценария проверяют полную и частичную подачу предметов
и два варианта разводки жидкостей. Для них требуется `--fixture-data`.

```powershell
$report = Join-Path ([IO.Path]::GetTempPath()) "aether-material-$(New-Guid).json"
python tools/material_routing_check.py --package $package --package-sha256 $packageSha256 --fixture-data tests/game/solver_material_data.lua --out $report --case item-full --case item-partial --case oil --case oil-variant
```

С тем же ZIP проверьте общую жидкостную сеть, повёрнутые подключения и
альтернативный рецепт промежуточного продукта. Эти сценарии сами загружают
тестовые прототипы.

```powershell
$report = Join-Path ([IO.Path]::GetTempPath()) "aether-material-network-$(New-Guid).json"
python tools/material_routing_check.py --package $package --package-sha256 $packageSha256 --out $report --case fluid-many --case fluid-many-rotated --case recipe-intermediate
```

Без `--mode` стенд проверяет режимы «Обычная» и «Компактная». В отчёте
отдельно указаны расчётная подача, фактическое поступление, расход,
производство и отбор в единицах в секунду. По умолчанию прогрев занимает
20 игровых минут, а замер — 10 минут с разбивкой на пять интервалов.
Задайте другие значения с помощью `--warmup` и `--measure` (от 1 до 60
минут каждый). Стенд отбирает жидкость только из внешних резервуаров
после насосов. Результаты прежних проверок в
[справке по разводке ресурсов](MATERIAL_ROUTING_RU.md) относятся к сборкам,
которые проверялись тогда. Сохраните отчёт и SHA-256 проверенного ZIP.

## Приёмка

Укажите проверенную ревизию или SHA-256 установочного ZIP. Перечислите
успешные проверки и отметьте, что осталось непроверенным. Сохраните нужные
отчёты. Если результаты актуальны, повторять проверки ради сводки не нужно.

Отдельный файл отчёта или ZIP необязателен. Для передачи результатов за
пределы команды можно собрать в один архив краткую сводку `report.md` и
нужные отчёты. Добавляйте установочный ZIP, его манифест и список
контрольных сумм вложений (`SHA256.json`), только если они нужны получателю.
Не включайте рабочие профили, кэши, сохранения и дубли.
