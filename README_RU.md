# Aether Architect 0.4.9

![Логотип Aether Architect](assets/AA-logo.png)

Планировщик чертежей для Factorio 2.1. Space Age поддерживается и подключается
при наличии. Укажите продукцию и целевой выпуск,
выберите оборудование и соберите фабрику в обычном режиме или в режиме
«Компактно и аккуратно». Внешние входы помечаются дисплеями. Интерфейс
доступен на русском и английском.

- [Руководство по планировщику](src/aether-architect-autoprint_0.4.9/README_AETHER_RU.md)
- [Сборка и проверки](docs/BUILD_RU.md)
- [Отчёт о выпуске](docs/REPORT_0.4.9_RU.md)
- [История версий](HISTORY_RU.md)

Соберите установочный ZIP по команде ниже и поместите
`dist/aether-architect-autoprint_0.4.9.zip` в каталог локальных модов Factorio
без распаковки. При обновлении замените пакет 0.4.8 новым ZIP с его
исходным именем.
В списке модов он отображается как **Aether Architect**.

Сборка создаёт самостоятельный архив разработки `dist/aether-architect_0.4.9-dev.zip`
и манифест SHA-256 `dist/0.4.9/manifest.json`.
Для офлайн-сборки из корня проекта или из dev-ZIP нужен Python 3.11+.

```powershell
python tools/build_049.py
python -m unittest discover -s tests
```

## Лицензия и происхождение

Aether Architect продолжает работу edm (AutoPrint) и AikoKiss (AutoPrint
Fixed) под лицензией MIT. Исходный пакет и уведомления описаны в
[сведениях о происхождении](vendor/README_RU.md).
