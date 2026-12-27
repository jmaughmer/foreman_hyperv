#!/usr/bin/env python3
"""Guard the Bootdisk coordinator seam used by production and test doubles."""
from pathlib import Path
import sys


def main() -> int:
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path.cwd()
    production = root / "app/models/concerns/foreman_hyperv/bootdisk_tickets.rb"
    if not production.is_file():
        print("bootdisk seam check: SKIP (foreman_hyperv is not checked out)")
        return 0

    source = production.read_text(encoding="utf-8")
    if "bootdisk_ride.active?" not in source:
        print(f"bootdisk seam check: FAIL: {production} must call bootdisk_ride.active?")
        return 1

    stale = []
    for path in sorted((root / "test").rglob("*.rb")):
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            if ".stubs(:bootdisk_ticket)" in line:
                stale.append(f"{path.relative_to(root)}:{number}: {line.strip()}")

    if stale:
        print("bootdisk seam check: FAIL: stale bootdisk_ticket test doubles:")
        print("\n".join(stale))
        return 1

    print("bootdisk seam check: PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
