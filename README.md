# Aether Architect 0.4.9

Планировщик чертежей для Factorio 2.1 с поддержкой Space Age.

Для офлайн-сборки и проверок из корня репозитория нужен Python 3.11+.

```powershell
python tools/build_049.py
python -m unittest discover -s tests
```

Сборка создаёт в `dist/` установочный ZIP, самостоятельный dev-ZIP и
манифест SHA-256. Исторические команды сборки рассчитаны на соответствующие
архивы разработки.

[Руководство и установка](README_RU.md) · [Сборка и проверки](docs/BUILD_RU.md) ·
[Отчёт 0.4.9](docs/REPORT_0.4.9_RU.md) · [Лицензия и происхождение](vendor/README_RU.md)
