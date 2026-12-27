"""Check the compiler itself. The moon CLI uses a separate version scheme."""

import re
import subprocess


def supported(output):
    # moonc -v prints e.g. v1.0.0-rc3+59b6157b9 (2026-12-22).
    match = re.fullmatch(
        r"v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?"
        r"(?:\+[0-9A-Za-z.-]+)?(?: \(\d{4}-\d{2}-\d{2}\))?", output.strip()
    )
    if not match:
        return False
    version = tuple(map(int, match.groups()[:3]))
    if version != (1, 0, 0):
        return version > (1, 0, 0)
    suffix = match.group(4)
    if suffix is None:
        return True
    rc = re.fullmatch(r"rc\.?(\d+)", suffix)
    return rc is not None and int(rc.group(1)) >= 3


if __name__ == "__main__":
    version = subprocess.check_output(["moonc", "-v"], text=True).strip()
    print("moonc", version)
    if not supported(version):
        raise SystemExit("Requires moonc >= 1.0.0-rc3")
