# Сборка и проверки


## Локальный выпуск 0.5.0

```powershell
python tools/build_050.py
python -m unittest discover -s tests
```

Сборка создаёт установочный ZIP и архив разработки в `dist/`. Проверяются
лицензия, графика, локализация, структура пакета и эталон 0.5.0. Проверка
исторического ZIP 0.4.9 использует его SHA-256 и сравнивает файлы вне
области выпуска. Хеши пакетов записываются в `dist/0.5.0/manifest.json`.
Свежие протоколы испытаний входят в отдельный архив приёмки.

`--working` собирает пакет для разработки в `.runtime/working/`.
При намеренном изменении состава выпуска эталон обновляется командой
`python tools/build_050.py --refresh-reference`.

Для замеров используйте отдельную копию `src/`, `tests/`, `tools/` и `dist/`.
Стенды запускаются в изолированных профилях и записывают туда игровые
сохранения. Итоговые отчёты остаются в `dist/0.5.0/` этой копии.
Флаг `--package` читает `dist/aether-architect-autoprint_0.5.0.zip`.
Чтобы прогнать рабочий ZIP с этим флагом, скопируйте его из
`.runtime/working/` в `dist/` **тестовой копии**.

```powershell
# Установочный ZIP 0.5.0 из dist/
python tools/supply_check.py --package --case battery-chain --measure-minutes 16
# Рабочие исходники из src/
python tools/supply_check.py --case accumulator250 --case battery250 --case battery-chain --measure-minutes 16 --accuracy --require-target
python tools/supply_check.py --case shared-battery --measure-minutes 16 --accuracy --require-target
python tools/supply_check.py --case chemical100 --case chemical-capacity --mode classic --staged-classic --measure-minutes 16 --accuracy --require-target
python tools/supply_check.py --case chemical100 --case chemical-capacity --mode compact --measure-minutes 16 --accuracy --require-target
python tools/supply_check.py --planet gleba --case agricultural --measure-minutes 20 --accuracy --require-target
python tools/supply_check.py --planet vulcanus --case molten-copper-export --case molten-iron-export-reuse --measure-minutes 16 --accuracy --require-target
python tools/supply_regression_043.py
python tools/stability_check.py
```

Для `battery-chain` после 20 минут прогрева проверяются выпуск в каждом
из пяти окон замера и изоляция внутренних жидкостей после достройки входов.
Отчёт содержит выпуск по рецептам, число циклов и состояние жидкостных сегментов.

`--accuracy` проверяет средний выпуск в диапазоне ±5% и сохраняет пять окон
замера, расход внешнего сырья, подключения и время сборки. Для выпуска
партиями нижняя граница контрольного окна допускает сдвиг одной партии
через границу окна. Для среднего по всему замеру действует заданный допуск.
На отдельные выходы, отмеченные «Spoilage or surplus output», стенд
подключает отвод побочных продуктов и учитывает их в протоколе.
Проверьте поле `engine` в отчёте при сравнении результатов разных версий.

### Планеты Space Age

```powershell
foreach ($planet in 'nauvis', 'vulcanus', 'fulgora', 'gleba', 'aquilo') {
    $minutes = if ($planet -eq 'vulcanus') { 60 } else { 20 }
    python tools/supply_check.py --planet $planet --measure-minutes $minutes --accuracy --require-target
}
```

Для каждой команды создаётся новый профиль `.runtime/aa-planet-*`.
Для предрелизной приёмки используйте Factorio 2.1.25 с Space Age. Укажите
`--factorio` с каталогом нужного движка, если он установлен вне Steam.
Стенд решает задачи Classic и Compact на поверхности
самой планеты, проверяет её свойства и размещает импортированный чертёж
обычным режимом строительства. Выпуск измеряется на выходных лентах в пяти
окнах после 20 игровых минут прогрева. `supply-acceptance.json` и строки
чертежей остаются в изолированном профиле.
Часовой замер Vulcanus позволяет проверить малый сопутствующий выпуск
каменного кирпича. Отдельно этот случай запускается параметром
`--case casting-lava-reuse`.

Стенд подаёт сырьё только через штатные точки подключения, дозирует свежие
питательные вещества на Gleba, обеспечивает питание и отводит отходы с
выходной ленты. Тестовая фракция заключает перемирие с местными врагами,
чтобы атаки не прерывали замер. Для Fulgora стенд ставит
молниеприёмники. На Aquilo топливные башни стоят за пределами чертежа
и греют фабрику через отмеченные входы. Стенд проверяет отсутствие
замёрзших объектов после прогрева, пять окон выпуска и температуры, а
также отклонение сети с удалённым входом. Потребление тепла вычисляется
по сожжённому топливу за вычетом изменения теплового запаса сети.

```powershell
python tools/supply_check.py --planet aquilo --measure-minutes 16 --accuracy --require-target
```

В Aquilo входят полная литиевая цепочка, отдельная выплавка лития и
многомашинное производство ледяных платформ. На входе тепла указаны
минимальные мощность и температура на самой трубе чертежа. Для длинной
внешней подводки учитывайте её собственный перепад температуры.


## Принятый выпуск 0.4.9

Для воспроизведения принятого выпуска используйте исходный снимок 0.4.9 с его инструментами
или распакованный dev-ZIP выпуска. Требуется Python 3.11+.

```powershell
python tools/build_049.py
python -m unittest discover -s tests
```

Для сборки достаточно стандартной библиотеки Python. Оба ZIP создаются
в `dist/` с фиксированными метаданными и порядком записей. Записи хранятся
без сжатия, поэтому байты ZIP не зависят от версии zlib.

- `aether-architect-autoprint_0.4.9.zip` — установочный пакет Factorio.
- `aether-architect_0.4.9-dev.zip` — самостоятельный пакет разработки
  с исходниками, утверждёнными PNG, инструментами, тестами и эталонами.
- `dist/0.4.9/manifest.json` — SHA-256 архивов, файлов мода и протоколов
  приёмки. Манифест создаётся после упаковки dev-ZIP.

Сборка сверяет MIT-лицензию, исходный пакет AutoPrint Fixed, SHA-256 и
содержимое эталонного установочного ZIP 0.4.8. Допустимы изменения только
в версии, журнале изменений, заголовке руководства и трёх PNG. Проверяются
размеры и формат RGBA, а также побайтное совпадение игровых ресурсов
с [миниатюрой](../assets/AA-logo.png),
[иконкой панели](../assets/AA-shortcut.png) и
[иконкой меню](../assets/AA-shortcut-small.png).
Для намеренного обновления только эталона 0.4.9 используется
`python tools/build_049.py --refresh-reference`.

Проверки Factorio 2.1.24 с Space Age используют отдельные профили.
Для русской и английской локализаций оконный инструмент запускает
встроенный Sandbox. Проверка геометрии загружает установочный ZIP
и сверяет созданные, экспортированные и повторно импортированные чертежи.

```powershell
python tools/stability_check.py --package
python tools/supply_regression_043.py --package
python tools/supply_regression_043.py --package --gui-only --locale ru
python tools/supply_regression_043.py --package --gui-only --locale en
```

LuaLS запускается из корня по команде в `AGENTS.md` после локальной
настройки с определениями API Factorio 2.1.24. Игровые проверки и LuaLS
идут отдельно от офлайн-сборки.

## 0.4.8

Исторические команды для отдельной копии из dev-ZIP 0.4.8 с Python 3.11+.

```powershell
python tools/build_048.py
python -m unittest discover -s tests
```

Сборка сверяет лицензию и исходный пакет, проверяет словари и сравнивает
файлы мода с эталонным ZIP 0.4.7. Различия допустимы в метаданных выпуска,
руководствах, словарях и `scripts/gui.lua`. Эталон 0.4.8 обновляется только
при намеренных изменениях командой `python tools/build_048.py --refresh-reference`.
Манифест с SHA-256 обоих архивов находится в `dist/0.4.8/manifest.json`.
Сборка создаёт в `dist/` два архива:

- `aether-architect-autoprint_0.4.8.zip` — установочный пакет. Имя содержит
  технический ID мода для совместимости с Factorio.
- `aether-architect_0.4.8-dev.zip` — архив разработки с исходниками, тестами,
  инструментами сборки и эталонным ZIP 0.4.7.

Архивы разработки 0.4.2–0.4.7 хранятся локально в `archive/releases/`
и используют тот же шаблон имени. Поставляемые отчёты приёмки имеют
суффикс `-acceptance.json`.

Для проверки в Factorio 2.1.24 с Space Age:

```powershell
python tools/stability_check.py --package
python tools/supply_regression_043.py --package --gui-only --locale ru
python tools/supply_regression_043.py --package --gui-only --locale en
python tools/supply_regression_043.py --package --compare-047
```

Оконные проверки используют встроенную песочницу и отдельные профили.
Сравнение по SHA-256 проверяет полные строки экспорта чертежей, включая
сущности, связи, дисплеи и теги. Оно запускает обе версии последовательно,
и случай химической науки в компактном режиме может занимать несколько
минут на каждую версию. LuaLS запускается из корня по команде в `AGENTS.md`.

## 0.4.7

Исторические команды для отдельной копии из dev-ZIP 0.4.7.

Из корня проекта или распакованного архива разработки, с Python 3.11+:

```powershell
python tools/build_047.py
python -m unittest discover -s tests
```

Сборка проверяет MIT-лицензию, SHA-256 архивов происхождения, размеры PNG,
пары ключей и заполнителей локализаций и файлы вне области ребрендинга по
эталону 0.4.6. Для намеренного обновления эталона 0.4.7 используется
`python tools/build_047.py --refresh-reference`. Хеши ZIP и протоколов
записываются в `dist/0.4.7/manifest.json`. Полноразмерный логотип находится в
`assets/aether-architect-logo.png`, готовые PNG входят в исходники мода.
Стандартная сборка использует готовые ресурсы из исходников.

Игровые проверки работают с Factorio 2.1.24 и Space Age, создают отдельные
профили в `.runtime/` и записывают результаты в `dist/0.4.7/`.

```powershell
python tools/stability_check.py --package
python tools/supply_regression_043.py --package --gui
python tools/supply_check.py --package --case chemical100 --mode classic --measure-minutes 16 --require-target
python tools/supply_check.py --package --case chemical100 --mode compact --measure-minutes 16 --require-target
python tools/supply_check.py --package --case chemical-capacity --mode classic --staged-classic --require-target
python tools/supply_check.py --package --case chemical-capacity --mode compact --measure-minutes 16 --require-target
```

Для оконной проверки нужен рабочий стол. LuaLS запускается из корня проекта
по команде в `AGENTS.md`.

## 0.4.6

Исторические команды для отдельной копии из dev-ZIP 0.4.6.

Сборку и офлайн-проверку запускайте из корня проекта или распакованного dev-ZIP.

```powershell
python tools/build_046.py
python -m unittest discover -s tests
```

Нужен Python 3.11+ со стандартной библиотекой. Сборка проверяет
оригинальный ZIP и лицензию AutoPrint Fixed, фиксирует SHA-256 эталона
0.4.5 и сверяет файлы вне области выпуска с 0.4.5. Для намеренных изменений
мода обновите эталон командой `python tools/build_046.py --refresh-reference`.
Манифест в `dist/0.4.6/manifest.json` содержит хеши обоих ZIP и отчётов.

Игровые команды требуют Factorio 2.1.24 с Space Age. Они создают
одноразовые профили в `.runtime/` и записывают JSON в `dist/0.4.6/`.

```powershell
python tools/supply_check.py --baseline 0.4.5 --case chemical-capacity --mode classic
python tools/supply_check.py --package --case chemical-capacity --mode classic --require-target
python tools/supply_check.py --package --case chemical-capacity --mode classic --staged-classic --require-target
python tools/supply_check.py --package --case chemical-capacity --mode compact
python tools/supply_check.py --package --case chemical-capacity --mode compact --measure-minutes 16 --require-target
python tools/supply_check.py --package --case chemical100 --mode classic --measure-minutes 16 --require-target
python tools/supply_check.py --package --case chemical100 --mode compact --measure-minutes 16 --require-target
python tools/supply_check.py --package --case circuits --case battery250 --case rails --case battery-chain
python tools/supply_check.py --baseline 0.4.5 --case military --case production --case chemical --case accumulator250 --mode classic --quick
python tools/supply_check.py --package --case military --case production --case chemical --case accumulator250 --mode classic --quick
python tools/stability_check.py --package
python tools/supply_regression_043.py --package --gui
```

В `--staged-classic` используются те же этапы и бюджет среза, что при
пошаговой сборке из игры. Сумма и максимум срезов измеряются отдельно от
симуляции. По умолчанию прогрев занимает 20 игровых минут, замер — 10.
Для химической науки 100/мин замер в 16 минут покрывает ровно 50 циклов
сборочного автомата 3. Флаг `--baseline` по умолчанию выбирает ZIP 0.4.5.

## 0.4.5

Исторические команды для отдельной копии из dev-ZIP 0.4.5.

```powershell
python tools/build_045.py
python -m unittest discover -s tests
```

Сборка проверяет лицензию и оригинальные файлы AutoPrint Fixed, сверяет
исходники вне области изменений с 0.4.4 и детерминированно собирает
установочный и dev-ZIP. При намеренной правке исходников обновите эталон
командой `python tools/build_045.py --refresh-reference`. Сборка использует
только Python 3.11+ и стандартную библиотеку.

Игровые стенды изолированы в `.runtime/` и требуют Factorio 2.1.24 с Space Age.
Для GUI нужен оконный сеанс. Используйте `--factorio` или `FACTORIO_ROOT`
для нестандартного каталога игры.

```powershell
python tools/stability_check.py --package
python tools/supply_regression_043.py --package --gui
python tools/supply_check.py --baseline --case chemical100
python tools/supply_check.py --package --case chemical100 --measure-minutes 16 --require-target
python tools/supply_check.py --package --case circuits --case battery250 --case rails --require-target
python tools/supply_check.py --package --case battery-chain
```

По умолчанию стенд выпуска даёт 20 игровых минут на прогрев и измеряет
10 минут. Для химической науки 16 минут дают ровно 50 полных циклов
сборочного автомата 3. Стенд сохраняет пять последовательных значений с
выходных лент. `--quick` использует 5 минут прогрева и 2 минуты измерения.
Флаг `--baseline` загружает установочный ZIP 0.4.4, `--baseline 0.4.3`
выбирает 0.4.3. Отчёты записываются в `dist/0.4.5/`. Повторная сборка
включает эти отчёты в dev-ZIP.

## 0.4.4

Исторические команды для отдельной копии из dev-ZIP 0.4.4.

```powershell
python tools/build_044.py
python -m unittest discover tests
python tools/stability_check.py --package
python tools/supply_regression_043.py --package
python tools/supply_check.py --case chemical100 --case battery250 --case rails --case battery-chain
```

Флаг `--baseline` в `supply_check.py` выбирает 0.4.3. `--quick` сокращает
измерение до 5+2 игровых минут; его результаты не смешиваются с 20+10.
Отчёты и манифест находятся в `dist/0.4.4/`. Сборка сверяет неизменённые
файлы с 0.4.3 и лицензию с оригиналом. Для намеренного обновления эталона
выпуска используйте `python tools/build_044.py --refresh-reference`.

Ниже — историческая процедура 0.4.3.

## Требования

- Python 3.11+; используются только стандартная библиотека.
- Для обычной сборки Factorio, Steam и пользовательский профиль не нужны.
- Для целевой проверки и тяжёлой игровой приёмки нужен Factorio 2.1.24+ с
  Space Age. Путь задаётся переменной `FACTORIO_ROOT` или флагом `--factorio`.
- `.gitignore` исключает `.runtime/`, `data/`, `__pycache__/` и `*.py[cod]`.

## Офлайн-проверки

```powershell
python -m unittest discover tests
python tools/build_043.py
```

`tests/test_tools.py` проверяет инструменты без Factorio: версию и каталоги
исходников, отсутствие ссылок на прежние выпуски, работающие ссылки в
документации, словари, параметры командной строки, понятные ошибки вместо
traceback и сборку. Сборка в тесте идёт во временной копии проекта и не
трогает рабочий `dist/`.

## Обязательная офлайн-сборка

```powershell
python tools/build_043.py
```

Скрипт выполняет:

1. Проверяет SHA-256 vendored AutoPrint Fixed 0.2.2 и MIT-лицензию.
2. Сверяет `router.lua`, `piper.lua`, `protos.lua`, `anatomy.lua`,
   `metrics.lua`, `miner.lua` с оригинальным ZIP; `solver.lua`, `layout.lua`,
   `verify.lua` — с эталоном 0.3.0; `jobs.lua` — с эталоном 0.4.1; остальные
   движки и `data.lua` — с эталоном 0.4.0. В `compact.lua` допускаются только
   документированные изменения экспорта и его ошибки.
3. Сверяет ключи и заполнители `locale/en/strings.cfg` и
   `locale/ru/strings.cfg`.
4. Собирает детерминированный установочный ZIP и проверяет CRC, один
   корневой каталог, `info.json` + версию, `control.lua`, отсутствие вложенных
   ZIP и мусора.
5. Сверяет все файлы мода с `dist/0.4.3/reference.json`.
6. Собирает компактный dev-ZIP без `.git`, `.runtime/`, `data/`, `archive/`,
    старых исходников и кешей Python; в нём есть исходник, vendor, инструменты,
    тесты, документация, эталоны 0.3.0–0.4.2 и установочные ZIP 0.4.2/0.4.3.
    ZIP 0.4.2 нужен для игрового сравнения; сборка сверяет его SHA-256 и
    проверяет, что игровые файлы вне области изменений побайтно совпадают.
7. Записывает `dist/0.4.3/manifest.json` с хешами обоих ZIP, файлов,
   доказательств и списком неизменённых/изменённых модулей.

Исторические чертежи, `archive/` и прежние распакованные сборки для сборки
не нужны.

Если исходник изменён осознанно, эталон пересоздаётся командой:

```powershell
python tools/build_043.py --refresh-reference
```

После этого dev-ZIP и `reference.json` нужно пересобрать и приложить к отчёту.

## Целевая проверка изменённых механизмов

Не входит в обычную сборку. Загружает **установочный ZIP** в одноразовые
профили `.runtime/supply-043-*` и `.runtime/stability-043`:

```powershell
python tools/supply_regression_043.py --package --gui
python tools/stability_check.py --package
```

`supply_regression_043.py` проверяет координаты и ресурс каждого порта после
экспорта и импорта, оживляет blueprint и подключает по две клетки лент или
труб. Он также воспроизводит смещения 0.4.2 и сравнивает производственные
сущности и маршруты. Отчёт — `dist/0.4.3/supply-regression-043.json`.
`--gui` дополнительно запускает оконную Factorio в отдельном профиле и
проверяет кнопку создания через её штатный обработчик и выдачу в курсор.
Отчёт — `dist/0.4.3/supply-gui-043.json`. Для этого запуска нужен рабочий
графический сеанс; `--gui-only` запускает только эту часть.
`stability_check.py` проверяет загрузку мода, малый классический чертёж,
общий предел 2000 машин в удалённых `build` и `job_start`, отмену компактного
задания с очисткой площадки и ошибку инициализации пошаговой сборки без
оставшегося задания. Отчёт — `dist/0.4.3/stability-check.json`.
Пользовательские сохранения не открываются и не изменяются.

Без `--package` тот же тест берёт исходник из `src/`. Для другой установки
Factorio:

```powershell
python tools/stability_check.py --package --factorio "$env:FACTORIO_ROOT"
python tools/supply_regression_043.py --factorio "$env:FACTORIO_ROOT"
```

## Тяжёлая игровая приёмка

Не повторялась и не входит в обычную сборку. Команды сохранены: создаются
одноразовые профили `.runtime/supply-*`, требуется Factorio + Space Age:

```powershell
python tools/supply_check.py
python tools/supply_check.py --case production --mode classic
python tools/supply_check.py --case chemical --mode compact
python tools/supply_check.py --original --case military
```

Без `--original` проверяется текущая версия 0.4.3; с `--original` — чистый
AutoPrint из `vendor/`. Флаг `--factorio` переопределяет установленный путь.
Тест выполняет 20 игровых минут прогрева и 10 минут измерения. Отчёты и
чертежи пишутся в `dist/0.4.3/`.

## Компактный архив разработки

`dist/aether-architect-autoprint_0.4.3-dev.zip` содержит `README_RU.md`,
`HISTORY_RU.md`, `.gitignore`, `src/aether-architect-autoprint_0.4.3/`,
`vendor/`, `tools/`, `tests/`, `docs/`, `dist/0.4.3/` и установочный ZIP.
Его можно распаковать в отдельный каталог и сразу выполнить
`python tools/build_043.py` и `python -m unittest discover tests`.
Кроме эталонного ZIP 0.4.2, исторические версии в dev-ZIP не входят.
Пользовательские сохранения и `.runtime/` также исключены.

## Правила Factorio для установочного ZIP

Установочный ZIP содержит ровно один корневой каталог
`aether-architect-autoprint_0.4.3/`. Внутри него лежат `info.json` и
`control.lua`; имя каталога совпадает с `name_version` из `info.json`,
`factorio_version` равен `2.1`, зависимости объявлены. В ZIP нет абсолютных
путей, `..`, обратных слэшей, вложенных ZIP, `__pycache__` и `.pyc`.

## Воспроизводимость

Одну и ту же проверку выполняет `tests/test_tools.py`: dev-ZIP распаковывается
во временный каталог, в нём повторяется `python tools/build_043.py`, и SHA-256
обоих архивов сравнивается с исходной сборкой. Первая сборка в тесте
сравнивается побайтно с выпущенным установочным ZIP. Абсолютные
пользовательские пути в распространяемые отчёты не записываются.
