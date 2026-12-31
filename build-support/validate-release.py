#!/usr/bin/env python3
"""Validate files that can be attached to a Kunaui release."""
from __future__ import annotations

import argparse
import configparser
import io
import re
import subprocess
import sys
import tarfile
from pathlib import Path

REQUIRED_PLUGIN_FILES = ("kunaui.agent.js", "install.sh", "install.ps1")
REQUIRED_SOURCE_FILES = (
    "README.md",
    "README.en.md",
    "site/assets/workspace.webp",
    "LICENSE.txt",
    "build.zig",
    "build.zig.zon",
    "plugins/kunaui.agent.js",
    "plugins/install.sh",
    "plugins/install.ps1",
    "src/icons/kunaui.desktop",
    "src/icons/kunaui.svg",
    "src/icons/kunaui.png",
    "kuna/LICENSE",
    "kuna/NOTICE",
)
FORBIDDEN_NAME = re.compile(
    r"(?:^|/)(?:\.env(?:\.[^/]*)?$|[^/]*\.kdb(?:\.bak)?$|magpie\.json$|"
    r"id_(?:rsa|ecdsa|ed25519)(?:\.[^/]*)?$|"
    r"[^/]*(?:api[_-]?key|private[_-]?key|secret|token)[^/]*\.(?:json|txt|env|key|pem|ya?ml)$)",
    re.I,
)


def fail(message: str) -> None:
    raise ValueError(message)


def check_plugins(root: Path) -> None:
    plugin_dir = root / "plugins"
    for name in REQUIRED_PLUGIN_FILES:
        path = plugin_dir / name
        if not path.is_file():
            fail(f"缺少插件文件: {path}")
    subprocess.run(["sh", "-n", str(plugin_dir / "install.sh")], check=True)
    try:
        subprocess.run(["node", "--check", str(plugin_dir / "kunaui.agent.js")], check=True)
    except FileNotFoundError:
        fail("需要 Node.js 检查 kunaui.agent.js")
    if "Get-Command magpie" not in (plugin_dir / "install.ps1").read_text(encoding="utf-8"):
        fail("install.ps1 未检查 Magpie 命令")


def check_icons(root: Path) -> None:
    try:
        from PIL import Image
    except ImportError as exc:
        raise ValueError("需要 Pillow 检查图标尺寸") from exc
    with Image.open(root / "src/icons/kunaui.png") as image:
        if image.size != (256, 256):
            fail(f"kunaui.png 尺寸异常: {image.size}")
    with Image.open(root / "src/icons/kunaui.ico") as image:
        if not any(size == (256, 256) for size in image.info.get("sizes", ())):
            fail("kunaui.ico 缺少 256x256 图层")
    svg = (root / "src/icons/kunaui.svg").read_text(encoding="utf-8")
    if 'viewBox="0 0 256 256"' not in svg:
        fail("kunaui.svg 缺少 256x256 viewBox")


def check_desktop(root: Path) -> None:
    parser = configparser.ConfigParser(interpolation=None, strict=False)
    parser.optionxform = str
    parser.read(root / "src/icons/kunaui.desktop", encoding="utf-8")
    if "Desktop Entry" not in parser:
        fail("缺少 Desktop Entry")
    entry = parser["Desktop Entry"]
    expected = {
        "Type": "Application",
        "Name": "Kunaui",
        "Exec": "kunaui %f",
        "Icon": "kunaui",
        "Terminal": "false",
    }
    for key, value in expected.items():
        if entry.get(key) != value:
            fail(f"桌面元数据 {key} 异常")
    if "Development;" not in entry.get("Categories", ""):
        fail("桌面元数据缺少 Development 分类")


def check_tree(root: Path) -> None:
    for relative in REQUIRED_SOURCE_FILES:
        if not (root / relative).is_file():
            fail(f"源码包缺少文件: {relative}")
    generated = {".git", ".zig-cache", "zig-out", "target"}
    for path in root.rglob("*"):
        relative = path.relative_to(root)
        if any(part in generated for part in relative.parts):
            continue
        if path.is_file() and FORBIDDEN_NAME.search(relative.as_posix()):
            fail(f"源码包包含禁止文件: {relative}")
    check_plugins(root)
    check_icons(root)
    check_desktop(root)


def check_archive(path: Path) -> None:
    with tarfile.open(path, "r:*") as archive:
        names = [member.name.rstrip("/") for member in archive.getmembers()]
        files = {name for name, member in zip(names, archive.getmembers()) if member.isfile()}
        for relative in REQUIRED_SOURCE_FILES:
            if not any(name.endswith("/" + relative) or name == relative for name in files):
                fail(f"源码归档缺少文件: {relative}")
        for name in files:
            if FORBIDDEN_NAME.search(name):
                fail(f"源码归档包含禁止文件: {name}")


def check_install(prefix: Path) -> None:
    required = (
        "bin/kunaui",
        "share/applications/kunaui.desktop",
        "share/icons/hicolor/256x256/apps/kunaui.png",
        "share/icons/hicolor/scalable/apps/kunaui.svg",
        "share/kunaui/licenses/LICENSE.txt",
        "share/kunaui/licenses/kuna-LICENSE",
        "share/kunaui/licenses/kuna-NOTICE",
    ) + tuple(f"share/kunaui/plugins/{name}" for name in REQUIRED_PLUGIN_FILES)
    for relative in required:
        path = prefix / relative
        if not path.is_file():
            fail(f"安装包缺少文件: {relative}")
    if not (prefix / "bin/kunaui").stat().st_mode & 0o111:
        fail("安装包中的 kunaui 不可执行")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("root", type=Path)
    parser.add_argument("--archive", type=Path)
    parser.add_argument("--prefix", type=Path)
    args = parser.parse_args()
    check_tree(args.root.resolve())
    if args.archive:
        check_archive(args.archive.resolve())
    if args.prefix:
        check_install(args.prefix.resolve())
    print("release validation passed")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, subprocess.CalledProcessError, ValueError) as exc:
        print(f"release validation failed: {exc}", file=sys.stderr)
        raise SystemExit(1)
