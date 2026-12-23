# Сборка и проверки

[English](BUILD.md) · **Русский**

## Сборка

Из корня проекта с Python 3.11 или новее запустите сборку в новый каталог.
Примеры рассчитаны на PowerShell, если не указано иначе.

```powershell
$buildOut = Join-Path ([IO.Path]::GetTempPath()) "aether-build-$(New-Guid)"
python tools/build.py --out $buildOut
```

Инструмент сверяет лицензию мода с лицензией проекта, проверяет заголовки и
размеры PNG-значков и обе локализации. Версию берёт из
`src/aether-architect/info.json`, поле `upstream_sha256` манифеста из
[UPSTREAM.json](../src/aether-architect/UPSTREAM.json). Исходный архив
AutoPrint Fixed хранится в истории Git:
`v0.6.0:vendor/autoprint-fixed_0.2.2.zip`.

Установочный ZIP, архив разработки и манифест контрольных сумм сохраняются
в `--out`, а без этого параметра в `dist/aether-architect/<version>/`.
Каталог назначения не должен существовать, даже если он пуст; у `--out`
должен существовать родительский каталог. В установочный ZIP попадают
только файлы каталога мода из [списка сборки](../tools/package-files.txt).
Архив разработки содержит файлы из всего списка и установочный ZIP.
Обновляйте список, если добавляете или удаляете файл поставки. Не храните
опубликованные установщики в каталогах сборки и тестов.

Перед проверками в Factorio запустите офлайн-тесты:

```powershell
python -m unittest discover -s tests
```

Они собирают мод во временной копии, проверяют содержимое ZIP и повторно
собирают распакованный архив разработки.

### Проверка релиза

Из корня отдельной рабочей копии с согласованной ревизией зафиксируйте
точный состав и байты файлов сборки. PowerShell-пример формирует
`source.json` по [списку сборки](../tools/package-files.txt). Массив `tree`
содержит путь `path` от корня с прямыми слешами, `mode` со значением
`"100644"`, размер файла `bytes` и хеш `sha256` в нижнем регистре.
Манифест записывается в UTF-8 без BOM.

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

Сохраните ревизию и `$manifestSha256` вместе с результатом сборки. Запустите
следующую команду в той же оболочке и рабочей копии. Версия должна совпадать с
`info.json` и верхней записью `changelog.txt`. Каталог `--out` должен быть новым,
за пределами проекта, с существующим родительским каталогом.

```powershell
$modVersion = (Get-Content -Raw -LiteralPath 'src/aether-architect/info.json' | ConvertFrom-Json).version
$releaseOut = Join-Path $releaseWork 'verified-install'
python tools/release_check.py --manifest $sourceManifest --manifest-sha256 $manifestSha256 --version $modVersion --out $releaseOut
```

В оболочке POSIX задайте `SOURCE_MANIFEST_SHA256` из сохранённого хеша и
`MOD_VERSION` из `info.json`. Укажите путь к тому же манифесту:

```sh
python tools/release_check.py --manifest ../source.json --manifest-sha256 "$SOURCE_MANIFEST_SHA256" --version "$MOD_VERSION" --out ../verified-release
```

Инструмент сверяет байты исходников до и после двух независимых сборок,
сравнивает архивы и сохраняет в `--out` установочный ZIP,
`manifest.json` и `reproducibility.json`. Не заменяйте опубликованный ZIP
новой сборкой с тем же номером версии. Для репозитория, игры и Mod Portal
используйте единый [журнал изменений Factorio на английском](../src/aether-architect/changelog.txt).
На основе каждой записи готовьте отдельные
[заметки для GitHub Releases](CONTRIBUTING_RU.md#заметки-к-релизу).

## Испытания в Factorio

Мод работает в Factorio 2.1 с Space Age и без него. Для стендов используйте
Factorio 2.1.24 или более позднюю версию серии 2.1. Стенды чертежей и
стабильности запускаются с Space Age. Стенд выпуска тоже включает его,
если не задан `supply_check.py --base-only`. Стенды расчёта ресурсов и
разводки сопродуктов всегда запускаются без Space Age.

Если Factorio установлен не в каталоге по умолчанию, укажите
`--factorio <directory>` или задайте `FACTORIO_ROOT`. Стенды запускают
`bin/x64/factorio.exe` на Windows и `bin/x64/factorio` на Linux.
Путь по умолчанию на Linux — `/opt/factorio`, туда можно распаковать
официальный серверный архив. Для `blueprint_check.py --locale` нужен
графический клиент; проверка проходит в Sandbox.

Чтобы проверить установочный ZIP текущими стендами чертежей, стабильности,
выпуска или разводки сопродуктов, передайте `--package <path-to-zip>` и
`--package-sha256 <expected-sha256>` из поля `install_zip.sha256`
`manifest.json` этой сборки. Имя архива и версия мода в нём должны
совпадать с `info.json` в рабочей копии. При несовпадении стенд остановится
до создания профиля. Без этих параметров стенды чертежей, стабильности и
выпуска используют текущие исходники; стенду разводки сопродуктов нужен ZIP.

Чтобы повторить проверку опубликованного релиза, используйте отдельную
рабочую копию на его теге, оригинальный ZIP и манифест этой сборки. Даже
при том же номере версии байты исходников могут отличаться. Берите команды
стенда из выбранной ревизии (`--help`). Например, в `v0.7.1` у стендов
чертежей, стабильности и выпуска `--package` был флагом без аргумента и
брал ZIP из `dist/aether-architect/0.7.1/`. Если стенд не принимает
`--package-sha256`, сверьте хеш ZIP отдельно перед запуском.

Каждый прогон создаёт отдельный профиль `aa-*` с модами, настройками и
сохранением. Не используйте основной профиль, сохранения и установленные
моды в тестах. Для ручных проверок в Sandbox или редакторе карт тоже
используйте временный профиль. По умолчанию профили создаются в каталоге
`aether-architect` системной временной папки; `AETHER_RUNTIME` задаёт другой
каталог абсолютным путём. Стенд записывает путь профиля в протокол. Стенды
чертежей, стабильности и выпуска сохраняют протокол в профиле, если не
задан `--out <new-report.json>`. Для стенда разводки сопродуктов `--out`
обязателен. Указывайте новый файл в существующем каталоге; готовые отчёты
не перезаписываются.

```powershell
$env:AETHER_RUNTIME = 'D:\Factorio-dev\aether-architect'
```

Используйте `$buildOut` из примера сборки или укажите в этой переменной
каталог с выбранным ZIP и манифестом:

```powershell
$manifest = Get-Content -Raw -LiteralPath (Join-Path $buildOut 'manifest.json') -Encoding UTF8 | ConvertFrom-Json
$package = Join-Path $buildOut $manifest.install_zip.name
$packageSha256 = $manifest.install_zip.sha256
python tools/stability_check.py --package $package --package-sha256 $packageSha256
python tools/blueprint_check.py --package $package --package-sha256 $packageSha256
python tools/blueprint_check.py --package $package --package-sha256 $packageSha256 --locale ru
python tools/blueprint_check.py --package $package --package-sha256 $packageSha256 --locale en
```

Стенд стабильности проверяет ограничение размера, пошаговую сборку, отмену и
очистку после сбоя. При сборке в очереди в режимах «Обычная» и «Компактная»
с `blueprint_out=false` обработчик получает сводку без строки чертежа и числа
объектов. При `blueprint_out=true` результат включает экспортированный
чертёж. Ожидаемый отказ проверки маршрута записывается как `refused`,
неожиданное исключение как `bug`.

Стенд чертежей проверяет экспорт и повторный импорт, размещение, доступность
входов и маркировку выходов. Оконные прогоны используют реальные обработчики
планировщика в Sandbox. Они проверяют ввод целей, смену единиц и машины,
внешнее снабжение, сегменты, отмену, диагностику и выдачу чертежей.
Английский прогон запускается в 1280 × 900 при масштабе 100%, русский — в
1024 × 768 при 125%. Скриншоты сохраняются в `userdata/script-output/`
профиля из протокола. Для одинаковых публичных скриншотов запустите
`python tools/blueprint_check.py --locale en --screenshot-profile` и повторите с
`--locale ru`. Профиль использует окно 1100 × 1000 при масштабе 100%, быстрый
конвейер и быстрый манипулятор. Пример электронных схем использует сборочный
автомат 2 и сохраняет `factory-example.png` со скрытым игровым интерфейсом.
Перед публикацией обрежьте скриншоты планировщика по внешней границе окна
Aether Architect. Интерфейс Factorio и карта вокруг окна не должны попадать в кадр. Другие проверки описаны в
[списке стендов](../tests/README_RU.md).

### Проверка обновления

Для проверки обновления до версии 0.7.3 используйте отдельные копии
сохранений, созданных с опубликованным ZIP версии 0.7.2.

1. Оставьте незавершённую генерацию. После загрузки с новым ZIP проверьте
   смену версии и однократную отмену задания. Убедитесь, что область
   удалённой сборки очищена, а старые поверхности, принадлежность которых
   планировщик не может подтвердить, остались без изменений.
   Сверьте цели, настройки и ручной выбор рецептов. Запустите генерацию
   заново и проверьте чертёж.
2. Оставьте готовый чертёж, который ещё не выдан из-за занятого курсора и
   заполненного инвентаря. После обновления освободите место или очистите
   курсор, откройте планировщик и нажмите **Забрать чертёж**. Повторите
   сценарий с готовой книгой и кнопкой **Забрать книгу чертежей**.
   В обоих случаях проверьте, что результат выдан ровно один раз и
   повторно не предлагается после открытия планировщика или загрузки
   сохранения.

Оригинальные сохранения в тестах не меняйте. Загрузка без смены версии
проверяет восстановление очереди, а не обновление мода.

## Проверка Lua

Пример рассчитан на Windows. В чистой рабочей копии нет LuaLS и
определений API. Подготовьте их заранее в `dev-tools/` внутри
`AETHER_RUNTIME`, а если переменная не задана, в подкаталоге
`aether-architect` системной временной папки. Пример использует Lua 5.2,
`dev-tools/luals/bin/lua-language-server.exe` и определения API Factorio
2.1.24 из `dev-tools/factorio-api-2.1.24/`. Для сравнения ревизий оставьте
те же LuaLS и определения. Из корня проекта:

```powershell
$aetherRuntime = if ($env:AETHER_RUNTIME) { $env:AETHER_RUNTIME } else {
    Join-Path ([IO.Path]::GetTempPath()) 'aether-architect'
}
$dev = (Resolve-Path -LiteralPath (Join-Path $aetherRuntime 'dev-tools')).Path
$mod = (Resolve-Path -LiteralPath 'src/aether-architect').Path
$api = (Resolve-Path -LiteralPath (Join-Path $dev 'factorio-api-2.1.24')).Path
$log = Join-Path $dev 'luals-log'
New-Item -ItemType Directory -Force -Path $log | Out-Null
$config = Join-Path $log 'check-config.json'
$luaConfig = @{ 'runtime.version' = 'Lua 5.2'; 'workspace.library' = @($api); 'workspace.checkThirdParty' = $false } |
    ConvertTo-Json
[IO.File]::WriteAllText($config, $luaConfig, [Text.UTF8Encoding]::new($false))
& "$dev/luals/bin/lua-language-server.exe" "--check=$mod" "--configpath=$config" "--logpath=$log" "--metapath=$dev/luals-meta" --checklevel=Warning --check_format=json
```

LuaLS пишет `check.json` в `dev-tools/luals-log/` и возвращает код 1 при
диагностиках выбранного уровня. Сравните результат с исходной ревизией
затронутого Lua-кода. Команда определяет пути к библиотекам при запуске,
поэтому её можно повторить после переноса каталога.

## Сравнение времени работы очереди

Для оценки изменения без смены чертежа сравните два успешных
[прогона выпуска](#внешнее-снабжение-и-выпуск) с `--queued` одной версии
мода с одинаковыми стендом, сценариями и условиями. Каждый запуск делайте
из рабочей копии, чьи файлы Lua побайтно совпадают с проверяемым модом.
Это важно при сравнении разных сборок с одним номером версии.
`perf_compare.py` принимает только протоколы с `"source_matches_tested_lua": true`.
Сверьте сборку движка, подачу, параметры стенда и проверку точности отдельно:

```powershell
python tools/perf_compare.py before.json after.json --require-same-outcome
```

Флаг проверяет совпадение экспортированного чертежа, объёма работы
маршрутизатора и средних значений производства и отбора за весь замер.
Он не сравнивает пять интервалов отбора и фактическую подачу сырья;
если эти данные важны для вывода, сверяйте исходные отчёты. Без флага
различия в проверяемых полях выводятся в `outcome_changes`.
Сравнение не запускает Factorio.

## Внешнее снабжение и выпуск

Для проверки ZIP используйте `$package` и `$packageSha256` из
[примера проверки в Factorio](#испытания-в-factorio).

```powershell
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --case battery-chain --measure-minutes 16 --accuracy --require-target
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --case chemical100 --mode classic --queued --measure-minutes 16 --accuracy --require-target
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --case chemical100 --mode compact --queued --measure-minutes 16 --accuracy --require-target
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --planet vulcanus --case molten-copper-export --case molten-iron-export-reuse --measure-minutes 40 --accuracy --require-target
```

Без `--package` и `--package-sha256` стенд использует текущие исходники.
Без `--mode` проверяются режимы `classic` и `compact`. `--planet` запускает сценарии
на выбранной планете. Сценарии есть для Наувиса, Вулкана, Фульгоры, Глебы
и Аквило. Для замера сопутствующего выпуска каменного кирпича на Вулкане
используйте `--measure-minutes 60`.

С `--queued` оба режима проходят через очередь генерации планировщика.
Протокол указывает время ожидания и длительность вычислительных срезов,
включая медиану (P50), P95 и максимум по этапам. Это замер без графики.
Оконный стенд пишет длительность срезов отдельно. `--base-only --case circuits`
проверяет работу базовой игры. `--case god-module --god-module <ZIP>`
проверяет оригинальные рецепты God Module в новом профиле. Для этой
цепочки используйте `--warmup-minutes 50 --measure-minutes 16`. Сценарии
`four-input-module`, `five-input-armor` и `five-input-silo` проверяют все
предметные входы на штатных рецептах.

Для проверки установочного ZIP без дополнений и с God Module запустите
оба режима через очередь. Замените путь к God Module на путь к локальному
архиву мода.

```powershell
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --queued --base-only --case circuits --case chemical100 --accuracy --require-target
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --base-only --case cable-default --case cable-explicit --mode classic --warmup-minutes 5 --measure-minutes 10 --accuracy --require-target
python tools/supply_check.py --package $package --package-sha256 $packageSha256 --queued --case god-module --god-module "D:\Factorio-dev\god-module_0.2.18.zip" --warmup-minutes 50 --measure-minutes 16 --accuracy --require-target
```

В режиме `--base-only` стенд явно отключает дополнения и сверяет
`active_mods` с ожидаемым составом. В протоколе должно быть `"space_age": false`.

Сырьё поступает через отмеченные входы, выпуск измеряется по штатным
выходам. После прогрева отчёт показывает выпуск за пять равных интервалов.
По умолчанию прогрев занимает 20 игровых минут. Сложным фабрикам может
понадобиться более долгий прогрев, пока заполняются конвейеры и буферы машин.
Для замера установившегося выпуска задайте `--warmup-minutes` и сравнивайте
сборки с одинаковым временем прогрева.

`--accuracy` требует фактический отбор в пределах ±5% от цели и выпуск
не ниже 95%: накопленный до замера запас не заменяет производство.
Проверяются также пять интервалов отбора с допуском на одну партию
на границе интервала. Если одна партия больше 5% ожидаемого количества
за весь замер, продлите замер. Например, для цели в один предмет в минуту
с партией из одного предмета нужно не меньше 20 минут замера после прогрева.

`--quick` подходит для диагностики, но не заменяет проверку установившегося
выпуска. С `--require-target` команда завершится с ошибкой, если хотя бы
один сценарий не пройдёт проверку. Для `battery-chain` отдельно проверяется
изоляция жидкостных сетей. На Аквило нагрев идёт через отмеченные тепловые
входы, проверяются температура, размораживание и реакция на отсутствие
входа. Строки чертежей сохраняются в `userdata/script-output/` профиля,
чей путь указан в отчёте.

Внешний жидкостный вход не обязательно находится на границе фабрики:
если обычный подход занят, изолированная подземная пара может вывести вход
внутрь её габарита. После повторного импорта проверяйте отмеченную точку,
две свободные клетки подхода, оба конца подземной пары и отсутствие смешения
жидкостей. Для `battery-chain` на Наувисе проверяйте оба режима через
`--queued --base-only`. Если нужен выпуск при заданной норме подачи,
отдельно ограничьте и запишите фактическую подачу в тестовом профиле:
обычный стенд воспроизводит подключение и выпуск, но не ограничивает
нефтяной газ нужной плану нормой.

## Проверка маршрутизации сопродуктов

Режимы планировщика, ограничения и поля отчёта описаны в
[справке по разводке ресурсов](MATERIAL_ROUTING_RU.md). Расчётные потоки
не показывают измеренный выпуск. Ограничивайте суммарную подачу по всем
входам одного ресурса. Освобождайте основной выход и отмеченные выходы
избытка.

`tests/game/material_ports.lua` и `tools/material_routing_check.py`
повторно импортируют экспортированный чертёж, отмеряют вход по игровым тикам
и замеряют внешний отбор. Укажите каталог с установочным ZIP и манифестом
его сборки (см. [правила проверки ZIP](#испытания-в-factorio)):

```powershell
$releaseDir = 'D:\Factorio-dev\verified-install'
$manifest = Get-Content -Raw -LiteralPath (Join-Path $releaseDir 'manifest.json') -Encoding UTF8 | ConvertFrom-Json
$package = Join-Path $releaseDir $manifest.install_zip.name
$packageSha256 = $manifest.install_zip.sha256
$report = Join-Path ([IO.Path]::GetTempPath()) "aether-material-$(New-Guid).json"
python tools/material_routing_check.py --package $package --package-sha256 $packageSha256 --fixture-data tests/game/solver_material_data.lua --out $report --case item-full --case item-partial --case oil --case oil-variant
```

Этот запуск проверяет полное и частичное покрытие для предметов и два
жидкостных варианта. Для общей жидкостной сети, повёрнутых подключений и
повторного выбора промежуточного рецепта запустите следующие сценарии с тем
же ZIP. Внешний файл тестовых прототипов для них не нужен:

```powershell
$report = Join-Path ([IO.Path]::GetTempPath()) "aether-material-network-$(New-Guid).json"
python tools/material_routing_check.py --package $package --package-sha256 $packageSha256 --out $report --case fluid-many --case fluid-many-rotated --case recipe-intermediate
```

Без `--mode` стенд проверяет режимы `classic` и `compact`. В отчёте раздельно
указаны плановая и фактическая подача, производство и выданный объём.
По умолчанию 20 игровых минут прогрева и 10 минут замера, разбитого
на пять интервалов. Жидкость удаляется только из внешних баков за насосами.
Результаты прежних прогонов в [справке](MATERIAL_ROUTING_RU.md)
относятся к проверенным тогда сборкам, а не к текущему ZIP. Сохраняйте
отчёт и SHA-256 ZIP для проверенного кандидата.

## Приёмка

Укажите проверенную ревизию или SHA-256 установочного ZIP, какие проверки
прошли и что осталось непроверенным. Сохраните нужные протоколы и не
повторяйте действительные проверки только ради оформления.

Для обычной приёмки отдельный файл отчёта и ZIP не нужны. Если материалы
нужно передать вне команды, можно приложить краткий `report.md` и нужные
протоколы одним ZIP. Установочный пакет, манифест и список контрольных
сумм вложений (`SHA256.json`) добавляйте, только если они нужны
получателю. Не включайте рабочие профили, кэши, сохранения и дубли.
