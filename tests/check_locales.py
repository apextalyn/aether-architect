"""Check that English and Russian locale files have the same keys and placeholders."""
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))

from common import check_locales, run  # noqa: E402


def main():
    counts = check_locales()
    print("locales: ok", counts["en_keys"], "keys")


if __name__ == "__main__":
    run(main)
