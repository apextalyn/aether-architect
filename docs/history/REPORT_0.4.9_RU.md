# Aether Architect 0.4.9 — графика и сборка

## Графика

| Утверждённый файл | Ресурс мода | Отображение в Factorio |
| --- | --- | --- |
| `assets/AA-logo.png` · 144×144 | `thumbnail.png` | Синяя миниатюра с белым чертежом в карточке мода. |
| `assets/AA-shortcut.png` · 64×64 | `graphics/shortcut.png` | Монохромный значок планировщика на панели быстрых действий. Кнопка открывает GUI. |
| `assets/AA-shortcut-small.png` · 32×32 | `graphics/shortcut-small.png` | Компактный монохромный значок рядом с названием планировщика в списке быстрых действий. |

Все три PNG скопированы побайтно. Проверены реальные размеры, прозрачные
и непрозрачные пиксели и совпадение SHA-256 с файлами из `assets/`.
В `data.lua` размеры `icon_size = 64` и `small_icon_size = 32`
соответствуют файлам.
[Поля `ShortcutPrototype`](https://lua-api.factorio.com/latest/prototypes/ShortcutPrototype.html#small_icon_size).

**Размытость малого значка сохраняется при уменьшении интерфейса.**
В оконной песочнице тонкие линии мягче при автоматических 75% и лучше
читаются при 100%. Эксперимент с `small_icons` и `scale = 0.5` при 75%
дал те же пиксели в области значка (0 отличий из 380). В выпуске
сохранены утверждённая композиция и PNG 32×32.
[Протокол графики](https://github.com/apextalyn/aether-architect/blob/cfc98da08a4abb695318b465779dc0cfd331759d/docs/history/protocols/0.4.9/artwork-acceptance.json).

## Сборка и проверки

- `tools/build_049.py` сверяет MIT-лицензию, SHA-256 оригинала AutoPrint Fixed,
  эталонный ZIP 0.4.8 и хеши всех файлов вне области выпуска.
  `--refresh-reference` обновляет эталон 0.4.9 после этих проверок.
  Dev-ZIP содержит три утверждённых PNG и эталон 0.4.8 как входы сборки.
- Все 23 существующих офлайн-теста прошли. Проверены CRC, состав и SHA-256
  обоих ZIP, повторная сборка и побайтная пересборка из распакованного
  dev-ZIP. Для сборки нужен Python 3.11+ со стандартной библиотекой.
  Записи ZIP хранятся без сжатия, поэтому zlib не влияет на результат.
- LuaLS с API 2.1.24 выдал те же 72 диагностики, что и для 0.4.8.
  Сверены сообщения, коды, файлы и позиции.
  [Протокол LuaLS](https://github.com/apextalyn/aether-architect/blob/cfc98da08a4abb695318b465779dc0cfd331759d/docs/history/protocols/0.4.9/luals-acceptance.json).
- Factorio 2.1.24 с Space Age загрузила установочный ZIP. Прошла
  31 целевая проверка стабильности. В Sandbox стенд использовал временную
  распаковку того же ZIP с диагностической обвязкой. Проверены русские и
  английские подписи, единицы, подсказки, сообщения и выдача четырёх
  чертежей через штатный обработчик GUI. После декодирования строк между
  языками различались только `label` и `description`.
  [Стабильность](https://github.com/apextalyn/aether-architect/blob/cfc98da08a4abb695318b465779dc0cfd331759d/docs/history/protocols/0.4.9/stability-acceptance.json) ·
  [Русский GUI](https://github.com/apextalyn/aether-architect/blob/cfc98da08a4abb695318b465779dc0cfd331759d/docs/history/protocols/0.4.9/gui-ru-acceptance.json) ·
  [Английский GUI](https://github.com/apextalyn/aether-architect/blob/cfc98da08a4abb695318b465779dc0cfd331759d/docs/history/protocols/0.4.9/gui-en-acceptance.json).
- Четыре контрольных чертежа созданы, экспортированы и повторно
  импортированы из итогового ZIP. Строки экспорта для `chemical-classic`,
  `chemical-compact`, `items-classic` и `fixture` побайтно совпали с эталонами
  0.4.8, включая метаданные, сущности, связи и теги.
  [Протокол чертежей](https://github.com/apextalyn/aether-architect/blob/cfc98da08a4abb695318b465779dc0cfd331759d/docs/history/protocols/0.4.9/blueprints-acceptance.json).

## Изменённые файлы

- В новом каталоге `src/aether-architect-autoprint_0.4.9/` от 0.4.8
  отличаются `info.json`, `changelog.txt`, `README_AETHER_RU.md`,
  `thumbnail.png`, `graphics/shortcut.png` и `graphics/shortcut-small.png`.
  Игровой Lua-код, словари, MIT-уведомления и внутренний ID сохранены.
- Сборка и тесты: `tools/build_049.py`, `tools/build_044.py`,
  `tools/build_048.py`, `tools/common.py`, `tests/test_tools.py`,
  `.gitignore`. Установочный ZIP 0.4.8 теперь включается в будущий снимок
  как проверяемый вход сборки. Исторические упаковщики сохраняют свои
  версии и прежний режим сжатия.
- Документация: `README_RU.md`, `HISTORY_RU.md`, `AGENTS.md`,
  `docs/BUILD_RU.md`, `docs/PROJECT_DIRECTION.md`, `tests/README_RU.md`
  и этот отчёт. README направляет к команде сборки установочного ZIP.
- Результаты: два новых ZIP в `dist/`, эталон, манифест SHA-256 и протоколы
  в `dist/0.4.9/`. Архивы, эталоны и протоколы 0.4.7–0.4.8 сохранены
  побайтно.

## Готовность к GitHub

Проект готов к подготовке чистого снимка для будущего приватного
репозитория. Входы сборки включаются в снимок, текущие ZIP создаются локально.
Старая Git-история содержит игровые данные и требует отдельного решения
перед переносом. Репозиторий и публикация в этот выпуск не входят.

Многочасовые замеры выпуска не повторялись. Визуальная проверка охватила
Windows и масштабы интерфейса 75% и 100%.
