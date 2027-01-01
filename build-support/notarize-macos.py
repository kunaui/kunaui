#!/usr/bin/env python3
"""签名并可选公证一个 Kunaui.app。公证只在显式传入 --notarize 时执行。"""

from __future__ import annotations

import argparse
from pathlib import Path
import shutil
import subprocess
import tempfile


def run(*args: str) -> None:
    subprocess.run(args, check=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help="Kunaui.app directory")
    parser.add_argument("--identity", required=True, help="Developer ID Application identity")
    parser.add_argument("--notarize", action="store_true", help="submit to asc and staple the ticket")
    args = parser.parse_args()
    app = args.app.resolve()
    if app.suffix != ".app" or not app.is_dir():
        parser.error(f"expected a .app directory, got {app}")
    run("codesign", "--force", "--deep", "--options", "runtime", "--timestamp", "--sign", args.identity, str(app))
    run("codesign", "--verify", "--strict", "--deep", "--all-architectures", str(app))
    if not args.notarize:
        print(f"signed {app}")
        return
    if shutil.which("asc") is None:
        raise SystemExit("asc is required for --notarize and must already be authenticated")
    if shutil.which("xcrun") is None:
        raise SystemExit("xcrun is required for --notarize")
    with tempfile.TemporaryDirectory() as temporary:
        archive = Path(temporary) / f"{app.stem}.zip"
        run("ditto", "-c", "-k", "--keepParent", str(app), str(archive))
        run("asc", "notarization", "submit", "--file", str(archive), "--wait")
    run("xcrun", "stapler", "staple", str(app))
    run("xcrun", "stapler", "validate", str(app))
    print(f"notarized and stapled {app}")


if __name__ == "__main__":
    main()
