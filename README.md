# Kunaui

**简体中文** · [English](README.en.md)

[官网](https://kunaui.comi.ren/) · [GitHub 仓库](https://github.com/kunaui/kunaui) · [下载预编译版本](#下载预编译版本) · [从源码构建](#从源码构建) · [第一次分析](#第一次分析) · [常用快捷键](#常用快捷键) · [常见问题](#常见问题)

Kunaui 是一款桌面二进制分析工具。打开 ELF、PE 或 Mach-O 文件，选中一条指令，就能对照它的伪代码、控制流和原始字节。你可以给函数改名、写注释，把分析进度保存成 `.kdb`，下次从原来的位置继续。

反汇编、反编译和交叉引用分析都在本机完成。无需账号，也可以不配置 AI。

![Kunaui 打开内置示例，左侧选中 near_leaf，右侧并排显示反汇编和伪代码，下方显示原始字节](site/assets/workspace.webp)

## 安装

### 下载预编译版本

1. 登录 GitHub。下载指定版本时，在 [Release validation](https://github.com/kunaui/kunaui/actions/workflows/release-validation.yml) 中选择对应 `v*` 标签下成功的构建。下载最新开发版时，选择 [Desktop](https://github.com/kunaui/kunaui/actions?query=workflow%3ADesktop+branch%3Amain) 中 `main` 分支上最近一次成功的可信构建。
2. 在运行摘要底部的 **Artifacts** 中下载与你的系统和处理器匹配的 ZIP。使用预编译包无需安装 Zig 或 Rust。
3. 解压 ZIP。Linux 和 macOS 还要解开其中的 `.tar.gz`，以保留执行权限。按下表启动，再试试[内置示例](#第一次分析)。

| 系统 | Artifact 名称 | 解压后启动 |
| --- | --- | --- |
| Linux x86-64 | `kunaui-linux-x64` | `./bin/kunaui` |
| Linux ARM64 | `kunaui-linux-arm64` | `./bin/kunaui` |
| macOS Intel 和 Apple Silicon | `kunaui-macos-universal` | `Kunaui.app` |
| Windows x64 | `kunaui-windows-x64` | `bin\kunaui.exe` |
| Windows ARM64 | `kunaui-windows-arm64` | `bin\kunaui.exe` |

Linux 包在 Ubuntu 24.04 上构建，需要兼容的系统库、GTK、libcurl 和 SQLite。macOS 通用包支持 macOS 13 及以上版本。CI 在 Intel macOS runner 上运行原生测试，再交叉构建 Apple Silicon slice 并合并 Universal 2。普通构建仅使用临时签名，未经 Developer ID 签名或公证，系统可能会阻止打开。拥有 Apple 证书和已认证 `asc` 后，可在 macOS 上运行 `python3 build-support/notarize-macos.py Kunaui.app --identity "Developer ID Application: ..." --notarize` 完成签名、公证和 stapling。Windows 需要与所选包架构一致的 Visual C++ 运行库。

这些是持续集成构建。若尚无成功构建或下载已过期，可以选择其他成功记录或[从源码构建](#从源码构建)。

### 各平台功能支持

| 功能 | Linux | macOS | Windows |
| --- | --- | --- | --- |
| LLDB 调试 | 支持 | 支持 | 支持 |
| MCP 连接已打开的窗口（`--mcp-connect`） | 支持 | 支持 | 支持 |
| MCP 独立打开文件（`--mcp`） | 支持 | 支持 | 支持 |
| 任务中心显示进程常驻内存 | RSS | RSS | 工作集（Working Set） |
| ARM64 汇编编辑 | 需要 `llvm-mc` | 需要 `llvm-mc` | 需要 `llvm-mc` |

### Arch Linux 和 Arch Linux ARM

请先确认 [pacman 分支](https://github.com/kunaui/kunaui/tree/pacman) 已发布你的架构（`x86_64` 或 `aarch64`）。若尚未发布，可[从源码构建](#从源码构建)。

```sh
curl -fL https://raw.githubusercontent.com/kunaui/kunaui/pacman/install.sh -o kunaui-install.sh
less kunaui-install.sh
bash kunaui-install.sh --fingerprint
sudo bash kunaui-install.sh
```

首次安装前，请通过独立渠道向维护者核对指纹。脚本验证数据库签名，确认后会在系统范围信任该密钥，将 `[kunaui]` 写入 `/etc/pacman.conf`，并执行 `pacman -Syu --needed kunaui/kunaui`，同时升级系统。以后用 `sudo pacman -Syu` 更新。`sudo bash kunaui-install.sh --remove` 移除软件源及专用密钥，保留已安装的程序。

### 从源码构建

准备 **Zig 0.17.1**、**Rust 1.90 或更新版本**、Cargo 和 Git。首次构建需要联网下载依赖。仓库已包含 Kuna 引擎和处理器规格，无需单独安装 Kuna 或 `nui`。

```sh
git clone https://github.com/kunaui/kunaui.git
cd kunaui
```

如果下载了源码压缩包，解压后进入包含 `build.zig` 的目录。按你的系统展开下面的步骤。

<details open>
<summary><strong>Linux</strong></summary>

需要 C 工具链、`sh`、`find`、`pkg-config`、libcurl 和 SQLite 3.37 以上的开发包，以及 GTK 3 或 GTK 4。以 Ubuntu 为例，安装系统依赖后启动应用。

```sh
sudo apt update
sudo apt install build-essential pkg-config libcurl4-openssl-dev libsqlite3-dev libgtk-3-dev fonts-noto-cjk
zig build
./zig-out/bin/kunaui
```

要添加到应用菜单，运行 `zig build --prefix "$HOME/.local"`。将 `~/.local/bin` 加入 `PATH` 后，也可以在终端用 `kunaui` 打开文件。

</details>

<details>
<summary><strong>macOS 13 及以上</strong></summary>

安装 Xcode Command Line Tools，构建时会使用系统 SDK 中的 curl 和 SQLite。

```sh
zig build
open zig-out/Kunaui.app
```

本地构建的应用未经签名或公证。命令行入口为 `./zig-out/bin/kunaui`。

</details>

<details>
<summary><strong>Windows</strong></summary>

安装 Visual Studio C++ Build Tools、Windows SDK、MSVC 版 Rust 和 vcpkg。将 `VCPKG_ROOT` 指向 vcpkg 目录。以下命令适用于 x64，在 PowerShell 中执行。ARM64 设备请把两处 `x64` 改为 `arm64`。

```powershell
& "$env:VCPKG_ROOT\vcpkg.exe" install curl:x64-windows-static-md sqlite3:x64-windows-static-md
zig build
.\zig-out\bin\kunaui.exe
```

运行时需要对应架构的 Visual C++ 运行库。自定义依赖目录可通过 `-Dwindows-deps=绝对路径` 指向 vcpkg 已安装的三元组目录。

运行完整测试（`zig build test`）时，请确保能从 `PATH` 找到 `llvm-mc`。如果 Windows 拒绝创建符号链接，测试会跳过符号链接保护用例，其余 ARM64 补丁导出测试仍会运行。

</details>

## 第一次分析

先试试截图里的函数。你只需要回答两个问题，**它改了什么，又用什么判断返回值？**

1. 在首页点「载入示例」。Kunaui 会打开自带的 `fields_x86_64.so` 并自动分析。要用自己的文件，直接拖进窗口或按 `Ctrl+O`。
2. 按 `G`，输入 `near_leaf` 并回车。也可以在左侧函数列表中点它。
3. 按 `F5` 查看伪代码，再按 `Ctrl+\` 打开联动分屏。点击反汇编里的 `ADD` 和 `CMP`，观察右侧高亮的表达式。
4. 对照[示例的 C 源码](kuna/tests/fixtures/field-offset-pointers/fields.c#L8-L12)。`ADD` 把参数 `v` 加到 `window`，`CMP` 比较的却是另一个字段 `id` 和 `v`。伪代码里即使只显示偏移，也能从这两条指令区分读写位置。
5. 选中 `CMP`，按 `;` 写下「比较 id 与 v」，再按 `Ctrl+Shift+S` 把项目另存为 `fields.kdb`。重新打开这个文件，就能继续查看标注。

## 常用快捷键

默认快捷键沿用 IDA 的操作习惯。按 `F1` 查看或修改绑定，按 `Ctrl+Shift+P` 输入命令名。输入框有焦点时，先按 `Esc` 回到代码区。

| 想做什么 | 默认按键 |
| --- | --- |
| 跳到地址或函数名 | `G` |
| 返回上一处、前进 | `Esc`、`Ctrl+Enter` |
| 查看伪代码、切回反汇编 | `F5`、`Tab` |
| 切换控制流图和反汇编 | `Space` |
| 查看交叉引用、函数调用图 | `X`、`Ctrl+F12` |
| 查找字符串、字节序列 | `Shift+F12`、`Alt+B` |
| 查看当前位置的原始字节 | `H` |
| 筛选函数或查找当前伪代码、全局搜索 | `Ctrl+F`、`Ctrl+Shift+F` |
| 改名、修改类型或函数签名 | `N`、`Y` |
| 写注释、添加或移除书签 | `;`、`Alt+M` |
| 撤销、重做 | `Ctrl+Z`、`Ctrl+Shift+Z` |
| 保存项目、另存为 | `Ctrl+S`、`Ctrl+Shift+S` |

## 从线索到代码

**只知道一段文本。** 按 `Shift+F12` 搜索错误消息或界面文字。选中字符串，从引用列表跳到使用它的指令，再按 `F5` 查看上下文。要找两个函数之间的路径，按 `Ctrl+Alt+P`。

**想看清一个分支。** 在反汇编中按空格打开控制流图。拖动画布平移，按住 `Ctrl` 滚动缩放。按 `Alt+[` 和 `Alt+]` 在访问过的基本块之间切换。

**想同时看几处代码。** 把标签拖到窗格边缘即可分屏。点击窗格标题上的同步组，选择需要一起跳转的视图。要在一边保留调用方、另一边查看被调函数，把其中一边设为「独立显示」。

<details>
<summary><strong>查变量、结构体和类</strong></summary>

- 在伪代码中点选变量，按 `Ctrl+Shift+U` 查看使用位置。按 `Ctrl+Alt+V` 打开变量面板，按 `Ctrl+Alt+F` 查看栈帧。
- 按 `Shift+F1` 编辑本地类型，按 `Shift+F6` 浏览已应用的结构体。在汇编里选中数值操作数，按 `Shift+T` 核对匹配的字段偏移。
- 按 `Shift+F8` 查看 C++ 虚函数表、基类与派生类。打开方法后，可在「成员 → 布局」中核对已有的访问记录。带 `this?` 的结果仍需结合代码确认。
- 分析 Mach-O 时，按 `Shift+F9` 浏览 Objective-C 类与方法。

</details>

<details>
<summary><strong>分析 Unity IL2CPP 或比较两个版本</strong></summary>

1. 打开 `GameAssembly.dll`、`libil2cpp.so` 或对应的 Mach-O 文件。识别到 IL2CPP 后，按提示选择**同一构建**的 `global-metadata.dat`。取消后可以继续原生分析，按 `Ctrl+Alt+6` 重新选择。只有元数据时也能浏览和搜索类型。
2. 搜索类型或方法名。按 `→` 进入方法列表，`Enter` 打开反汇编，`F5` 查看伪代码。多个方法共用一个入口时，点「共享 ×N」核对签名。
3. 找不到原生地址时，按 `Ctrl+Alt+Shift+6` 查看诊断。缺失的注册信息、空槽或不匹配的模块可能导致方法无法跳转。`type#` 表示类型尚未解析。
4. 按 `Ctrl+Alt+Shift+7` 选择第二份元数据。要比较方法实现，选择「联合比较」，为两个版本分别提供配套的原生文件，再打开「方法代码」。仅凭地址变化无法判断实现是否改变。

匹配原生方法、类型表和字段偏移后，自动添加 `命名空间_类型_o` 和 `_StaticFields` 结构体。按 `Shift+F6` 浏览、`Y` 设置变量类型、`Shift+T` 查找字段偏移。自动结构体单独保存，手写类型优先。常量、线程静态字段和无法确认的布局不导入。「导出 C 头」优先使用自动结构体，仅有元数据时导出占位声明。

打开伪代码时，唯一入口且参数完整的方法会自动套用原型，包括实例指针 `__this` 和末尾的 `__method`。手动原型优先。可定位的字面量会加入「字符串」，其地址是原生引用槽。汇编和伪代码会显示匹配的字符串、类型、方法及字段名称。未能定位的字面量仍可在 IL2CPP 浏览器中查看。

没有自动原型时，F5 会根据目标平台的字段偏移和访问宽度，从本地类型和 IL2CPP 结构体中推断参数及局部变量的指针类型。Kuna 也会沿指针检查后续成员和数组步长。至少两个不同字段吻合且只有一个候选时，才会重新反编译并显示字段名。已有手动修改的函数会跳过自动推断。

多个结构体匹配时，选中伪代码变量按 `Ctrl+Alt+Shift+Y`，或右键选择“推断结构体指针”。按结构体名或匹配的字段名筛选，点击候选或按 `↑` `↓` 预览字段，再点击“应用指针类型”或按 `Ctrl+Enter` 重新反编译。`Esc` 取消，`Ctrl+Z` 撤销。

支持元数据版本 16–31 和 39 中可识别的布局。旧版全局指针表暂不支持原生地址关联。离线项目保留已匹配的原型、结构体及数据引用，完整元数据浏览仍需原文件。

</details>

<details>
<summary><strong>调试进程或导出补丁</strong></summary>

调试需要 Python 3 和 LLDB 的 Python 绑定。按 `Ctrl+Shift+D` 选择启动进程、附加 PID 或连接远程调试服务。`Shift+F2` 切换断点，`F9` 继续，`F12` 暂停，`F7` 单步进入，`F8` 单步越过，`Ctrl+F7` 步出。

**Windows 调试环境**。安装 CPython 3.8 或更高版本，以及带 Python 绑定的 LLDB。绑定要与解释器版本和架构匹配。将 `python.exe` 和 `lldb.exe` 所在目录加入 `PATH`，然后重启 Kunaui。若有多个 Python 版本，可将 `KUNA_PYTHON` 设为所选 `python.exe` 的绝对路径。若未找到绑定，将 `KUNA_LLDB_PYTHON` 设为包含 `lldb` 包的目录，例如 `C:\LLVM\lib\site-packages`。

ARM64 汇编编辑需要 `llvm-mc`。选中指令后按 `Ctrl+Shift+E` 编辑，按 `Enter` 预览编码。「应用」会自动保存到当前数据库。要生成修改后的文件，按 `Ctrl+P` 打开「编辑 → 补丁写入二进制」，核对改动后指定新文件名。导出的副本可能需要重新签名。

在 `F5` 选中一行，按 `Alt+E` 或右键「行内编辑伪代码」。按 `Enter` 对照修改前后的 ARM64 汇编和机器码，按 `Esc` 取消。除简单整数赋值和返回语句外，也可以单独修改 `float` 或 `double` 的常量下标，包括 `if` 条件中的下标。局部修改需要下标能唯一对应一条立即数加载或向量取值指令。请核对新下标是否在实际数组范围内。无法单独修改时，若当前函数没有已存补丁，可点「整函数编译预览」带着修改稿进入完整编辑器，核对整函数生成的代码后再应用。原文未改且未强制重建时，预览只显示原始汇编，不生成补丁。

在 ARM64 ELF64（Android）或未加密的 ARM64 Mach-O 64（iOS）中，按 `F5`，右键「编辑伪代码」或按 `Alt+Shift+E`。可修改签名和函数体，在函数前补充类型、原型和 `extern` 声明。更改签名后自动编译一个保留旧 ABI 的入口。优先按同名参数传值，否则按位置传值。可在源码首行写 `// @args x, 3`，把原参数 `x` 和常量 `3` 传给新方法。请核实原型和转换，尤其是反编译推断的类型。编辑器内可用 `Ctrl+F` 或「在代码中搜索」查找源码，`Enter` 会继承当前缩进并在 `{` 后补四个空格，`Ctrl+Enter` 编译预览。编辑区显示语法高亮和补全提示，按 `→` 接受补全。「原文」可对照初始伪代码。

将返回值改为整数常量时，如果无法单独定位返回指令，编辑器会尝试整函数预览。请确认预览中的修改范围。能放进已核实连续指令范围的等长或更短代码无需填写段名。应用后，`F5` 根据补丁后的机器码重新反编译并更新行号映射。编译器可能消除无用分支和变量，按 `Alt+Shift+E` 可继续编辑保存的源码稿。重新反编译需要原文件，扩容时会生成临时分析副本。按 `Ctrl+Alt+Z` 查看、撤销或重做补丁，按 `Ctrl+P` 移除补丁或导出副本。点击函数列表标题或窗口边缘的箭头可收起或展开侧栏，也可按 `Ctrl+1`。

可唯一定位的简单整数返回或赋值会尝试局部修改。其他修改使用 Clang（`PATH` 或 `KUNA_CLANG` 绝对路径）编译一个 C17 编译单元。除入口方法外，可在同一源码中定义辅助函数并调用它们。支持指针、结构体、函数指针、浮点数、字符串和只读常量。结构体可使用本地类型、IL2CPP 定义或当前编辑稿的声明。支持 `undefined7` 等非标准位宽整数和 `v._1_3_` 这类从偏移 1 开始读写 3 字节的字段。非标准整数的 C 存储大小可能含填充，请核实原型、布局和指针有效性。

可直接调用已有函数和已绑定的动态导入。先用 F5 打开被调函数以获取原型，或在方法前声明 `int helper(int);`。已有的全局变量可先在全局变量视图指定类型，或在方法前声明 `extern int counter;`，然后在方法体内写 `counter = helper(counter);`。预览显示直接调用、导入槽和数据位置，`blr` 的目标由运行时决定。反编译器保留的 `std::__1::basic_string::replace(...)` 这类 C++ 限定函数调用会转换为内部 C 标识符，并按映像中的同名函数解析。找不到对应函数时会拒绝外部引用，不会生成无目标的调用。

在源码最前面的注释区写 `// @import libscale.so scale_value`（iOS 例如 `// @import @rpath/libscale.dylib scale_value`），再声明 `int scale_value(int);`。每行声明一个要绑定的符号。库必须已在目标系统的加载路径中可用。ELF 需要动态节和节表，Mach-O 添加依赖需要受支持的 dyld 绑定信息。ARM64e 可从已有链式绑定读取 IA、IB、地址混合和鉴别值，未知认证方式的间接槽会被拒绝。

每个方法最多 512 KiB 源码、65,536 条指令，只读常量和新增可写数据各 1 MiB。原地替换剩余空间填 NOP，扩容时共用 RX 段，扩容段名必须手动填写。方法内静态变量及方法前定义的全局变量存放在独立 RW 段，段名必须手动填写，作用域限当前补丁。支持对齐的静态指针初始化器和 `_Thread_local`（或 `thread_local`）。线程变量使用 pthread 键和按线程分配的存储，自动添加系统库依赖。使用期间不要卸载补丁所在的动态库。Mach-O 头部空间紧张时先用不带节的段命令，无需新增绑定或指针重定位时，还可分别复用 `__TEXT` 和 `__DATA` 最后一个节之后的零填充。预览会标明此时不新建段。仍无可用空间时，自动尝试按 16 KiB 页扩展加载命令区。

在 Mach-O 方法编辑器中点击「自动布局」可切换到「强制重建」，短方法也会放入新段。此选择随方法保存，对整份导出副本生效。预览显示迁移后的地址，数据库保留原地址。重建会移除失效的旧签名。通用文件需能唯一确定 ARM64 切片，其他架构的内容保持不变。无法识别的重定位、头部引用和不支持的链接布局会阻止导出。请在使用前核对导出副本的入口、调用和运行行为。

在开头写 `// @abi int f(int x, ...)` 可以纠正旧入口原型。新旧签名均含 `...` 时，使用 `va_list`、`va_start`、`va_arg`、`va_copy` 和 `va_end` 读取原调用者的可变参数，`@args` 只指定固定参数。参数的类型和数量须遵守调用约定。编辑稿内的类型定义优先。未知指针类型可按不透明结构体编译，按值使用或读写字段仍须提供准确布局。预处理、内联汇编和超出寻址范围的引用会被拒绝。仅导出二进制副本，不打包或签名。

</details>

## 保存和恢复项目

**`Ctrl+S` 保存的是分析项目，原始二进制保持不变。** 首次保存通常在原文件旁生成同名数据库，例如 `app.exe.kdb`。以后会更新当前库。如果要保留一个可回到的版本，先按 `Ctrl+Shift+S` 另存为。

- **换电脑或移动文件**时，带上 `.kdb` 和原文件。只带数据库也能浏览已经缓存的内容。遇到未缓存的函数或需要重新反编译时，按 `Ctrl+Shift+L` 重新关联原文件。
- **意外退出**后，按 `Ctrl+Alt+R` 查看可用的恢复草稿。恢复后另存为新文件，确认内容再决定是否替换原库。
- **分享分析结果**时，按 `Ctrl+Alt+E` 导出已缓存的伪代码。如果要分享整个 `.kdb`，先检查代码、路径、注释、编辑历史、AI 证据和未完成的排队问题。

## 可选的 AI 助手

按 `Ctrl+Shift+K` 打开对话，填写模型名和完整接口地址。支持 OpenAI Chat Completions 和 Responses。想先试一个小问题，可以选中几行反汇编，右键选「用选区提问」，再问「哪条指令决定了返回值？」。

**发送前先确认服务地址和分享范围。** 默认会发送问题和最近最多四轮完整问答，其中可能包含之前发过的代码。附件、Agent 查询到的代码和工具结果也可能发给所选服务。只想在本地整理选区时，按 `Ctrl+Alt+Shift+E` 预览、复制或保存 Markdown 即可。

Agent 默认关闭，开启后默认只读。分析未知函数时会先汇总综合证据，再按深度和节点上限展开直接调用图，随后读取关键节点的伪代码、反汇编、变量和交叉引用。工具结果包含地址、调用点和截断状态，缺少缓存时会明确列出。可逐项检查、编辑或跳过建议。对话设置支持关闭或开启思考，并选择低、中、高三档强度。选择会保存到 Kunaui 的用户状态目录，下次启动继续使用。开启后请求会携带对应的推理强度参数。对话底栏显示近似上下文 token 数，数值按当前提示词、对话、附件和草稿估算。选择「允许本轮写入」后，Agent 可在授权范围内直接修改项目。已有数据库时，这会同时保存工作区里其他尚未保存的编辑。需要撤回时，在「修改记录」中选择「回滚这一轮」。

<details>
<summary><strong>手动连接模型或使用 Magpie</strong></summary>

- **手动配置**时可在启动前设置 `KUNA_CHAT_URL`、`KUNA_CHAT_MODEL` 和 `KUNA_CHAT_API_KEY`。地址以 `/responses` 结尾时使用 Responses，其余使用 Chat Completions。远程服务要求 HTTPS，本机可用 `http://127.0.0.1:11434/v1/chat/completions`。只有界面地址与 `KUNA_CHAT_URL` 完全一致时才会发送环境变量中的密钥。
- **使用 [Magpie](https://github.com/yetone/magpie/blob/main/docs/reference.md#agent-plugins)** 时，在仓库根目录执行 `sh plugins/install.sh`，Windows 用 PowerShell 执行 `./plugins/install.ps1`。在 Agents 页面为 Kunaui 选择模型，并保持网关运行。移动插件后需要重新注册。`magpie kunaui disconnect` 可恢复手动设置。

不要分享 `~/.config/kunaui/magpie.json`，其中可能包含网关密钥。切换模型后需先清空已有对话。清空对话会保留已经应用的修改。

</details>

<details>
<summary><strong>使用 Agent 分析多个函数</strong></summary>

在函数列表中按住 `Ctrl` 或 `Shift` 多选，点「AI」确认范围。每轮最多选 8 个函数。也可以在调用路径窗口点「交给 AI」。按 `Ctrl+Alt+Shift+I` 打开证据面板，点击地址核对原代码。

只读任务可以排队，最多等待 6 项。普通对话记录不写入 `.kdb`，但保存项目时会保留未完成任务的问题、函数范围和模型信息。重新打开后队列处于暂停状态，需要手动继续。

</details>

## 连接 MCP 客户端

**读取当前打开的 KDB**。在目标窗口按 `Ctrl+Alt+Shift+M`，保留默认连接名 `main`，点「开启服务」。客户端运行 `kunaui --mcp`，配置中的参数为 `["--mcp"]`。连接时默认选中窗口里当前显示的 KDB，包括尚未保存的标注。之后切换界面标签不会改变客户端的读取目标。若连接名已修改，请用 `kunaui --mcp-connect 名称`。

**项目标签**。点击项目栏的加号或按 `Ctrl+Shift+N`，再按 `Ctrl+O` 打开另一份 KDB。每个项目保留独立的代码标签、导航、标注和对话。按 `Ctrl+Alt+Tab` 切到下一个项目，加 `Shift` 切回上一个。按 `Ctrl+Shift+W` 关闭当前项目标签。`Ctrl+T` 仍然在同一项目里复制代码标签。

**对比多个版本**。内置 Agent 在只读对话中可查询同一进程的其他已打开数据库。外部 MCP 也能只读对比同一窗口的其他 KDB 标签。若用 `Ctrl+N` 新建了独立窗口，请在参照窗口用不同连接名（如 `v2`）开启 MCP，才能跨窗口查询。

1. 调用 `list_databases` 查看库名和 ID。`0` 代表原窗口。
2. 用 `compare_databases` 传目标 ID，例如 `{"id":12}`，比较当前所选库和目标库的函数。按 `offset`、`limit` 翻页。`basis` 标明匹配依据，`unknown` 表示缺乏代码证据。未匹配不一定代表新增或删除。
3. 用 `select_database` 传目标 ID，随后查询参照库缓存。用 `{"id":0}` 返回。切换只影响本次 MCP 连接或本轮 Agent 提问。参照库不允许编辑、跳转或读取共享选区，关闭后需重新选择。

**独立打开文件（Windows、macOS 和 Linux）**。客户端用 `--mcp` 启动独立进程，默认只读，只能看到已保存的内容。无需在窗口中开启服务。以下是 Windows 配置示例，请把两个路径换成本机的绝对路径。JSON 中的反斜杠要写成 `\\`。

```json
{
  "mcpServers": {
    "kunaui": {
      "command": "C:\\Tools\\Kunaui\\bin\\kunaui.exe",
      "args": ["--mcp", "C:\\Projects\\fields.kdb"]
    }
  }
}
```

**连接已打开的窗口（Windows、macOS 和 Linux）**。打开项目，按 `Ctrl+Alt+Shift+M`，保留「只读与跳转」，点「开启服务」，再点「复制客户端配置」。将配置合并到你的 MCP 客户端。需要允许编辑时，建议选择「逐次确认」，在工作区底部核对每次修改。

服务默认关闭。Windows 使用本机命名管道，macOS 和 Linux 使用本机 Unix 域套接字。同一系统用户下的进程都能尝试连接，连接名不能当作密码。停止服务会断开客户端。「暂停跳转」只阻止导航，客户端仍可按授权读取或编辑。

<details>
<summary><strong>窗口连接示例、选区分享和两种模式的权限</strong></summary>

将 `command` 换成本机可执行文件的绝对路径。macOS 上例如 `"/Applications/Kunaui.app/Contents/MacOS/kunaui"`，Windows 上例如 `"C:\\Kunaui\\bin\\kunaui.exe"`。`main` 应与窗口中的连接名一致，区分大小写。

```json
{
  "mcpServers": {
    "kunaui": {
      "command": "/absolute/path/to/kunaui",
      "args": ["--mcp-connect", "main"]
    }
  }
}
```

连接后，选中反汇编或伪代码，右键选择「向 AI 分享选区」。`get_shared_selection` 读取最近一次主动分享的快照。移动光标不会更新快照，清除分享或断开连接会移除快照。分享选区不会限制客户端原有的读取范围。

使用 `--mcp` 时，可在 `args` 的文件路径后追加一个权限选项，例如 `["--mcp", "/absolute/path/to/project.kdb", "--allow-edits"]`。

| 窗口权限 | 独立进程选项 | 允许的操作 |
| --- | --- | --- |
| 只读与跳转 | 省略 | 查询、导航 |
| 允许标注 | `--allow-edits` | 另可设置符号别名和地址注释 |
| 源码编辑 | `--allow-source` | 包含标注权限，另可修改伪代码变量、原型和本地结构体字段 |

</details>

<details>
<summary><strong>MCP 工具、参数与批量编辑示例</strong></summary>

内置 Agent 和 MCP 都可以用以下只读工具。单次最多查询 8 个目标，每页最多 100 条。无窗口 MCP 和内置 Agent 可按需加载分析页。连接窗口时读取已有缓存，遇到 `NotCached` 可用 `navigate` 打开相应视图，等 `busy` 变为 `false` 后重试。离线项目只能读取已保存的内容。

| 工具 | 参数示例与结果 |
|---|---|
| `lookup_funcs` | `{"queries":["main","0x1004"]}` 按顺序返回函数入口、名称和大小，支持原名和别名 |
| `list_funcs`、`list_globals` | `{"queries":{"filter":"init*","offset":0,"count":20}}` 支持子串、`*` 和 `?`，也可传查询数组。每项用 `next_offset` 翻页。全局变量读取 `object` 视图 |
| `imports` | `{"offset":0,"count":20}` 从 `object` 读取导入表，未知地址为 `null` |
| `decompile`、`disasm` | `{"addr":"main","offset":0}` 读取伪代码或反汇编。分别用 `max_lines` 和 `max_instructions` 限制行数，将 `cursor.next` 作为下一页的 `offset` |
| `xrefs_to`、`callees`、`get_string` | `{"addrs":["0x1000","0x2000"]}` 分别查询精确引用、去重后的直接被调函数和指定地址的字符串。对应视图为 `references`、`calls` 和 `strings` |

客户端可用 `resources/list` 和 `resources/read` 浏览 `kunaui://project/metadata`、`kunaui://cursor` 和 `kunaui://types`。`resources/templates/list` 提供 `kunaui://struct/{name}` 字段查询。只有窗口连接提供 `kunaui://selection`，内容与 `get_shared_selection` 相同。

| 工具 | 用法 |
|---|---|
| `kunaui_status` | 查看当前地址、视图、函数名 `function_name`、伪代码行号 `selected_line`（从 1 开始）、缓存数量、离线状态和 `navigation_paused` |
| `list_functions`、`list_strings`、`list_annotations` | 可传 `query`，按名称、字符串或标注内容筛选 |
| `list_globals` | 按原名、别名或已声明类型筛选数据符号，可传 `query`、`offset`、`limit` |
| `list_global_usages` | 传全局变量的 `address`，可选 `access` 精确筛选 `read`、`write`、`read_write`、`address` 或 `unknown`，再按函数地址、标记顺序分页。每项返回 `access`，`line` 和行内 `token` 从 1 开始，`text` 是原始行，无法确定映射时 `instruction` 为 `null` |
| `set_global_type` | 需要源码编辑权限。传 `address` 和 `type`，例如 `{"address":"0x4000","type":"unsigned int"}`。传空字符串清除类型。支持 `batch_edit` 和 `undo_edit` |
| `suggest_prototype` | 传被调函数入口 `address`，只读预览缓存调用点的类型证据。`position` 从 0 开始，返回值为 `null`。最多返回 32 行、每行 4 处证据。核对非空 `proposed` 后可用 `set_prototype` 提交 |
| `get_disassembly`、`get_pseudocode`、`get_xrefs` | 可传 `address` 读取缓存，省略时使用当前页面地址 |
| `navigate` | 指定 `address`，可选 `view` 为 `assembly`、`pseudocode`、`references`、`hex`、`graph`、`strings`、`calls` 或 `object`。可用 `message` 向窗口说明此次跳转的目的，最多 64 个字符，不写入注释 |
| `rename` | 允许标注时可用。指定函数入口或全局变量的 `address` 和新 `name`，空字符串恢复原名 |
| `set_comment` | 允许标注时可用。指定 `address` 和 `comment`，默认替换，`append: true` 追加一行，空字符串清除注释 |
| `list_variables` | 按 `address` 查询缓存函数的原型、修改次数、参数和局部变量，省略时用当前地址 |
| `list_local_types`、`list_fields` | 前者用 `query` 筛选 C 声明，后者用 `owner` 指定本地结构体名或 typedef 名。偏移和大小按目标 ABI 估算，未知时为 `null` |
| `rename_variable`、`set_variable_type` | 源码编辑。指定函数入口 `address`、原变量名 `variable`，以及新 `name` 或 C 类型 `type` |
| `set_prototype` | 源码编辑。传函数入口 `address` 和含原函数名的 `prototype`，新原型替代此前的参数修改 |
| `undo_source_edit` | 源码编辑。传函数入口 `address`，撤销该函数最后一次变量或原型修改 |
| `rename_field` | 源码编辑。传 `owner`、原字段名 `field` 和新 `name`，重新验证所有缓存函数 |
| `create_struct`、`update_struct` | 源码编辑。传 `name` 和 `fields` 创建结构体或替换全部字段。每个字段指定 `name`、`type`，数组另传正整数 `count` |
| `batch_edit` | 一次提交 1–32 项编辑，权限与单独调用相同。整批成功才更新工作区 |
| `undo_edit` | 传 `{}` 撤销最近一次 MCP 编辑。整批修改只占一个撤销步骤 |
| `save_database` | 仅无窗口标注或源码编辑模式可用。传 `{}` 将已修改的工作区保存到固定目标 |

地址使用 `"0x1000"` 这样的十六进制字符串。列表与查询支持从零开始的 `offset` 和每页 `limit`（默认 50，最大 100）。沿 `next_offset` 继续读取，直至返回 `null`。`truncated` 表示原始内容或单条结果有截断。

例如，先用 `list_functions` 找到函数，再调用 `navigate` 并传入 `{"address":"0x1000","view":"pseudocode"}`。等待 `kunaui_status` 的 `busy` 变为 `false` 后调用 `get_pseudocode`。遇到 `NotCached` 时先打开相应视图。

### 重命名与注释

`kunaui_status` 返回 `allow_edits`、`allow_source` 和 `dirty`。在允许标注的会话中，以下各行分别是 MCP `tools/call` 的参数示例。

```jsonl
{"name":"rename","arguments":{"address":"0x1000","name":"read_status"}}
{"name":"set_comment","arguments":{"address":"0x100c","comment":"保存状态码"}}
{"name":"set_comment","arguments":{"address":"0x100c","comment":"对应返回值","append":true}}
```

名称最多 128 个 UTF-8 字节，不能含空白或与其他符号重名。注释最多 4096 个 UTF-8 字节，可标在函数入口、全局变量或已确认的指令地址。指令地址可从 `get_disassembly` 或伪代码映射取得。用 `list_annotations` 核对结果。编辑只更新工作区，不改原始二进制。

- 连接 GUI 时，由窗口用户按 `Ctrl+S` 保存。更换权限需要先停止服务，再重新选择权限、启动并连接。
- 无窗口时，在断开前调用 `save_database`。打开 `.kdb` 时更新该库，直接打开二进制时新建同路径加 `.kdb` 的文件。若旁边已有库，请直接打开该库。保存时若发现目标已从外部更改，会拒绝覆盖。未保存的修改会在无窗口进程退出时丢失。

### 伪代码编辑

以 `kuna/tests/fixtures/got-slot-noreturn/status_x86_64.so` 为例。先用 `navigate` 加载伪代码，等分析完成后查询变量。编辑时使用查询返回的函数入口地址和确切名称。

```jsonl
{"name":"navigate","arguments":{"address":"0x1000","view":"pseudocode"}}
{"name":"list_variables","arguments":{"address":"0x1000"}}
{"name":"rename_variable","arguments":{"address":"0x1000","variable":"status","name":"result"}}
{"name":"set_variable_type","arguments":{"address":"0x1000","variable":"result","type":"unsigned int"}}
{"name":"set_prototype","arguments":{"address":"0x1000","prototype":"unsigned int joined(int enabled)"}}
{"name":"undo_source_edit","arguments":{"address":"0x1000"}}
```

每个函数最多保留 64 次修改。编辑需要原文件，Kuna 验证成功后才更新工作区。目标不明确、验证失败或导航取消任务时保留原结果。编辑不会主动切换窗口位置。成功后仍需按上面的保存方式写入数据库。

### 批量编辑、结构体和撤销

在「源码编辑」权限下打开 `kuna/tests/fixtures/field-offset-pointers/fields_x86_64.so`，先用 `navigate` 加载 `0x1000` 的伪代码。以下请求创建 `Pair`，设置参数类型并添加注释。

```json
{
  "name": "batch_edit",
  "arguments": {
    "edits": [
      {"name":"create_struct","arguments":{"name":"Pair","fields":[{"name":"x","type":"int"},{"name":"y","type":"int"}]}},
      {"name":"set_variable_type","arguments":{"address":"0x1000","variable":"a0","type":"Pair *"}},
      {"name":"set_comment","arguments":{"address":"0x1000","comment":"处理坐标"}}
    ]
  }
}
```

- 「允许标注」可批量调用 `rename` 和 `set_comment`。「源码编辑」还支持 `create_struct`、`update_struct`、`rename_field`、`rename_variable`、`set_variable_type`、`set_prototype`。不允许嵌套批次、撤销、跳转或保存。一次请求需小于 64 KiB。
- 按顺序填写各项。变量改名后使用新名称。同一函数的原型替换与参数修改请分批提交。类型库改动会重新验证所有缓存伪代码。只有标注的批次可离线执行。
- `list_fields` 传 `{"owner":"Pair"}` 可查看字段顺序。`rename_field` 传 `{"owner":"Pair","field":"y","name":"height"}` 可精确改名。`update_struct` 使用完整字段列表，未列出的字段会被移除，原有 typedef 外层声明会保留。每个结构体支持 1–128 个简单字段，数组如 `{"name":"data","type":"char","count":8}`。
- `kunaui_status.undo_depth` 显示可撤销次数，最多保留 16 步。`undo_edit` 可撤销单次编辑或整批操作，目标与提交后的内容冲突时返回 `EditConflict`。撤销后仍需保存。历史随当前窗口服务或独立进程结束而清空，不写入 `.kdb`。
- 服务开启后，工作区底部的「AI 动态」显示最新操作。点击展开最近 64 次调用，查看返回条数、编辑摘要或失败原因。点击带有紫色地址的记录可回到对应位置，不会重新执行编辑。紫色竖线标记最近定位的指令或有映射的伪代码行，调试标记优先。
- 点击编辑记录旁的「明细」核对修改前后的值，或展开「AI 动态」点「查看变更」浏览最近 16 批尚未撤销的修改。同一地址的多次注释写入合并展示。点击变更行定位到代码或打开本地类型，点「复制差异」复制整批内容。核对期间收到新编辑时，点「最新」切换到新批次。
- 「暂停跳转」会拒绝客户端的 `navigate` 请求，读取和编辑仍按原权限执行。需要停止访问时，在状态栏点击 MCP 并停止服务。「撤销上次编辑」仅撤销最近一笔 MCP 事务，整批一起撤销。若本地内容有冲突，保留本地修改。
- 「MCP 服务 → 操作记录」可筛选失败项。记录及其摘要仅在本次服务中保留，清空记录不会撤销修改，也不会清空撤销历史。

</details>

## 常见问题

**打开大文件后，怎么知道分析有没有卡住？**

按 `Ctrl+Shift+A` 打开任务中心，查看当前阶段、耗时和失败原因。这里可以重试失败任务，也可以调整函数页缓存预算。预算只限制可重新读取的函数页，进程总内存还包括索引、打开的视图和未保存的修改。

**为什么两边的代码没有一起滚动？**

先检查两个窗格是否在同一同步组，再用 `Ctrl+Alt+S` 确认全局同步已开启。部分伪代码行对应多条指令，按 `[` 或 `]` 可以切换对应的地址。

**怎么调整代码字体或快捷键？**

按 `Ctrl+,` 打开选项，在「字体」里分别调整反汇编和伪代码的字体、字号和字间距。字间距可在 0 到 3 pt 之间以 0.5 pt 为单位调整，伪代码默认 1 pt，反汇编默认 0 pt。按 `Ctrl+Alt+U` 可直接预览并应用。要更改快捷键，在「快捷键」里搜索命令并重新绑定。Linux 下中文显示为方框时，请安装中文字体。

**遇到问题怎么反馈？**

请在 [GitHub Issues](https://github.com/kunaui/kunaui/issues) 写明系统、CPU 架构、文件格式、操作步骤和预期结果。能用内置示例复现时，附上函数名或地址即可。提交前请遮盖截图和日志里的私有路径、代码及密钥。

## 许可

Kunaui 使用 [AGPL 3.0](LICENSE.txt)，桌面界面基于 [nanoui](https://github.com/justrach/nanoui)。内置的 [Kuna](kuna/) 基于[上游版本 77ffa37c](https://github.com/Noelo-Lab/kuna/tree/77ffa37c361197323dd945f7f3e71496d259beaa)，包含为 Kunaui 修改的静态库入口、文件结构、类信息、调用图和字符串索引。分发含引擎的二进制时，请随附 [Kuna 的 Apache 2.0 许可证](kuna/LICENSE) 和[第三方声明](kuna/NOTICE)。
