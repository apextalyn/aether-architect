# Aether Architect

![Логотип Aether Architect](assets/AA-logo.png)

Планировщик производственных и добывающих чертежей для Factorio 2.1.
Задайте целевой выпуск, выберите оборудование и создайте фабрику в обычной
или компактной компоновке. Входы и выходы отмечены на чертеже.
Space Age поддерживается при наличии. Интерфейс на русском и английском.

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
