# Сборка и проверки

## Сборка

Из корня проекта запустите `python tools/build.py` с Python 3.11+.
Инструмент проверяет лицензию, исходный архив AutoPrint Fixed, утверждённые
PNG и локализацию. Архивы воспроизводимы и используют версию из
`src/aether-architect/info.json`.

Пакет Factorio, самостоятельный архив разработки и манифест SHA-256
появляются в `dist/aether-architect/<версия>/`, там же сохраняются протоколы
игровых прогонов. Git игнорирует `dist/` и локальные архивы. Они не нужны
для сборки. Исторические отчёты доступны из [истории проекта](../HISTORY_RU.md).

```powershell
python -m unittest discover -s tests
```

Офлайн-тесты собирают мод во временной копии, проверяют содержимое ZIP и
повторно собирают распакованный архив разработки.

## Factorio

Для приёмки 0.6.1 использовался Factorio 2.1.25. Для поставляемых игровых
стендов требуется Space Age. Сам мод работает и без дополнения. Укажите
`--factorio <каталог>` или переменную `FACTORIO_ROOT`, если игра установлена
вне Steam. Каждый прогон создаёт отдельные моды, настройки и сохранение
во временном профиле `aa-*` вне репозитория. По умолчанию профили
создаются в каталоге `aether-architect` системной временной папки.
Чтобы использовать вынесенный runtime, задайте `AETHER_RUNTIME`
абсолютным путём к его корню. Тест записывает путь профиля в протокол.
Для оконных прогонов используется Sandbox. На Linux распакуйте официальный
headless-архив Factorio и передайте его корень через `--factorio` или
`FACTORIO_ROOT` (по умолчанию `/opt/factorio`). Стенды без `--locale`
запускают `bin/x64/factorio`. Для `--locale` нужен оконный клиент.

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
Пути к библиотекам вычисляются при запуске, поэтому перенос
runtime не требует редактирования конфигурации.

## Внешнее снабжение и выпуск

```powershell
python tools/supply_check.py --package --case battery-chain --measure-minutes 16 --accuracy --require-target
python tools/supply_check.py --package --case chemical100 --mode classic --staged-classic --measure-minutes 16 --accuracy --require-target
python tools/supply_check.py --package --planet vulcanus --case molten-copper-export --case molten-iron-export-reuse --measure-minutes 16 --accuracy --require-target
```

Без `--package` стенд использует текущие исходники. Без `--mode` проверяются
Classic и Compact. `--planet` запускает сценарии на выбранной планете.
Сценарии есть для Наувиса, Вулкана, Фульгоры, Глебы и Аквило. Для замера
сопутствующего выпуска каменного кирпича на Вулкане используйте
`--measure-minutes 60`.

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

Для существенного изменения достаточно одного ZIP до 50 000 000 байт:
отчёт, необходимые протоколы, сравнения и другие доказательства.
Пакеты и манифест включайте, когда они нужны для проверки сборки.
`SHA256.json` связывает вложения с отчётом. Не включайте рабочие профили,
кэши, сохранения и повторяющиеся материалы. Для малой правки достаточно
краткого отчёта без архива. Не повторяйте действительные проверки
только ради упаковки результатов.
