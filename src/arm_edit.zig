const std = @import("std");
const ui = @import("nanoui").ui;
const kuna = @import("kuna.zig");
const patch = @import("arm_patch.zig");
const assembler = @import("arm_assemble.zig");
const W = @import("workspace.zig").Workspace;
const C = ui.Context;
const v = @import("style.zig");

pub const State = struct {
    line: @import("arm_inline.zig").State = .{},
    expression: @import("pseudo_patch.zig").State = .{},
    source: ?patch.Original = null,
    patches: @import("arm_changes.zig").Store = .{},
    segment: @import("segment_form.zig").Form = .{},
    segment_address: u64 = 0,
    segment_offset: u64 = 0,
    text_padding: bool = false,
    shift: u64 = 0,
    written: ui.TextBuffer = .{},
    cursor: usize = 0,
    reveal: bool = false,
    confirming: bool = false,
    original: ui.TextBuffer = .{},
    path: ui.TextBuffer = .{},
    job: ?*patch.Job = null,
    preview: ?patch.Preview = null,
    diagnostic: assembler.Diagnostic = .{},

    pub fn cancel(s: *State) void {
        if (s.job) |job| job.destroy();
        s.job = null;
    }

    pub fn deinit(s: *State, a: std.mem.Allocator) void {
        s.cancel();
        s.line.input.deinit();
        s.expression.deinit();
        s.patches.deinit(a);
        s.segment.deinit();
        s.written.deinit();
        s.original.deinit();
        s.path.deinit();
        s.* = .{};
    }

    pub fn instructionText(s: *State, ins: kuna.Instruction) []const u8 {
        s.original.set(ins.mnemonic);
        if (ins.operands.len > 0) {
            _ = s.original.insert(s.original.text().len, " ");
            _ = s.original.insert(s.original.text().len, ins.operands);
        }
        return if (s.patches.find(ins.address)) |p| p.text else s.original.text();
    }

    fn sync(s: *State, w: *W, c: *C) void {
        const job = s.job orelse return;
        if (!job.ready.load(.acquire) or w.database != null) return c.frameIn(0.03);
        s.job = null;
        defer job.destroy();
        c.changed = true;
        job.finish() catch |err| {
            s.diagnostic = job.diagnostic;
            w.dialog_error = message(err);
            return;
        };
        if (job.destination) |path| {
            s.written.set(path);
            s.segment_address = job.segment_address;
            s.segment_offset = job.segment_offset;
            s.text_padding = job.text_padding;
            s.shift = job.shift;
            if (job.shift != 0) w.output.add(w, false, "已重建 Mach-O · 地址 +0x{x} · 原签名已移除", .{job.shift});
            if (job.text_padding) {
                w.output.add(w, false, "已写入 {d} 条补丁，复用 __TEXT 填充 · VA 0x{x} · {s}", .{ job.batch.len, job.segment_address, path });
            } else if (job.addition) |spec| {
                w.output.add(w, false, "已写入 {d} 条补丁和新段 {s} · VA 0x{x} · {d} B · {s}", .{ job.batch.len, spec.name, job.segment_address, spec.size, path });
            } else w.output.add(w, false, "已写入 {d} 条汇编补丁 · {s}", .{ job.batch.len, path });
            return;
        }
        if (job.index != null and w.bytes.index == null) {
            w.bytes.index = job.index;
            job.index = null;
        }
        s.preview = .{ .offset = job.offset.?, .after = job.after };
        if (std.mem.eql(u8, &s.source.?.before, &job.after)) w.dialog_error = message(error.NoChange);
    }

    fn start(s: *State, w: *W, c: *C, save: bool) void {
        w.dialog_error = null;
        s.diagnostic.len = 0;
        c.changed = true;
        const a = w.engine.gpa;
        const io = w.engine.io;
        const src = patch.Source.from(w.inventory.?) orelse {
            w.dialog_error = "缺少原文件指纹，请重新打开原文件。";
            return;
        };
        if (save) s.written.clear() else s.preview = null;
        const pending = if (save)
            patch.Job.save(a, io, src, s.patches.rows.items, s.path.text(), s.segment.spec() catch |err| {
                w.dialog_error = message(err);
                return;
            })
        else
            patch.Job.preview(a, io, src, s.source.?, w.input.text(), w.bytes.index);
        s.job = pending catch |err| {
            w.dialog_error = message(err);
            return;
        };
        c.frameIn(0.03);
    }
};

pub fn message(err: anyerror) []const u8 {
    return switch (err) {
        error.NoAssembler => "未找到 llvm-mc，请安装 LLVM，或将 KUNA_LLVM_MC 设为绝对路径。Finder 启动时也会检查 Homebrew LLVM。",
        error.InvalidInstruction => "请输入一条 ARM64 指令，不支持标签、注释和汇编指令以外的语句。",
        error.InstructionTooLong => "指令最多 256 字节。",
        error.InvalidTarget => "请用数字填写目标虚拟地址，例如 b 0x100004000。",
        error.UnalignedTarget => "跳转目标需按 4 字节对齐，ADRP 需按 4 KiB 对齐。",
        error.TargetOutOfRange => "目标地址超出该指令的寻址范围。",
        error.AssemblyFailed => "无法汇编，请检查指令与操作数。",
        error.NoEncoding => "需要一条可直接编码的 4 字节指令，不支持符号重定位。",
        error.NoChange => "编码与原指令相同，请修改指令。",
        error.NoMappedRanges, error.UnmappedInstruction => "找不到完整的 4 字节文件映射，无法修改。",
        error.AmbiguousMapping => "该地址对应多个文件位置，无法安全修改。",
        error.MappingChanged => "文件偏移与原文件映射不一致，未写出副本。",
        error.OverlappingPatches => "补丁与其他补丁或新段涉及的文件区域重叠。",
        error.SegmentConflict => "伪代码补丁共用一个可执行段，请取消额外的数据段。",
        error.EncryptedBinary => "无法修改加密的 Mach-O 文件。",
        error.UnsupportedRebuild => "此 Mach-O 的重定位或元数据不支持安全重建，未写出副本。",
        error.AmbiguousHeaderReference => "无法确定 ARM64 指令引用的是文件头还是代码，已停止重建。",
        error.InvalidSegmentName => "段名限 1–8 个英文字母、数字、下划线或点。",
        error.InvalidSegmentSize => "段大小为 1–67108864 字节，支持十进制或 0x 十六进制。",
        error.NoHeaderSpace => "文件头没有足够的空闲空间容纳新段，未写出副本。",
        error.InvalidBinary => "文件结构无效，无法安全添加新段。",
        error.UnsupportedFormat => "当前文件布局不支持添加新段。支持小端 ELF64、单架构 Mach-O 64 和 PE。",
        error.DuplicateSegment => "已有同名段或节，请修改段名。",
        error.AddressOverflow => "新段超出当前文件格式可表示的范围。",
        error.SourceChanged => "原文件与分析结果不一致，请重新打开原文件。",
        error.InvalidDestination => "请填写新文件路径，不能使用数据库扩展名。",
        error.PathAlreadyExists => "目标已存在，请选择新的文件名。",
        error.AccessDenied, error.PermissionDenied => "无法读写文件，请检查文件和目录权限。",
        error.FileNotFound => "找不到原文件或目标目录，请检查路径。",
        error.NoSpaceLeft => "目标磁盘空间不足。",
        error.Timeout => "操作超时，请重试。",
        else => @errorName(err),
    };
}

pub fn selected(w: *const W) ?kuna.Instruction {
    if (w.offline or w.database != null or w.loading == .functions or w.inventory == null) return null;
    if (w.current.kind != .assembly and w.current.kind != .graph and w.current.kind != .pseudocode) return null;
    const obj = (w.cached(.object) orelse return null).object orelse return null;
    if (!std.ascii.eqlIgnoreCase(obj.arch, "aarch64") and !std.ascii.eqlIgnoreCase(obj.arch, "arm64")) return null;
    if (!std.ascii.eqlIgnoreCase(obj.format, "elf") and !std.ascii.eqlIgnoreCase(obj.format, "macho")) return null;
    const page = w.originalPage(.assembly) orelse return null;
    const ins = page.instructions[page.instructionAt(w.selected_address) orelse return null];
    if (ins.address != w.selected_address or ins.address % 4 != 0 or ins.bytes.len != 8) return null;
    if (w.arm_edit.patches.find(ins.address)) |p| if (p.region != null) return null;
    return ins;
}

pub fn eligible(w: *const W) bool {
    return selected(w) != null;
}

pub fn open(w: *W) void {
    const s = &w.arm_edit;
    s.cancel();
    s.source = null;
    s.preview = null;
    s.diagnostic.len = 0;
    w.dialog_error = "请选择一条已分析的 ARM64 指令。";
    const ins = selected(w) orelse return;
    var bytes: assembler.Bytes = undefined;
    _ = std.fmt.hexToBytes(&bytes, ins.bytes) catch return;
    w.dialog_error = "缺少原文件指纹，请重新打开原文件。";
    _ = patch.Source.from(w.inventory.?) orelse return;
    s.source = .{ .address = ins.address, .before = bytes };
    selectInput(w, s.instructionText(ins));
    w.dialog_error = null;
}

fn selectInput(w: *W, text: []const u8) void {
    w.input.set(text);
    w.input.focus();
    w.input.want_selection = .{ 0, w.input.text().len };
}

pub fn previewLine(w: *W, c: *C, text: []const u8) void {
    w.openDialog(.arm_edit);
    if (w.dialog != .arm_edit or w.arm_edit.source == null) return;
    selectInput(w, text);
    w.arm_edit.start(w, c, false);
}

pub fn openList(w: *W) void {
    const s = &w.arm_edit;
    s.cancel();
    s.confirming = false;
    s.reveal = true;
    if (s.path.text().len == 0) {
        s.path.set(w.inventory.?.request.path);
        _ = s.path.insert(s.path.text().len, ".patched");
    }
}

fn bytesText(c: *C, b: assembler.Bytes) []const u8 {
    return c.print("{X:0>2} {X:0>2} {X:0>2} {X:0>2}", .{ b[0], b[1], b[2], b[3] });
}

pub fn view(w: *W, c: *C) void {
    const s = &w.arm_edit;
    s.sync(w, c);
    if (w.dialog != .arm_edit) return;
    const src = s.source orelse return v.text(c, w.dialog_error.?, 13, v.gold);
    const narrow = c.size.w < 540;
    if (w.database != null) return v.text(c, "正在保存数据库…", 14, v.muted);
    const existing = s.patches.find(src.address);
    {
        const header = ui.div(c).row().wFull().itemsCenter().gap(12).clip();
        defer header.end();
        v.mono(c, c.print("0x{x}", .{src.address}), 14, v.blue);
        v.mono(c, s.original.text(), 13, v.muted);
    }
    {
        const row = ui.div(c).row().wFull().itemsCenter().gap(10);
        defer row.end();
        v.mono(c, bytesText(c, src.before), 14, v.ink);
        v.text(c, "→", 15, v.muted);
        v.mono(c, if (s.preview) |p| bytesText(c, p.after) else "-- -- -- --", 14, v.mint);
        if (!narrow) if (s.preview) |p| {
            v.space(c);
            v.text(c, c.print("文件偏移 0x{x}", .{p.offset}), 12, v.muted);
        };
    }
    {
        const bar = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer bar.end();
        const field = ui.div(c).row().w(0).grow();
        const entry = ui.textField(c, &w.input, .{ .mono = true, .width = .fill, .placeholder = "mov w0, #1" });
        field.end();
        if (entry.changed) {
            s.cancel();
            s.preview = null;
            s.diagnostic.len = 0;
            w.dialog_error = null;
        }
        if (s.job != null) {
            if (v.button(c, "", "停止", "", false)) s.cancel();
        } else if (v.button(c, "", "预览", if (narrow) "" else "Enter", s.preview == null) or entry.submitted) {
            s.start(w, c, false);
        }
    }
    v.text(c, "仅替换 4 字节，分支和 ADR/ADRP 输入目标虚拟地址。", 12, v.muted);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const name = @import("recent.zig").suggest(w, &buf);
    const hint: []const u8 = if (s.job != null) "正在核对原始指令…" else if (name.len == 0) "请先使用「数据库另存为」选择保存位置。" else c.print("{s}自动保存到 {s}，原文件不变。", .{ if (existing != null) "替换此地址的补丁并" else "应用后", std.fs.path.basename(name) });
    const err = if (s.diagnostic.len > 0) s.diagnostic.text() else w.dialog_error;
    ui.text(c, err orelse hint, .{ .size = 13, .color = if (err != null) v.gold else v.muted, .wrap = true });
    v.space(c);
    const footer = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer footer.end();
    const ready = s.preview != null and !std.mem.eql(u8, &src.before, &s.preview.?.after);
    v.space(c);
    if (v.button(c, "", "取消", "", false)) return w.dismiss(c);
    if (ready and v.button(c, "", "应用", "", true)) {
        const p = s.preview.?;
        s.patches.save(w, src.address, .{ .address = src.address, .offset = p.offset, .before = src.before, .after = p.after, .text = std.mem.trim(u8, w.input.text(), " \t") });
    }
}

fn showRows(w: *W, c: *C, narrow: bool) bool {
    const s = &w.arm_edit;
    const entries = s.patches.rows.items;
    const body = ui.div(c).column().wFull().h(68).grow().rounded(5).border(v.border).bg(v.bg).clip();
    defer body.end();
    const height = 56;
    var scroll: ?f32 = null;
    if (s.reveal) {
        if (body.interaction().rect) |r| {
            const y = @as(f32, @floatFromInt(s.cursor)) * height;
            const top = ui.scrollOffset(c, c.peekId(null), .y);
            if (y < top or y + height > top + r.h) scroll = @max(0, y - (r.h - height) * 0.5);
            s.reveal = false;
        } else c.frameIn(0);
    }
    var rows = ui.list(c, .{ .count = entries.len, .row_height = height, .scroll_to = scroll });
    defer rows.end();
    while (rows.next()) |i| {
        const p = entries[i];
        const active = i == s.cursor;
        ui.keyInt(c, p.address);
        const row = ui.div(c).column().wFull().h(height).px(12).py(7).gap(4).bg(if (active) v.selected else v.bg).hover(if (active) v.selected else v.hover).control().clip();
        defer row.end();
        const header = ui.div(c).row().wFull().itemsCenter().gap(12).clip();
        v.mono(c, c.print("0x{x:0>8}", .{p.address}), 13, if (active) v.accent else v.muted);
        const label = if (p.region) |r| if (r.method) |m| std.mem.sliceTo(std.mem.trimStart(u8, m.code, " \r\n\t"), '\n') else p.text else p.text;
        ui.text(c, label, .{ .mono = true, .color = v.ink, .size = 14, .truncate = .ellipsis });
        if (!narrow) {
            v.space(c);
            v.mono(c, c.print("+0x{x}", .{p.offset}), 12, v.faint);
        }
        header.end();
        const bytes = ui.div(c).row().wFull().gap(10).itemsCenter();
        v.mono(c, bytesText(c, p.before), 12, v.muted);
        v.text(c, "→", 12, v.faint);
        v.mono(c, bytesText(c, p.after), 12, v.mint);
        if (p.region) |r| v.text(c, if (r.moved()) r.name else c.print("{d} B 原地", .{p.size()}), 12, v.gold);
        bytes.end();
        if (row.clicked()) {
            s.confirming = false;
            s.cursor = i;
            c.focusId(0);
            c.changed = true;
            if (c.input.click_count == 2) return true;
        }
    }
    return false;
}

fn jump(w: *W, c: *C, p: patch.Entry) void {
    w.dismiss(c);
    w.openAt(p.address, .assembly);
}

fn editRow(w: *W, p: patch.Entry) void {
    const s = &w.arm_edit;
    s.source = .{ .address = p.address, .before = p.before };
    s.original.set("已保存的补丁");
    s.diagnostic.len = 0;
    s.preview = null;
    w.dialog_error = null;
    w.dialog = .arm_edit;
    selectInput(w, p.text);
}

pub fn list(w: *W, c: *C) void {
    const s = &w.arm_edit;
    s.sync(w, c);
    const entries = s.patches.rows.items;
    const narrow = c.size.w < 590;
    if (w.database != null) return v.text(c, "正在保存数据库…", 14, v.muted);
    if (s.job != null) {
        v.text(c, "正在校验原文件并写入二进制副本…", 14, v.ink);
        v.text(c, s.path.text(), 12, v.muted);
        if (v.button(c, "", "停止", "", false)) s.cancel();
        return;
    }
    const heading = ui.div(c).row().wFull().itemsCenter().gap(10).clip();
    var total: u64 = 0;
    for (entries) |e| total += e.size();
    v.text(c, c.print("{d} 条补丁 · {d} 字节", .{ entries.len, total }), 13, v.ink);
    v.space(c);
    v.text(c, if (w.offline) "离线" else std.fs.path.basename(w.inventory.?.request.path), 12, v.muted);
    heading.end();
    if (entries.len == 0) {
        const empty = ui.div(c).column().wFull().grow().center().gap(10).rounded(8).border(v.border).bg(v.bg);
        v.text(c, "当前项目没有指令补丁", 14, v.muted);
        const edit = eligible(w) and v.button(c, "pencil", "编辑当前指令", "", false);
        empty.end();
        if (edit) return w.openDialog(.arm_edit);
    } else if (patchRows(w, c, narrow)) return;
    output(w, c, narrow);
}

fn patchRows(w: *W, c: *C, narrow: bool) bool {
    const s = &w.arm_edit;
    const entries = s.patches.rows.items;
    const typing = (c.focus != 0 and c.focus == s.path.last_id) or s.segment.editing(c);
    if (!typing and !s.confirming) {
        const up = c.shortcut(.{ .key = ui.Shortcut.up }) or c.input.key == .up;
        const down = c.shortcut(.{ .key = ui.Shortcut.down }) or c.input.key == .down;
        if (up or down) {
            s.cursor = if (up) s.cursor -| 1 else @min(entries.len - 1, s.cursor + 1);
            s.reveal = true;
            c.changed = true;
        }
        if (c.input.key == .enter or c.shortcut(.{ .key = ui.Shortcut.enter })) {
            jump(w, c, entries[s.cursor]);
            return true;
        }
    }
    if (showRows(w, c, narrow)) {
        jump(w, c, entries[s.cursor]);
        return true;
    }
    const p = entries[s.cursor];
    if (s.confirming) {
        v.text(c, c.print("从数据库移除 0x{x} 的补丁？", .{p.address}), 13, v.ink);
        if (w.dialog_error) |err| v.text(c, err, 12, v.gold);
        const bar = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer bar.end();
        v.space(c);
        if (v.button(c, "", "取消", "", false)) s.confirming = false;
        if (v.button(c, "", "确认移除", "", true)) {
            s.patches.save(w, p.address, null);
            if (w.database != null) s.confirming = false;
        }
        return true;
    }
    {
        const actions = ui.div(c).row().wFull().itemsCenter().gap(8);
        defer actions.end();
        if (v.button(c, "", "跳转", if (narrow) "" else "Enter", false)) {
            jump(w, c, p);
            return true;
        }
        if (p.region == null and !w.offline and v.button(c, "", "重新编辑", "", false)) {
            editRow(w, p);
            return true;
        }
        if (v.button(c, "", "移除", "", false)) {
            s.confirming = true;
            w.dialog_error = null;
        }
        v.space(c);
        if (!narrow) v.text(c, "双击定位到原始指令", 12, v.faint);
    }
    return false;
}

fn output(w: *W, c: *C, narrow: bool) void {
    const s = &w.arm_edit;
    if (w.offline) return v.text(c, "请重新关联原文件后再写入二进制。", 13, v.gold);
    const code = @import("arm_region.zig").addition(s.patches.rows.items) catch unreachable;
    if (code) |spec| {
        v.text(c, c.print("{s} · RX · {d} 字节 · 伪代码补丁", .{ if (s.text_padding and s.written.text().len != 0) "__TEXT" else spec.name, spec.size }), 13, v.mint);
        if (s.segment.enabled) {
            v.text(c, "本次写入只能创建一个段。", 13, v.gold);
            if (v.button(c, "", "取消额外的数据段", "", false)) s.segment.enabled = false;
            return;
        }
    } else if (s.segment.view(c, narrow)) {
        w.dialog_error = null;
        s.written.clear();
    }
    v.text(c, "二进制副本路径", 13, v.ink);
    if (ui.textField(c, &s.path, .{ .width = .fill, .mono = true, .placeholder = "新文件路径" }).changed) {
        w.dialog_error = null;
        s.written.clear();
    }
    if (w.dialog_error) |err| {
        ui.text(c, err, .{ .size = 13, .color = v.gold, .wrap = true });
    } else if (s.written.text().len > 0) {
        const result = if (s.shift != 0) c.print("已重建 Mach-O · 地址 +0x{x} · 新段 VA 0x{x}", .{ s.shift, s.segment_address }) else if (s.text_padding) c.print("复用 __TEXT 填充 · VA 0x{x} · 文件偏移 0x{x}", .{ s.segment_address, s.segment_offset }) else if (code != null or s.segment.enabled) c.print("新段 {s} · VA 0x{x} · 文件偏移 0x{x}", .{ if (code) |spec| spec.name else s.segment.name.text(), s.segment_address, s.segment_offset }) else "已写入全部补丁，原文件保持不变。";
        ui.text(c, result, .{ .size = 13, .color = v.mint, .wrap = true });
    } else {
        ui.text(c, "只写新文件，原文件不变。副本的原代码签名将失效。", .{ .size = 12, .color = v.muted, .wrap = true });
    }
    const bar = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer bar.end();
    v.space(c);
    if (v.button(c, "", "关闭", "", false)) return w.dismiss(c);
    if (s.written.text().len > 0) {
        if (v.button(c, "", "打开副本", "", true)) {
            w.dismiss(c);
            w.open(s.written.text());
        }
    } else if (s.segment.enabled or s.patches.rows.items.len != 0) {
        if (v.button(c, "", "写入二进制", "", true)) s.start(w, c, true);
    } else v.text(c, "请添加补丁或创建新段", 12, v.muted);
}
