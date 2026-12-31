#!/bin/sh
set -eu
umask 077

# 使用脚本所在目录，不依赖仓库位置和当前目录。
base=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)
config="$HOME/.config/kunaui"
command -v magpie >/dev/null 2>&1 || { echo '请先安装 Magpie。' >&2; exit 1; }
mkdir -p "$config"
if [ ! -e "$config/magpie.json" ]; then
    (set -C; printf '{}\n' > "$config/magpie.json")
fi
exec magpie plugin add "$base/kunaui.agent.js"
