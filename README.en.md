# Kunaui

**English** · [简体中文](README.md)

[Website](https://kunaui.comi.ren/) · [GitHub repository](https://github.com/kunaui/kunaui) · [Download](#download-prebuilt-binaries) · [Installation](#installation) · [Your first analysis](#your-first-analysis) · [Keyboard shortcuts](#keyboard-shortcuts) · [FAQ](#faq)

Kunaui is a desktop tool for binary analysis. Open an ELF, PE, or Mach-O file and select an instruction to see its pseudocode, control flow, and raw bytes side by side. Rename functions, add comments, and save your work in a `.kdb` project so you can pick up where you left off.

Disassembly, decompilation, and cross-reference analysis all run locally. You can use Kunaui without an account or an AI service.

![Kunaui with near_leaf selected in the function list on the left, disassembly and pseudocode side by side on the right, and raw bytes below](site/assets/workspace.webp)

## Installation

### Download prebuilt binaries

1. Sign in to GitHub. For a specific version, choose a successful [Release validation](https://github.com/kunaui/kunaui/actions/workflows/release-validation.yml) run for the desired `v*` tag. For development builds, choose a successful [Desktop run on `main`](https://github.com/kunaui/kunaui/actions?query=workflow%3ADesktop+branch%3Amain) for a commit you trust.
2. Scroll to **Artifacts** on the run summary and download the artifact for your system.
3. Extract the ZIP. On Linux and macOS, also extract the `.tar.gz` inside it to preserve executable permissions. Keep the extracted files together, including the Magpie plugin, licenses, and third-party notices.

| System | GitHub artifact | After extracting the ZIP |
| --- | --- | --- |
| Linux x64 | `kunaui-linux-x64` | Extract `kunaui-linux-x64.tar.gz` and run `./bin/kunaui` |
| Linux ARM64 | `kunaui-linux-arm64` | Extract `kunaui-linux-arm64.tar.gz` and run `./bin/kunaui` |
| macOS on Intel and Apple silicon | `kunaui-macos-universal` | Extract `kunaui-macos-universal.tar.gz` and open `Kunaui.app` |
| Windows x64 | `kunaui-windows-x64` | Run `bin/kunaui.exe` directly from the extracted folder |
| Windows ARM64 | `kunaui-windows-arm64` | Run `bin/kunaui.exe` directly from the extracted folder |

The Linux binaries are built on Ubuntu 24.04 and need compatible GTK 3, libcurl, and SQLite runtime libraries. Install the Microsoft Visual C++ Redistributable that matches your Windows package. The universal Mac app requires macOS 13 or later. CI runs native tests on an Intel macOS runner, then cross-compiles the Apple silicon slice and merges Universal 2. Normal builds use only an ad hoc signature, with no Developer ID signature or notarization, so macOS may block them from opening. On macOS with an Apple certificate and an authenticated `asc`, run `python3 build-support/notarize-macos.py Kunaui.app --identity "Developer ID Application: ..." --notarize` to sign, notarize, and staple the app.

Artifacts expire, and older runs may have no downloads. If you can't find a suitable artifact, [build from source](#build-from-source). If Kunaui is already running, start with [your first analysis](#your-first-analysis).

### Platform support

| Feature | Linux | macOS | Windows |
| --- | --- | --- | --- |
| LLDB debugging | Yes | Yes | Yes |
| Connect MCP to an open window (`--mcp-connect`) | Yes | Yes | Yes |
| Open a file in a standalone MCP process (`--mcp`) | Yes | Yes | Yes |
| Show resident process memory in the task center | RSS | RSS | Working set |
| Edit ARM64 assembly | Requires `llvm-mc` | Requires `llvm-mc` | Requires `llvm-mc` |

### Arch Linux and Arch Linux ARM

Check the [pacman branch](https://github.com/kunaui/kunaui/tree/pacman) for your architecture (`x86_64` or `aarch64`). If it hasn't been published yet, [build from source](#build-from-source).

```sh
curl -fL https://raw.githubusercontent.com/kunaui/kunaui/pacman/install.sh -o kunaui-install.sh
less kunaui-install.sh
bash kunaui-install.sh --fingerprint
sudo bash kunaui-install.sh
```

Verify the fingerprint with the maintainer through an independent channel. The installer checks the database signature. On confirmation it trusts the key system-wide, adds `[kunaui]` to `/etc/pacman.conf`, and runs `pacman -Syu --needed kunaui/kunaui`, including a full system upgrade. Update with `sudo pacman -Syu`. To remove the repository and its dedicated key while keeping the app, run `sudo bash kunaui-install.sh --remove`.

### Build from source

Install **Zig 0.17.1**, **Rust 1.90 or later**, Cargo, and Git. The first build needs an internet connection to download dependencies. The repository includes the Kuna engine and processor specifications. You don't need to install Kuna or `nui` separately.

```sh
git clone https://github.com/kunaui/kunaui.git
cd kunaui
```

If you downloaded a source archive, extract it and open the directory containing `build.zig`. Expand the instructions for your system below.

<details open>
<summary><strong>Linux</strong></summary>

You'll need a C toolchain, `sh`, `find`, `pkg-config`, development packages for libcurl and SQLite 3.37 or later, and GTK 3 or GTK 4. On Ubuntu, use these commands to install the system dependencies, build Kunaui, and launch it.

```sh
sudo apt update
sudo apt install build-essential pkg-config libcurl4-openssl-dev libsqlite3-dev libgtk-3-dev fonts-noto-cjk
zig build
./zig-out/bin/kunaui
```

To add Kunaui to your applications menu, run `zig build --prefix "$HOME/.local"`. Add `~/.local/bin` to your `PATH` to open files with `kunaui` from a terminal.

</details>

<details>
<summary><strong>macOS 13 or later</strong></summary>

Install the Xcode Command Line Tools. The build uses curl and SQLite from the system SDK.

```sh
zig build
open zig-out/Kunaui.app
```

Local builds are unsigned and unnotarized. To launch Kunaui from the command line, run `./zig-out/bin/kunaui`.

</details>

<details>
<summary><strong>Windows</strong></summary>

Install Visual Studio C++ Build Tools, the Windows SDK, the MSVC Rust toolchain, and vcpkg. Set `VCPKG_ROOT` to your vcpkg directory. Run the following commands in PowerShell on x64. On ARM64, replace both occurrences of `x64` with `arm64`.

```powershell
& "$env:VCPKG_ROOT\vcpkg.exe" install curl:x64-windows-static-md sqlite3:x64-windows-static-md
zig build
.\zig-out\bin\kunaui.exe
```

Install the Visual C++ runtime for your architecture. If you use a custom dependency directory, set `-Dwindows-deps=absolute-path` to the absolute path of the installed vcpkg triplet directory.

To run the full test suite (`zig build test`), make sure `llvm-mc` is on your `PATH`. If Windows denies permission to create symbolic links, only the symbolic link protection test is skipped. The other ARM64 patch export tests still run.

</details>

## Your first analysis

Try the function in the screenshot. **Which field does it change, and what does it check to decide what to return?**

1. On the home screen, click **Load sample** (载入示例). Kunaui opens the bundled `fields_x86_64.so` and analyzes it automatically. To try your own file, drag it into the window or press `Ctrl+O`.
2. Press `G`, type `near_leaf`, and press Enter. You can also click the function in the list on the left.
3. Press `F5` to view the pseudocode, then `Ctrl+\` to open a synchronized split view. Click `ADD` and `CMP` in the disassembly and watch which expressions light up on the right.
4. Compare the instructions with the [sample's C source](kuna/tests/fixtures/field-offset-pointers/fields.c#L8-L12). `ADD` adds the argument `v` to `window`. `CMP` compares a different field, `id`, with `v`. Even if the pseudocode shows only offsets, these two instructions tell you which field gets updated and which one supplies the comparison value.
5. Select `CMP`, press `;`, and add the comment “Compare id with v”. Press `Ctrl+Shift+S` to save the project as `fields.kdb`. Reopen it to see your annotations again.

## Keyboard shortcuts

The default shortcuts follow IDA conventions. Press `F1` to view or change bindings, or `Ctrl+Shift+P` to enter a command by name. If a text field has focus, press `Esc` first to return to the code view.

| Action | Default shortcut |
| --- | --- |
| Jump to an address or function name | `G` |
| Go back or forward | `Esc`, `Ctrl+Enter` |
| View pseudocode or return to disassembly | `F5`, `Tab` |
| Toggle between the control flow graph and disassembly | `Space` |
| View cross-references or the function call graph | `X`, `Ctrl+F12` |
| Find strings or byte sequences | `Shift+F12`, `Alt+B` |
| View the raw bytes at the current location | `H` |
| Filter functions or search the current pseudocode | `Ctrl+F` |
| Search globally | `Ctrl+Shift+F` |
| Rename a symbol or edit a type or function signature | `N`, `Y` |
| Add a comment or toggle a bookmark | `;`, `Alt+M` |
| Undo or redo | `Ctrl+Z`, `Ctrl+Shift+Z` |
| Save the project or save a copy under a new name | `Ctrl+S`, `Ctrl+Shift+S` |

## From clues to code

**Start with a string.** Press `Shift+F12` to search for an error message or interface text. Select the string, follow a reference to the instruction that uses it, and press `F5` to see the surrounding code. To find a path between two functions, press `Ctrl+Alt+P`.

**Follow a branch.** Press Space in the disassembly to open the control flow graph. Drag to pan and hold `Ctrl` while scrolling to zoom. Use `Alt+[` and `Alt+]` to move between basic blocks you've visited.

**Compare several locations.** Drag a tab to the edge of a pane to split the view. Click the sync group in the pane header to choose which views navigate together. To keep the caller visible while you explore the callee, set one pane to **Independent** (独立显示).

<details>
<summary><strong>Inspect variables, structures, and classes</strong></summary>

- Select a variable in the pseudocode and press `Ctrl+Shift+U` to see where it's used. Press `Ctrl+Alt+V` to open the variables panel or `Ctrl+Alt+F` to inspect the stack frame.
- Press `Shift+F1` to edit local types or `Shift+F6` to browse structures already applied. Select a numeric operand in the disassembly and press `Shift+T` to check matching field offsets.
- Press `Shift+F8` to inspect C++ virtual function tables, base classes, and derived classes. Open a method and check recorded accesses under **Members → Layout** (成员 → 布局). Verify results marked `this?` against the code.
- For Mach-O files, press `Shift+F9` to browse Objective-C classes and methods.

</details>

<details>
<summary><strong>Analyze Unity IL2CPP or compare two versions</strong></summary>

1. Open `GameAssembly.dll`, `libil2cpp.so`, or the corresponding Mach-O file. When Kunaui detects IL2CPP, choose `global-metadata.dat` from **the same build**. Cancel to continue native analysis and press `Ctrl+Alt+6` to reopen the prompt. You can also browse and search types with just the metadata.
2. Search for a type or method name. Press `→` to enter the method list, `Enter` to open the disassembly, and `F5` to see the pseudocode. If several methods share an entry point, click **Shared ×N** (共享 ×N) to check their signatures.
3. If there's no native address, press `Ctrl+Alt+Shift+6` to view diagnostics. Missing registration data, empty slots, or mismatched modules can prevent jumps to a method. `type#` indicates an unresolved type.
4. Press `Ctrl+Alt+Shift+7` to select a second metadata file. To compare implementations, choose **Combined comparison** (联合比较), provide the matching native binary for each version, and open **Method code** (方法代码). A change of address alone doesn't tell you whether the implementation changed.

After matching native methods, types and field offsets, Kunaui adds `Namespace_Type_o` and `_StaticFields` structures. Browse them with `Shift+F6`, assign a variable type with `Y`, or look up field offsets with `Shift+T`. Generated structures are saved separately. Handwritten types take precedence. Constants, thread statics and unverifiable layouts are skipped. C headers use the generated layouts when available and placeholder fields for metadata alone.

Pseudocode automatically uses prototypes for unique method entries with complete argument information, including the instance pointer `__this` and trailing `__method`. Manual prototypes take precedence. Mapped literals appear in Strings at their native reference slots. Disassembly and pseudocode show matched literals, types, methods and fields. Unmapped literals remain available in the IL2CPP browser.

When no automatic prototype is available, F5 compares field offsets and access widths against local and IL2CPP structures using the target ABI. Kuna follows pointer loads and checks array strides. It re-decompiles with inferred parameter and local pointer types only when at least two distinct fields match a single candidate. Functions with manual edits skip automatic inference.

When several structures match, select a pseudocode variable and press `Ctrl+Alt+Shift+Y` or choose “推断结构体指针” from its context menu. Filter by structure name or matched field name. Click a candidate or use `↑` and `↓` to preview its fields. Click “应用指针类型” or press `Ctrl+Enter` to re-decompile. Press `Esc` to cancel or `Ctrl+Z` to undo.

Kunaui recognizes layouts from metadata versions 16–31 and 39. It can't yet map native addresses using legacy global pointer tables. Offline projects retain matched prototypes, structures and data references. The full metadata browser still requires the original file.

</details>

<details>
<summary><strong>Debug a process or export a patch</strong></summary>

Debugging requires Python 3 and the LLDB Python bindings. Press `Ctrl+Shift+D` to launch a process, attach by PID, or connect to a remote debugging service. Use `Shift+F2` to toggle a breakpoint, `F9` to continue, `F12` to pause, `F7` to step into, `F8` to step over, and `Ctrl+F7` to step out.

**On Windows**, install CPython 3.8 or later and a build of LLDB with Python bindings that match the interpreter's version and architecture. Add the directories containing `python.exe` and `lldb.exe` to `PATH`, then restart Kunaui. To select a specific interpreter, set `KUNA_PYTHON` to the absolute path to `python.exe`. If Kunaui cannot find the bindings, set `KUNA_LLDB_PYTHON` to the directory containing the `lldb` package, such as `C:\LLVM\lib\site-packages`.

Editing ARM64 assembly requires `llvm-mc`. Select an instruction, press `Ctrl+Shift+E` to edit it, and press `Enter` to preview the encoding. **Apply** (应用) saves the edit to the current database automatically. To create a patched file, press `Ctrl+P` to open **Edit → Write patches to binary** (编辑 → 补丁写入二进制). Review the changes and choose a new filename. You may need to sign the exported copy again.

In `F5`, select a line and press `Alt+E` or right-click **Edit pseudocode inline** (行内编辑伪代码). Press `Enter` to compare the original and replacement ARM64 assembly and bytes, or `Esc` to cancel. Local edits support simple integer assignments and returns, plus changes to a constant `float` or `double` subscript even in an `if` condition. The subscript must map uniquely to an immediate-offset load or a vector lane copy. Check that the new index stays within the actual array. If the edit cannot be isolated and the function has no saved patch, choose **Preview whole function** (整函数编译预览) to carry the draft into the full editor and review the recompiled function before applying. Previewing unchanged source shows the original assembly and creates no patch unless you explicitly force a rebuild.

For ARM64 ELF64 (Android) or unencrypted ARM64 Mach-O 64 (iOS), open `F5` and choose **Edit pseudocode** (编辑伪代码) or press `Alt+Shift+E`. Edit the signature and body, with optional types, prototypes and `extern` declarations before the function. Signature changes generate an adapter at the old ABI entry. Parameters match by name, then position. Specify arguments explicitly with a leading comment such as `// @args x, 3`. Check the inferred prototype and conversions before applying. Use `Ctrl+F` or 在代码中搜索 to search the source. `Enter` keeps the current indentation and adds four spaces after `{`, while `Ctrl+Enter` compiles a preview.

When changing a return value to an integer constant, the editor tries a whole-function preview if it cannot isolate the return instruction. Check the scope before applying. Equal or shorter replacements that fit the verified contiguous instruction range need no segment name. After saving, `F5` decompiles the patched instructions and rebuilds line mappings. The compiler may remove unused branches and variables. Use `Alt+Shift+E` to reopen your saved source. Decompilation requires the original binary and uses a temporary copy for expanded code. Use `Ctrl+Alt+Z` to review, undo or redo edits. Use `Ctrl+P` to remove a patch or export a copy. Toggle the function sidebar with the arrow in its header or at the window edge, or press `Ctrl+1`.

Simple integer returns or assignments with unique mappings can be patched locally. Other edits use Clang on `PATH` or at the absolute path in `KUNA_CLANG` to compile one C17 translation unit. Define helper functions in the same source and call them from the entry method. Pointers, structs, callbacks, floating-point values, strings and read-only constants are supported. Struct definitions can come from local types, IL2CPP or the current edit. Nonstandard integer widths such as `undefined7` and byte fields such as `v._1_3_` (three bytes at offset 1) are supported. C storage for these integers can include padding. Verify inferred types, layouts and pointer validity before applying.

Call existing functions and bound imports. Open the callee in F5 for its prototype or declare `int helper(int);` before the function. Give a global its type in the globals view or declare `extern int counter;` before using `counter = helper(counter);`. Review direct calls, import slots and data addresses in the preview. Targets of `blr` are determined at runtime. C++-qualified calls retained by the decompiler, such as `std::__1::basic_string::replace(...)`, are lowered to an internal C identifier and resolved against a same-named function in the image. Missing targets are rejected as external references, so no targetless call is emitted.

Add a leading comment such as `// @import libscale.so scale_value` or `// @import @rpath/libscale.dylib scale_value` on iOS, then declare `int scale_value(int);`. Use one line per symbol. The target loader must be able to find the library. ELF needs dynamic and section tables. Mach-O needs supported dyld bindings. ARM64e calls can use existing chained slots with IA or IB keys, address diversity and discriminators. Unknown authentication is rejected.

Each method supports 512 KiB of source, 65,536 instructions, 1 MiB of constants and 1 MiB of writable storage. Shorter replacements use NOP padding. Larger methods share an RX segment whose name you enter manually. New static and global variables use a separate RW segment whose name you enter manually and are private to the patch. Aligned static pointer initializers and `_Thread_local` (or `thread_local`) are supported. Thread storage uses pthread keys and adds system library imports. Keep the library loaded while threads use its data. If Mach-O header space is tight, the exporter tries sectionless segment commands. Edits without additional bindings or pointer relocations can also use zero padding after the last section of `__TEXT` and `__DATA`. The preview identifies this case. When neither option fits, the exporter tries to grow the load command area in 16 KiB pages.

Click 自动布局 in the Mach-O editor to select 强制重建 (force rebuild). Even short replacements then use a new segment. This setting is saved with the method and affects the entire exported copy. The preview shows relocated addresses. The database retains original addresses. Rebuilding removes the stale signature. Universal files must have a unique ARM64 slice. Other slices retain their contents. Unsupported relocations, ambiguous header references and unsupported linker layouts block export. Check entry points, calls and runtime behavior before using a rebuilt copy.

A leading `// @abi int f(int x, ...)` corrects the original entry prototype. When both signatures are variadic, use `va_list`, `va_start`, `va_arg`, `va_copy` and `va_end` to consume the original variable arguments. Use `@args` for fixed parameters. Check argument types and count against the callers. Edited type declarations take precedence. Unknown pointer types can remain opaque. Supply the layout for field access and by-value use. Preprocessing, inline assembly and out-of-range references are unsupported. Export handles the binary only. Packaging and signing are separate.

</details>

## Save and recover projects

**`Ctrl+S` saves your analysis project and leaves the original binary untouched.** The first save usually creates a database next to the original file, such as `app.exe.kdb`. Subsequent saves update the current database. To keep a version you can return to, press `Ctrl+Shift+S` to save a separate copy first.

- **Moving files or switching computers.** Take both the `.kdb` and the original file. The database alone lets you browse cached content. If you reach an uncached function or need to decompile again, press `Ctrl+Shift+L` to relink the original file.
- **Recovering after an unexpected exit.** Press `Ctrl+Alt+R` to see available recovery drafts. Save the recovered project under a new name and check its contents before deciding whether to replace the original database.
- **Sharing results.** Press `Ctrl+Alt+E` to export cached pseudocode. Before sharing an entire `.kdb`, review the code, paths, comments, edit history, AI evidence, and questions in the pending task queue.

## Optional AI assistant

Press `Ctrl+Shift+K` to open chat and enter the model name and full endpoint URL. Kunaui supports the OpenAI Chat Completions and Responses APIs. To try a small question, select a few lines of disassembly, right-click, choose **Ask about selection** (用选区提问), and ask “Which instruction determines the return value?”

**Check the endpoint and what you're sharing before you send.** By default, Kunaui sends your question and up to four recent complete question-and-answer pairs, which may include code you shared earlier. Attachments, code retrieved by the agent, and tool results may also go to the selected service. To work with the selection locally, press `Ctrl+Alt+Shift+E` to preview, copy, or save it as Markdown.

The agent is off by default and starts in read-only mode when enabled. Chat settings provide a thinking toggle and low, medium and high intensity levels. The choice is saved in Kunaui's user state directory and restored on the next launch. Enabled requests carry the selected reasoning effort. The chat footer shows an approximate context token count based on the current prompts, conversation, attachments and draft. You can review, edit, or skip each suggestion. Choose **Allow writes for this turn** (允许本轮写入) to let the agent modify the project directly within the scope you authorize. If the project already has a database, this also saves other pending edits in the workspace. To undo the turn, open **Change history** (修改记录) and choose **Roll back this turn** (回滚这一轮).

<details>
<summary><strong>Connect a model manually or use Magpie</strong></summary>

- **Manual setup.** You can set `KUNA_CHAT_URL`, `KUNA_CHAT_MODEL`, and `KUNA_CHAT_API_KEY` before launching Kunaui. URLs ending in `/responses` use Responses. All others use Chat Completions. Remote services require HTTPS. For a local service, you can use `http://127.0.0.1:11434/v1/chat/completions`. Kunaui sends the key from the environment only when the URL in the interface matches `KUNA_CHAT_URL` exactly.
- **[Magpie](https://github.com/yetone/magpie/blob/main/docs/reference.md#agent-plugins).** From the repository root, run `sh plugins/install.sh` or, on Windows, run `./plugins/install.ps1` in PowerShell. Choose a model for Kunaui on the Agents page and keep the gateway running. Register the plugin again if you move it. Run `magpie kunaui disconnect` to restore your manual settings.

Keep `~/.config/kunaui/magpie.json` private. It may contain a gateway key. After switching models, clear the existing conversation before continuing. Clearing the conversation keeps edits you've already applied.

</details>

<details>
<summary><strong>Analyze several functions with the agent</strong></summary>

Hold `Ctrl` or `Shift` to select multiple functions in the function list, then click **AI** to confirm the selection. You can include up to 8 functions per turn. You can also click **Send to AI** (交给 AI) in the call path window. Press `Ctrl+Alt+Shift+I` to open the evidence panel and click an address to check the original code.

You can queue up to 6 waiting read-only tasks. The `.kdb` omits ordinary chat history, but saving a project preserves the questions, function scope, and model information for unfinished tasks. When you reopen the project, resume the paused queue manually.

</details>

## Connect an MCP client

**Read the open KDB.** Press `Ctrl+Alt+Shift+M` in its window, leave the channel name set to `main`, and start the service. Run `kunaui --mcp` with client arguments `["--mcp"]`. The default connection selects the visible KDB when it connects and sees unsaved annotations. Switching tabs later leaves the client’s selection unchanged. For custom names use `kunaui --mcp-connect NAME`.

**Project tabs.** Click the plus in the project bar or press `Ctrl+Shift+N`, then use `Ctrl+O` to open another KDB. Each project keeps its code tabs, navigation, annotations and chat. Press `Ctrl+Alt+Tab` for the next project, add `Shift` for the previous one, or press `Ctrl+Shift+W` to close a project tab. `Ctrl+T` still duplicates the code tab within a project.

**Compare versions.** The built-in agent can query other open databases in the same process during read-only turns. An external MCP connection can read other KDB tabs in the same window. To include a separate window created with `Ctrl+N`, enable MCP there with a distinct name such as `v2`.

1. Call `list_databases` for names and IDs. ID `0` is the original workspace.
2. Call `compare_databases` with the other ID, for example `{"id":12}`. Page with `offset` and `limit`. `basis` identifies the matching evidence. `unknown` means insufficient code evidence. An unmatched function may have been renamed or moved.
3. Call `select_database` with that ID to query cached analysis in the other window. Use `{"id":0}` to return. Selection lasts for one MCP connection or one agent turn. Other windows disallow edits, navigation and selection sharing through this connection. If a window closes, select again.

**Open a file independently (Windows, macOS, and Linux).** The client starts a separate process with `--mcp`. It opens the file read-only by default and sees only saved changes. You can leave the window service off. In this Windows example, replace both paths with absolute paths on your machine. Escape each backslash as `\\` in JSON.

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

**Connect to an open window (Windows, macOS, and Linux).** Open a project and press `Ctrl+Alt+Shift+M`. Keep **Read-only and navigation** (只读与跳转) selected, click **Start service** (开启服务), then **Copy client configuration** (复制客户端配置). Merge the configuration into your MCP client's settings. To allow edits, choose **Confirm each change** (逐次确认) so you can review each one at the bottom of the workspace.

The service is off by default. It uses a local named pipe on Windows and a Unix domain socket on macOS and Linux. Any process running as the same operating system user can try to connect. Treat the connection name as public. Stopping the service disconnects clients. **Pause navigation** (暂停跳转) blocks only navigation. Clients retain their existing read and edit permissions.

<details>
<summary><strong>Window configuration, selection sharing, and permissions for both modes</strong></summary>

Replace `command` with the absolute path to your executable, such as `"/Applications/Kunaui.app/Contents/MacOS/kunaui"` on macOS or `"C:\\Kunaui\\bin\\kunaui.exe"` on Windows. The connection name `main` must match the name shown in the window, including capitalization.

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

Once connected, select disassembly or pseudocode, right-click, and choose **Share selection with AI** (向 AI 分享选区). `get_shared_selection` reads the last snapshot you explicitly shared. Moving the cursor leaves the snapshot unchanged. Clearing the shared selection or disconnecting removes it. Sharing a selection doesn't restrict what the client can already read.

With `--mcp`, you can add one permission option after the file path in `args`, for example `["--mcp", "/absolute/path/to/project.kdb", "--allow-edits"]`.

| Window permission | Standalone option | Allowed operations |
| --- | --- | --- |
| Read-only and navigation (只读与跳转) | Omit the option | Query and navigate |
| Allow annotations (允许标注) | `--allow-edits` | Also set symbol aliases and address comments |
| Source editing (源码编辑) | `--allow-source` | All annotation operations, plus edits to pseudocode variables, prototypes, and local structure fields |

</details>

<details>
<summary><strong>MCP tools, arguments, and batch editing examples</strong></summary>

The built-in agent and MCP share these read-only tools. Each request accepts up to eight targets and each page contains up to 100 rows. The agent and headless MCP load missing pages on demand. Window connections read cached pages. On `NotCached`, use `navigate` to load the view and retry when `busy` is false. Offline projects can only return saved analysis.

| Tool | Example and result |
|---|---|
| `lookup_funcs` | `{"queries":["main","0x1004"]}` resolves original names, aliases and addresses in order. |
| `list_funcs`, `list_globals` | `{"queries":{"filter":"init*","offset":0,"count":20}}` accepts substrings, `*` and `?`. Pass an array for multiple queries. Follow each `next_offset`. Globals use the `object` view. |
| `imports` | `{"offset":0,"count":20}` reads imports from `object`. Unknown addresses are `null`. |
| `decompile`, `disasm` | `{"addr":"main","offset":0}` reads pseudocode or assembly. Set `max_lines` or `max_instructions` respectively. Pass `cursor.next` as the next `offset`. |
| `xrefs_to`, `callees`, `get_string` | `{"addrs":["0x1000","0x2000"]}` looks up incoming references, unique direct callees or indexed strings. Use the `references`, `calls` and `strings` views respectively. |

Use `resources/list` and `resources/read` to browse `kunaui://project/metadata`, `kunaui://cursor` and `kunaui://types`. `resources/templates/list` offers `kunaui://struct/{name}` for fields. Only window connections expose `kunaui://selection`, which returns the same explicitly shared snapshot as `get_shared_selection`.

| Tool | Usage |
| --- | --- |
| `kunaui_status` | Check the current address, view, function name (`function_name`), one-based pseudocode line number (`selected_line`), cache counts, offline status, and `navigation_paused`. |
| `list_functions`, `list_strings`, `list_annotations` | Pass an optional `query` to filter by function name, string, or annotation text. |
| `list_globals` | Filter data symbols by original name, alias, or declared type. Accepts `query`, `offset`, and `limit`. |
| `list_global_usages` | Pass the global's `address`. Optionally filter `access` by an exact value of `read`, `write`, `read_write`, `address`, or `unknown`. Results are paginated in function address and token order. Each item includes `access`, one-based `line` and `token` positions within the function and line respectively, and the original line in `text`. If the mapping is uncertain, `instruction` is `null`. |
| `set_global_type` | Requires source editing. Pass `address` and `type`, for example `{"address":"0x4000","type":"unsigned int"}`. An empty type string clears the type. Supports `batch_edit` and `undo_edit`. |
| `suggest_prototype` | Pass the callee's entry `address` for a read-only preview of type evidence from cached call sites. Argument `position` starts at 0 and is `null` for the return value. Returns up to 32 rows with up to 4 pieces of evidence per row. Review a nonempty `proposed` value before applying it with `set_prototype`. |
| `get_disassembly`, `get_pseudocode`, `get_xrefs` | Read cached content for an optional `address`. Defaults to the current page address. |
| `navigate` | Pass `address` and optionally set `view` to `assembly`, `pseudocode`, `references`, `hex`, `graph`, `strings`, `calls`, or `object`. An optional `message` of up to 64 characters explains the jump in the window without adding a comment. |
| `rename` | Requires annotation permission. Pass a function entry or global variable `address` and a new `name`. An empty string restores the original name. |
| `set_comment` | Requires annotation permission. Pass `address` and `comment`. By default this replaces the comment. Use `append: true` to append a line or an empty string to clear the comment. |
| `list_variables` | Query a cached function's prototype, edit count, parameters, and local variables by `address`. Defaults to the current address. |
| `list_local_types`, `list_fields` | Use `query` to filter C declarations with the first tool. For the second, set `owner` to a local structure name or typedef. Offsets and sizes are estimates based on the target ABI and are `null` when unknown. |
| `rename_variable`, `set_variable_type` | Require source editing. Pass the function entry `address`, original variable name `variable`, and either a new `name` or a C `type`. |
| `set_prototype` | Requires source editing. Pass the function entry `address` and a `prototype` containing the original function name. The new prototype supersedes earlier parameter edits. |
| `undo_source_edit` | Requires source editing. Pass the function entry `address` to undo that function's most recent variable or prototype edit. |
| `rename_field` | Requires source editing. Pass `owner`, the original field name `field`, and a new `name`. Revalidates all cached functions. |
| `create_struct`, `update_struct` | Require source editing. Pass `name` and `fields` to create a structure or replace all of its fields. Each field needs a `name` and `type`. For arrays, include a positive integer `count`. |
| `batch_edit` | Submit 1–32 edits with the same permissions as individual calls. The workspace updates only if every edit succeeds. |
| `undo_edit` | Pass `{}` to undo the latest MCP edit. An entire batch counts as one undo step. |
| `save_database` | Available only in headless mode with annotation or source editing permission. Pass `{}` to save the modified workspace to its fixed destination. |

Use hexadecimal strings such as `"0x1000"` for addresses. Lists and queries accept a zero-based `offset` and a per-page `limit` (default 50, maximum 100). Continue with `next_offset` until it returns `null`. The `truncated` flag indicates that the original content or an individual result was cut short.

For example, find a function with `list_functions`, then call `navigate` with `{"address":"0x1000","view":"pseudocode"}`. Wait for `busy` in `kunaui_status` to become `false` before calling `get_pseudocode`. If you get `NotCached`, open the corresponding view first.

### Rename symbols and add comments

`kunaui_status` returns `allow_edits`, `allow_source`, and `dirty`. Each line below is an example of the parameters for an MCP `tools/call` request in a session with annotation permission.

```jsonl
{"name":"rename","arguments":{"address":"0x1000","name":"read_status"}}
{"name":"set_comment","arguments":{"address":"0x100c","comment":"Save the status code"}}
{"name":"set_comment","arguments":{"address":"0x100c","comment":"Corresponds to the return value","append":true}}
```

Names can contain up to 128 UTF-8 bytes and must be unique among symbols and free of whitespace. Comments can contain up to 4096 UTF-8 bytes. Attach them to a function entry, global variable, or confirmed instruction address. You can obtain instruction addresses from `get_disassembly` or the pseudocode mapping. Check the results with `list_annotations`. Edits update the workspace and leave the original binary untouched.

- **Connected to the GUI.** The person using the window saves with `Ctrl+S`. To change permissions, stop the service, choose the new permissions, restart the service, and reconnect.
- **Headless mode.** Call `save_database` before disconnecting. If you opened a `.kdb`, this updates that database. If you opened a binary directly, this creates a database by appending `.kdb` to its path. If a database already exists alongside the binary, open that database directly. Kunaui refuses to overwrite a destination that has changed externally. Unsaved edits are lost when the headless process exits.

### Edit pseudocode

Try `kuna/tests/fixtures/got-slot-noreturn/status_x86_64.so`. Use `navigate` to load the pseudocode, wait for analysis to finish, and query the variables. Use the function entry address and exact names from the query results when editing.

```jsonl
{"name":"navigate","arguments":{"address":"0x1000","view":"pseudocode"}}
{"name":"list_variables","arguments":{"address":"0x1000"}}
{"name":"rename_variable","arguments":{"address":"0x1000","variable":"status","name":"result"}}
{"name":"set_variable_type","arguments":{"address":"0x1000","variable":"result","type":"unsigned int"}}
{"name":"set_prototype","arguments":{"address":"0x1000","prototype":"unsigned int joined(int enabled)"}}
{"name":"undo_source_edit","arguments":{"address":"0x1000"}}
```

Kunaui retains up to 64 edits per function. Edits require the original file and update the workspace only after Kuna validates them. The previous result stays in place if the target is ambiguous, validation fails, or navigation cancels the task. An edit leaves your position in the window unchanged. After a successful edit, save to the database as described above.

### Batch edits, structures, and undo

Open `kuna/tests/fixtures/field-offset-pointers/fields_x86_64.so` with **Source editing** permission. Use `navigate` to load the pseudocode at `0x1000`. The following request creates `Pair`, sets a parameter type, and adds a comment.

```json
{
  "name": "batch_edit",
  "arguments": {
    "edits": [
      {"name":"create_struct","arguments":{"name":"Pair","fields":[{"name":"x","type":"int"},{"name":"y","type":"int"}]}},
      {"name":"set_variable_type","arguments":{"address":"0x1000","variable":"a0","type":"Pair *"}},
      {"name":"set_comment","arguments":{"address":"0x1000","comment":"Process coordinates"}}
    ]
  }
}
```

- **Allowed operations.** With annotation permission, you can batch `rename` and `set_comment`. Source editing also allows `create_struct`, `update_struct`, `rename_field`, `rename_variable`, `set_variable_type`, and `set_prototype`. Batches can't contain nested batches, undo, navigation, or save operations. Each request must be smaller than 64 KiB.
- **Order matters.** List edits in execution order. After renaming a variable, use its new name. Submit prototype replacements and parameter changes for the same function in separate batches. Changes to the type library revalidate all cached pseudocode. Offline batches can contain only annotations.
- **Structure fields.** Call `list_fields` with `{"owner":"Pair"}` to check field order. Pass `{"owner":"Pair","field":"y","name":"height"}` to `rename_field` to rename that specific field. `update_struct` takes the full list of fields and removes any you omit. It preserves the enclosing typedef declaration. Each structure supports 1–128 simple fields. For an array, use a declaration such as `{"name":"data","type":"char","count":8}`.
- **Undo history.** `kunaui_status.undo_depth` shows the number of available undo steps, up to 16. `undo_edit` reverts an individual edit or an entire batch. It returns `EditConflict` if the target conflicts with the state left by the edit. Save again after undoing. History disappears when the current window's service or standalone process stops and is never written to `.kdb`.
- **Review activity.** While the service is running, **AI activity** (AI 动态) at the bottom of the workspace shows the latest operation. Expand it to review the last 64 calls, including result counts, edit summaries, or reasons for failure. Click an entry with a purple address to revisit that location without repeating the edit. A purple vertical line marks the most recently targeted instruction or mapped pseudocode line. Debugger markers take precedence.
- **Inspect changes.** Click **Details** (明细) beside an edit to compare the previous and new values. Or expand **AI activity** and click **View changes** (查看变更) to browse the last 16 batches that haven't been undone. Multiple comment writes at the same address appear together. Click a change to jump to the code or open local types. **Copy diff** (复制差异) copies the entire batch. If edits arrive while you're reviewing, click **Latest** (最新) to switch to the new batch.
- **Control access.** **Pause navigation** rejects client `navigate` requests while preserving read and edit permissions. To stop access, click MCP in the status bar and stop the service. **Undo last edit** (撤销上次编辑) reverts only the latest MCP transaction, including the entire batch if applicable. If there's a conflict, Kunaui keeps your local changes.
- **Review failures.** Filter for failed calls under **MCP service → Activity log** (MCP 服务 → 操作记录). The log and its summaries last only for the current service session. Clearing the log leaves edits and undo history intact.

</details>

## FAQ

**How can I tell whether analysis has stalled on a large file?**

Press `Ctrl+Shift+A` to open the task center. Check the current stage, elapsed time, and any failure details. You can retry failed tasks and adjust the function page cache budget here. The budget covers only function pages that Kunaui can reload. Total process memory also includes indexes, open views, and unsaved edits.

**Why aren't the two code panes scrolling together?**

Check that both panes belong to the same sync group, then use `Ctrl+Alt+S` to make sure global synchronization is enabled. Some pseudocode lines map to multiple instructions. Press `[` or `]` to move between their addresses.

**How do I change code fonts or keyboard shortcuts?**

Press `Ctrl+,` to open options. Under **Fonts** (字体), set the font, size, and letter spacing separately for disassembly and pseudocode. Spacing ranges from 0 to 3 pt in 0.5 pt steps and defaults to 1 pt for pseudocode and 0 pt for disassembly. Press `Ctrl+Alt+U` to preview and apply font changes directly. Under **Keyboard shortcuts** (快捷键), search for a command and change its binding. If Chinese characters appear as boxes on Linux, install a font that supports Chinese.

**How do I report a problem?**

Open a [GitHub issue](https://github.com/kunaui/kunaui/issues) with your operating system, CPU architecture, file format, steps to reproduce, and expected result. If you can reproduce the problem with the built-in sample, include the function name or address. Redact private paths, code, and keys from screenshots and logs before posting.

## License

Kunaui is licensed under the [AGPL 3.0](LICENSE.txt). The desktop interface uses [nanoui](https://github.com/justrach/nanoui). The bundled [Kuna](kuna/) engine is based on [upstream revision 77ffa37c](https://github.com/Noelo-Lab/kuna/tree/77ffa37c361197323dd945f7f3e71496d259beaa), with changes for Kunaui to the static library entry point, file structure, class information, call graph, and string index. When distributing binaries that include the engine, include [Kuna's Apache 2.0 license](kuna/LICENSE) and [third-party notices](kuna/NOTICE).
