<p align="center">
  <img src="src/aether-architect/thumbnail.png" width="100" alt="Логотип Aether Architect">
</p>

<h1 align="center">Aether Architect</h1>

<p align="center">
  <a href="README.md">English</a> · <strong>Русский</strong>
</p>

<p align="center">
  <em>От цели производства к чертежу фабрики.</em><br>
  Планируйте производство в Factorio и создавайте чертежи фабрик по целевому выпуску.
</p>

<p align="center">
  <a href="https://github.com/apextalyn/aether-architect/actions/workflows/offline.yml"><img src="https://github.com/apextalyn/aether-architect/actions/workflows/offline.yml/badge.svg?branch=main&amp;event=push" alt="Автопроверки ветки main"></a>
  <a href="https://github.com/apextalyn/aether-architect/releases/tag/v0.7.3"><img src="assets/release-badge.svg" alt="Выпуск v0.7.3"></a>
  <a href="#установка"><img src="assets/factorio-badge.svg" alt="Factorio 2.1"></a>
  <a href="LICENSE"><img src="assets/license-badge.svg" alt="Лицензия кода MIT"></a>
</p>

<p align="center">
  <a href="#установка">Установить</a> ·
  <a href="#использование">Как играть</a> ·
  <a href="#разработка">Разработка и API</a>
</p>

<p align="center">
  <img src="assets/screenshots/planner-ru.png" width="610" alt="План на 120 электронных схем в минуту. Открыты настройки, выбрана обычная разводка ресурсов">
  <br>
  <em>Планировщик в игре</em>
</p>

Планировщик использует открытые рецепты и отдаёт предпочтение машинам,
которые можно построить на текущей поверхности. Если для плана нужна машина,
которую пока нельзя изготовить, появится предупреждение.
В режиме **Обычная** строится стандартная схема. В режиме **Компактная**
планировщик сравнивает проверенные варианты и возвращается к обычной схеме,
если ни один не даёт заметного выигрыша.
Планировщик доступен на русском и английском.

## Установка

Требуется **Factorio 2.1**. Space Age необязателен.

- **В игре:** Откройте меню **Моды**, найдите **Aether Architect** в списке
  доступных модов и установите его. См. [Factorio Mod Portal](https://mods.factorio.com/mod/aether-architect).
- **Вручную:** Скачайте [ZIP мода v0.7.3](https://github.com/apextalyn/aether-architect/releases/download/v0.7.3/aether-architect_0.7.3.zip),
  поместите его в папку модов Factorio без распаковки и включите мод.

Перед обновлением до v0.7.3 завершите или отмените текущие задания. Обновление
отменяет незавершённые задания и не перезапускает их. Цели, совместимые настройки,
а также готовые чертежи и книги, ожидающие выдачи, сохраняются.

[Заметки к v0.7.3 (англ.)](docs/releases/0.7.3.md) ·
[Руководство для v0.7.3](https://github.com/apextalyn/aether-architect/blob/v0.7.3/src/aether-architect/README_RU.md) ·
[История версий мода (англ.)](src/aether-architect/changelog.txt)

Для удалённых сборок в v0.7.3 используйте отдельную временную поверхность
`stamp_surface`. Пустого участка на игровой поверхности недостаточно.
Подробнее в [руководстве по API](src/aether-architect/README_RU.md#удалённые-сборки).

## Использование

1. Откройте **Планировщик Aether Architect** на панели быстрых действий.
   Добавьте продукт и укажите целевой выпуск.
2. В разделе **Настройки** выберите конвейеры, манипуляторы или число сегментов.
   Нажмите **Рассчитать**, чтобы просмотреть план. Если изменили эти параметры,
   рассчитайте план снова.
3. Выберите **Обычная** или **Компактная** и нажмите **Создать чертёж**.
   Разместите его, подайте питание, подключите отмеченные входы и не перекрывайте выходы.

Для нескольких буровых полей или плана с добычей и производством нажмите
**Рассчитать**, затем **Создать книгу чертежей**. Разместите схемы отдельно и
подключите отмеченные входы фабрики вручную. Планировщик создаёт буровые поля
за несколько тиков. При экспорте большого чертежа игра по-прежнему может
ненадолго приостановиться.

В [руководстве для игроков в ветке `main`](src/aether-architect/README_RU.md)
найдёте советы по размещению, смещённым меткам и сегментам. Режимы и ограничения
разобраны в [руководстве по разводке ресурсов](docs/MATERIAL_ROUTING_RU.md).

### Пример фабрики

<p align="center">
  <img src="assets/screenshots/factory-ru.png" width="520" alt="Фабрика в режиме «Обычная» с отмеченными входами и выходом">
  <br>
  <em>Фабрика в песочнице Factorio с целевым выпуском 120 электронных схем в минуту (режим «Обычная»)</em>
</p>

## Разработка

- [Как участвовать в разработке](docs/CONTRIBUTING_RU.md) · [Сборка и проверки](docs/BUILD_RU.md)
- [API удалённых сборок](src/aether-architect/README_RU.md#удалённые-сборки)
- [Сообщить об ошибке](https://github.com/apextalyn/aether-architect/issues) · [Сообщить об уязвимости](docs/SECURITY_RU.md)

## Лицензия

Aether Architect распространяется по [лицензии MIT](LICENSE).

Проект поддерживает [apextalyn](https://github.com/apextalyn). В его основе
[AutoPrint](https://mods.factorio.com/mod/autoprint) (edm) и
[AutoPrint Fixed](https://mods.factorio.com/mod/autoprint-fixed) (AikoKiss).
На скриншотах показаны игровые материалы Factorio от Wube Software.
