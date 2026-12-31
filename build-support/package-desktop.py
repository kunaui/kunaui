"""将当前平台的安装文件打包到 Actions 上传目录。"""

import os
from pathlib import Path
import shutil
import subprocess
import sys


def add_licenses(licenses: Path) -> None:
    packages = Path("zig-pkg")
    (nanoui,) = packages.glob("nanoui-*")
    dest = licenses / "nanoui"
    dest.mkdir()
    for name in ("LICENSE", "THIRD_PARTY_NOTICES.md"):
        shutil.copyfile(nanoui / name, dest / name)
    shutil.copytree(nanoui / "third_party/licenses", dest / "third_party/licenses")
    if sys.platform != "darwin":
        (http,) = packages.glob("http_zig-*")
        shutil.copyfile(http / "LICENSE", licenses / "http_zig-LICENSE")


def package(prefix: Path, name: str) -> None:
    output = Path(os.environ["RUNNER_TEMP"]) / "kunaui-download"
    output.mkdir()
    if sys.platform == "win32":
        # 只取应用和资源，排除调试符号。
        (output / "bin").mkdir()
        shutil.copyfile(prefix / "bin/kunaui.exe", output / "bin/kunaui.exe")
        for folder in ("licenses", "plugins"):
            relative = Path("share/kunaui") / folder
            shutil.copytree(prefix / relative, output / relative)
        licenses = output / "share/kunaui/licenses"
        add_licenses(licenses)
        arch = name.removeprefix("kunaui-windows-")
        if arch not in ("x64", "arm64"):
            raise ValueError(f"无法从 Windows 构建产物名称确定架构：{name}")
        share = Path(os.environ["VCPKG_ROOT"]) / "installed" / f"{arch}-windows-static-md" / "share"
        for port in ("curl", "sqlite3", "zlib"):
            shutil.copyfile(share / port / "copyright", licenses / f"{port}-copyright")
        return

    if sys.platform == "darwin":
        bundle = prefix / "Kunaui.app"
        add_licenses(bundle / "Contents/Resources/licenses")
        # 合并并加入许可证后再签名，逐一验证两个架构。
        subprocess.run(["codesign", "--force", "--sign", "-", bundle], check=True)
        subprocess.run(["codesign", "--verify", "--strict", "--all-architectures", bundle], check=True)
        files = [bundle.name]
    else:
        add_licenses(prefix / "share/kunaui/licenses")
        files = ["bin/kunaui", "share/kunaui", "share/applications", "share/icons"]

    # GitHub 的 ZIP 不保留可执行权限。
    archive = output / f"{name}.tar.gz"
    subprocess.run(["tar", "-czf", archive, "-C", prefix, *files], check=True,
                   env={**os.environ, "COPYFILE_DISABLE": "1"})


if __name__ == "__main__":
    package(Path(sys.argv[1]), sys.argv[2])
