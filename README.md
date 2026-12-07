# Aether Architect

![Логотип Aether Architect](assets/AA-logo.png)

Чертежи фабрик и добычи по целевому выпуску для Factorio 2.1.
Интерфейс на русском и английском. Space Age поддерживается при наличии.

## Установка

Поместите `aether-architect_<версия>.zip` в папку модов Factorio без распаковки.
Включите **Aether Architect** и откройте планировщик на панели быстрых действий.

[Руководство](src/aether-architect/README_RU.md) ·
[English guide](src/aether-architect/README.md)

## Разработка

Python 3.11+:

```powershell
python tools/build.py
python -m unittest discover -s tests
```

Пакеты и протоколы находятся в `dist/aether-architect/<версия>/`.

[Сборка и проверки](docs/BUILD_RU.md) ·
[История](HISTORY_RU.md) ·
[Лицензия MIT](src/aether-architect/LICENSE) ·
[Происхождение](vendor/README_RU.md)
