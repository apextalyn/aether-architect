# Сборка и проверки

## Сборка

Из корня проекта запустите `python tools/build.py` с Python 3.11+.
Инструмент сверяет лицензию мода с лицензией проекта, проверяет размеры и
формат PNG в `src/aether-architect/` и проверяет локализацию. Сборка берёт
версию из `src/aether-architect/info.json`
и создаёт воспроизводимые архивы. Поле `upstream_sha256` в манифесте
берётся из [UPSTREAM.json](../src/aether-architect/UPSTREAM.json).
Исторический архив AutoPrint Fixed доступен в Git.

Установочный ZIP, архив разработки, манифест SHA-256 и протоколы испытаний
сохраняются в `dist/aether-architect/<версия>/`. Git игнорирует этот каталог.
Единый журнал изменений для репозитория, игры и Mod Portal —
[changelog.txt](../src/aether-architect/changelog.txt). По записи каждой версии
готовьте отдельные заметки для GitHub Releases.

```powershell
python -m unittest discover -s tests
```

Офлайн-тесты собирают мод во временной копии, проверяют содержимое ZIP и
повторно собирают распакованный архив разработки.

## Испытания в Factorio

Для игровых стендов нужен Space Age. Сам мод работает и без дополнения.
Если Factorio установлен вне Steam, укажите `--factorio <каталог>` или
`FACTORIO_ROOT`. На Linux распакуйте официальный архив Factorio без
графического интерфейса и укажите его корень. Стенды без `--locale`
запускают `bin/x64/factorio` (по умолчанию из `/opt/factorio` на Linux).
Для оконной проверки с `--locale` нужен графический клиент. Она проходит в Sandbox.

Каждый прогон создаёт отдельный профиль `aa-*` с модами, настройками и
сохранением. По умолчанию профили создаются в каталоге `aether-architect`
системной временной папки. `AETHER_RUNTIME` задаёт другой каталог абсолютным
путём. Стенд записывает путь профиля в протокол.

```powershell
$env:AETHER_RUNTIME = 'D:\Factorio-dev\aether-architect'
```

```powershell
python tools/stability_check.py --package
python tools/blueprint_check.py --package
python tools/blueprint_check.py --package --locale ru
python tools/blueprint_check.py --package --locale en
```

Стенд стабильности проверяет ограничение размера, пошаговую сборку, отмену и
очистку после сбоя. Стенд чертежей проверяет экспорт и повторный импорт,
размещение и доступность входов, а также маркировку выходов.

Оконные прогоны используют реальные обработчики планировщика в Sandbox.
Они проверяют ввод целей, смену единиц и машины, внешнее снабжение, сегменты,
отмену, диагностику и выдачу чертежей. Английский прогон запускается в
1280 × 900 при масштабе 100%, русский — в 1024 × 768 при 125%. Скриншоты
сохраняются в `userdata/script-output/` профиля из протокола.

## Проверка Lua

Локальные LuaLS и определения API размещаются в `dev-tools/` внутри того
же runtime. Для Lua 5.2 и API Factorio 2.1.24 используйте
`dev-tools/luals/bin/lua-language-server.exe` и `dev-tools/factorio-api-2.1.24/`.
Из корня проекта:

```powershell
$aetherRuntime = if ($env:AETHER_RUNTIME) { $env:AETHER_RUNTIME } else {
    Join-Path ([IO.Path]::GetTempPath()) 'aether-architect'
}
$dev = (Resolve-Path (Join-Path $aetherRuntime 'dev-tools')).Path
$mod = (Resolve-Path 'src/aether-architect').Path
$api = (Resolve-Path (Join-Path $dev 'factorio-api-2.1.24')).Path
$log = Join-Path $dev 'luals-log'
New-Item -ItemType Directory -Force -Path $log | Out-Null
$config = Join-Path $log 'check-config.json'
@{ 'runtime.version' = 'Lua 5.2'; 'workspace.library' = @($api); 'workspace.checkThirdParty' = $false } |
    ConvertTo-Json | Set-Content -Encoding utf8 -LiteralPath $config
& "$dev/luals/bin/lua-language-server.exe" "--check=$mod" "--configpath=$config" "--logpath=$log" "--metapath=$dev/luals-meta" --checklevel=Warning --check_format=json
```

LuaLS пишет `check.json` в `dev-tools/luals-log/` и возвращает код 1 при
диагностиках. Сравните результат с исходной версией затронутого Lua-кода.
Команда определяет пути к библиотекам при запуске. Конфигурацию можно
использовать после переноса каталога.

## Внешнее снабжение и выпуск

```powershell
python tools/supply_check.py --package --case battery-chain --measure-minutes 16 --accuracy --require-target
python tools/supply_check.py --package --case chemical100 --mode classic --queued --measure-minutes 16 --accuracy --require-target
python tools/supply_check.py --package --case chemical100 --mode compact --queued --measure-minutes 16 --accuracy --require-target
python tools/supply_check.py --package --planet vulcanus --case molten-copper-export --case molten-iron-export-reuse --measure-minutes 16 --accuracy --require-target
```

Без `--package` стенд использует текущие исходники. Без `--mode` проверяются
Classic и Compact. `--planet` запускает сценарии на выбранной планете.
Сценарии есть для Наувиса, Вулкана, Фульгоры, Глебы и Аквило. Для замера
сопутствующего выпуска каменного кирпича на Вулкане используйте
`--measure-minutes 60`.

С `--queued` оба режима проходят через очередь генерации планировщика.
Протокол указывает время ожидания и длительность вычислительных срезов,
включая P95 и максимум по этапам. Это замер без графики. Оконный стенд
пишет длительность срезов отдельно. `--base-only --case circuits` проверяет
работу без Space Age. `--case god-module --god-module <ZIP>` проверяет
оригинальные рецепты God Module в новом профиле. Для этой цепочки используйте
`--warmup-minutes 50 --measure-minutes 16`. Сценарии `four-input-module`,
`five-input-armor` и `five-input-silo` проверяют все предметные входы на штатных
рецептах.

Для проверки установочного ZIP без дополнений и с God Module запустите
оба режима через очередь. Замените путь к God Module на путь к локальному
архиву мода.

```powershell
python tools/supply_check.py --package --queued --base-only --case circuits --case chemical100 --accuracy --require-target
python tools/supply_check.py --package --queued --case god-module --god-module "D:\Factorio-dev\god-module_0.2.18.zip" --warmup-minutes 50 --measure-minutes 16 --accuracy --require-target
```

В режиме `--base-only` стенд явно отключает дополнения и сверяет
`active_mods` с ожидаемым составом. В протоколе должно быть `"space_age": false`.

При проверке обновления используйте отдельное сохранение с незавершённой
генерацией. После смены версии проверьте отмену старых заданий и очистку
временных объектов. Сверьте цели и настройки открытого планировщика,
затем запустите генерацию заново и проверьте полученный чертёж.

Сырьё поступает через отмеченные входы, выпуск измеряется по штатным
выходам. После прогрева отчёт показывает выпуск за пять равных интервалов.
По умолчанию прогрев занимает 20 игровых минут.
Сложным фабрикам может требоваться дополнительный прогрев, пока заполняются
конвейеры и буферы машин. Для замера установившегося выпуска задайте
`--warmup-minutes` и сравнивайте сборки с одинаковым временем прогрева.
`--accuracy` проверяет, что выпуск отклоняется от цели не более чем на 5%.
С `--require-target` команда завершится с ошибкой, если хотя бы один сценарий
не пройдёт проверку. Для `battery-chain` отдельно проверяется
изоляция жидкостных сетей. На Аквило нагрев идёт через отмеченные тепловые
входы, проверяются температура, размораживание и реакция на отсутствие
входа. Строки чертежей сохраняются в `userdata/script-output/` профиля,
чей путь указан в отчёте.

## Приёмка

В `report.md` кратко укажите результат, изменения, фактические проверки,
их итоги и ограничения. Числа приводите там, где они влияют на решение.
Полные протоколы остаются в JSON, не дублируйте их в отчёте.

Для существенного изменения достаточно одного ZIP до 50 000 000 байт.
Включите отчёт, нужные протоколы и материалы для сравнения.
Пакеты и манифест включайте, когда они нужны для проверки сборки.
`SHA256.json` связывает вложения с отчётом. Не включайте рабочие профили,
кэши, сохранения и повторяющиеся материалы. Для малой правки достаточно
краткого отчёта без архива. Не повторяйте действительные проверки
только ради упаковки результатов.
