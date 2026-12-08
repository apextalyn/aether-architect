# Aether Architect 0.4.7 — оформление и совместимость

## Идентичность и совместимость

Пользовательское имя — **Aether Architect**. Предоставленный PNG 1254×1254
хранится в `assets/aether-architect-logo.png` в исходном разрешении. Из него
получены миниатюра 144×144 и значки действия 64×64 и 32×32.

Установочный ZIP сохраняет ID `aether-architect-autoprint`. ID
`aether-architect` уже использовался ранними версиями с другой архитектурой
и собственным состоянием. Переход потребовал бы одновременно учитывать две
линии сохранений, имена зависимостей и прежний удалённый интерфейс. Хранилище
Factorio изолировано по модам. Выпуск 0.4.7 сохраняет идентичность 0.4.6.
[Структура модов Factorio](https://lua-api.factorio.com/latest/auxiliary/mod-structure.html) ·
[Хранилище состояния](https://lua-api.factorio.com/latest/auxiliary/storage.html).

## Названия и локализация

- Исправлены описание мода, активные README, уведомления, ошибки, подсказка
  отладки и имя создаваемого файла `aether-architect-debug.txt`. Заголовок
  планировщика и название действия используют Aether Architect.
- Исторические упоминания остались в MIT, UPSTREAM, разделе авторства,
  истории, комментариях к унаследованным алгоритмам и прежних выпусках.
- Совместимые имена включают ID мода и установочного ZIP, ID быстрого
  действия, удалённый интерфейс `aether-autoprint`, имена внутренних
  объектов и хранилища, раздел локализации `[autoprint]` и несовместимости
  с прежними модами. Space Age подключается по существующей зависимости.

## Проверки

В Factorio 2.1.24 с Space Age проверен установочный ZIP. В списке модов
отображаются название Aether Architect 0.4.7, новая миниатюра и описание
на выбранном языке. В тестовой
карте штатный значок открыл планировщик на английском и русском. Сообщения
проверки ввода использовали новое имя.

Одноразовый мир, созданный с установочным ZIP 0.4.6, загружен с ZIP 0.4.7.
Он прошёл 120 тиков стенда, и SHA-256 исходного файла сохранения совпал.
[Протокол обновления](https://github.com/apextalyn/aether-architect/blob/cfc98da08a4abb695318b465779dc0cfd331759d/docs/history/protocols/0.4.7/upgrade-046.json).

Стенд стабильности прошёл 31 проверку, включая пошаговый Classic, отмену
Compact, аварийный fallback и экспорт результата. Стенд геометрии проверил
четыре сценария с экспортом, импортом и размещением чертежей, дисплеями и
внешними портами. Оконный стенд добавляет тестовые вызовы в извлечённую копию
пакета и проверяет выдачу чертежей добычи, Classic, Compact и крупного
пошагового Classic через GUI.
[Стабильность](https://github.com/apextalyn/aether-architect/blob/cfc98da08a4abb695318b465779dc0cfd331759d/docs/history/protocols/0.4.7/stability-check.json) ·
[Геометрия](https://github.com/apextalyn/aether-architect/blob/cfc98da08a4abb695318b465779dc0cfd331759d/docs/history/protocols/0.4.7/supply-geometry.json) ·
[Оконный стенд](https://github.com/apextalyn/aether-architect/blob/cfc98da08a4abb695318b465779dc0cfd331759d/docs/history/protocols/0.4.7/supply-gui.json).

21 офлайн-тест проверил, в частности, побайтную пересборку обоих архивов из
распакованного dev-ZIP. LuaLS с определениями API Factorio 2.1.24 выдал
те же 74 диагностики, что и на 0.4.6.
[Сравнение LuaLS](https://github.com/apextalyn/aether-architect/blob/cfc98da08a4abb695318b465779dc0cfd331759d/docs/history/protocols/0.4.7/luals.json) ·
[Манифест и SHA-256](https://github.com/apextalyn/aether-architect/blob/cfc98da08a4abb695318b465779dc0cfd331759d/docs/history/protocols/0.4.7/manifest.json).


## Химическая наука

Чертежи экспортировались, повторно импортировались и строились на чистой
поверхности. После 20 игровых минут прогрева стенд считал выпуск в течение
10 минут для Classic 220 и 16 минут для остальных трёх сценариев.

| Цель, ед./мин | Classic, ед./мин | Compact, ед./мин |
|---:|---:|---:|
| 100 | [100](https://github.com/apextalyn/aether-architect/blob/cfc98da08a4abb695318b465779dc0cfd331759d/docs/history/protocols/0.4.7/0.4.7-chemical100-classic-16min-package.json) | [100](https://github.com/apextalyn/aether-architect/blob/cfc98da08a4abb695318b465779dc0cfd331759d/docs/history/protocols/0.4.7/0.4.7-chemical100-compact-16min-package.json) |
| 220 | [224](https://github.com/apextalyn/aether-architect/blob/cfc98da08a4abb695318b465779dc0cfd331759d/docs/history/protocols/0.4.7/0.4.7-chemical-capacity-classic-staged-package.json) | [224,875](https://github.com/apextalyn/aether-architect/blob/cfc98da08a4abb695318b465779dc0cfd331759d/docs/history/protocols/0.4.7/0.4.7-chemical-capacity-compact-16min-package.json) |

Во всех четырёх случаях площадь компоновки, число объектов,
выпуск и SHA-256 экспортированного чертежа совпали с тем же сценарием 0.4.6.
