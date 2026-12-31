#!/usr/bin/env python3
"""Guard the Bootdisk coordinator seam used by production and test doubles."""
from pathlib import Path
import re
import sys

PRODUCTION = "app/models/foreman_hyperv/bootdisk_provisioning.rb"
# A stub of a method that no longer exists passes silently, so name the retired ones here.
RETIRED = re.compile(
    r"\(:(bootdisk_ticket|live_bootdisk_ticket|abandon_bootdisk_ride!?|write_bootdisk_alias"
    r"|scvmm_finish_read_ready)\)"
)


def main() -> int:
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path.cwd()
    production = root / PRODUCTION
    if not production.is_file():
        print(f"bootdisk seam check: FAIL: {production} is missing")
        return 1

    source = production.read_text(encoding="utf-8")
    if "bootdisk_ride.active?" not in source:
        print(f"bootdisk seam check: FAIL: {production} must call bootdisk_ride.active?")
        return 1

    stale = []
    for path in sorted((root / "test").rglob("*.rb")):
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            if RETIRED.search(line):
                stale.append(f"{path.relative_to(root)}:{number}: {line.strip()}")

    if stale:
        print("bootdisk seam check: FAIL: stale test doubles of retired methods:")
        print("\n".join(stale))
        return 1

    print("bootdisk seam check: PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
