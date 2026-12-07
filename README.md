# Aether Architect

![Логотип Aether Architect](assets/AA-logo.png)

Планировщик производственных и добывающих чертежей для Factorio 2.1.
Задайте целевой выпуск, выберите оборудование и постройте фабрику в обычной
или компактной компоновке. Чертёж отмечает точки внешнего снабжения и
выходы. Поддерживаются русский и английский интерфейсы и Space Age.

## Установка

Поместите `aether-architect_0.5.0.zip` в папку модов Factorio без распаковки.
Включите **Aether Architect** в списке модов. В игре откройте
**Планировщик Aether Architect** на панели быстрых действий.

Внутренний ID мода — `aether-architect`. Для установки используйте чистый
профиль или отключите прежнюю допубличную сборку. Планировщик создаёт
собственные настройки для нового ID.

[Руководство планировщика](src/aether-architect/README_RU.md) ·
[English guide](src/aether-architect/README.md)

## Разработка

Нужен Python 3.11+. Из корня проекта:

```powershell
python tools/build.py
python -m unittest discover -s tests
```

Версия берётся из `src/aether-architect/info.json`. Установочный пакет, архив
разработки и манифест появляются в `dist/aether-architect/<версия>/`.

[Сборка и игровые проверки](docs/BUILD_RU.md) ·
[История проекта](HISTORY_RU.md) ·
[Лицензия MIT](src/aether-architect/LICENSE) ·
[Происхождение](vendor/README_RU.md)
