# Contributing

Open an [issue](https://github.com/apextalyn/aether-architect/issues) for a bug or feature request. For a planner bug, include the mod and Factorio versions, enabled mods, the surface, and the target products and rates. A small blueprint string or the report from **Settings → Save diagnostics** helps when it illustrates the problem. Review attachments before sharing. Send security reports [privately](SECURITY.md).

Keep pull requests focused and include the checks you ran. The Factorio mod lives in `src/aether-architect/`, the Python tooling in `tools/`, and the tests in `tests/`. Update both English and Russian locale strings when player-facing text changes.

## Build and test

From the repository root with Python 3.11 or later:

```sh
python tools/build.py
python -m unittest discover -s tests
```

The build writes the install ZIP, development ZIP, and checksum manifest under `dist/aether-architect/<version>/`. The offline suite builds in a temporary copy and runs without Factorio.

For in-game verification, use a separate Factorio profile and the Sandbox or the supplied harnesses. The [Russian build and testing guide](BUILD_RU.md) covers the harnesses, LuaLS, and release acceptance.
