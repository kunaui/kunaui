use super::{Base, Image, Item, Pointer, Span, Table, Tables, MAX_NAME, MAX_RELOCS, MAX_SCAN_BYTES, MAX_SLOTS};
use kuna_analysis::analyzers::demangle::demangle_typeinfo_name;
use kuna_analysis::analyzers::rtti::kuna_itaniumrtti::Flavor;
use object::{
    elf, Architecture, File, Object, ObjectSection, ObjectSymbol, ObjectSymbolTable, Relocation,
    RelocationFlags, RelocationKind, RelocationTarget, SymbolKind,
};
use std::collections::{BTreeMap, HashMap};

pub(super) fn evidence(item: &Item<'_>) -> bool {
    item.name.starts_with("_ZTV") || item.name.starts_with("_ZTI")
}

fn abi_vtable(name: &str) -> Option<Flavor> {
    match name.strip_prefix("_ZTVN10__cxxabiv1")?.split('@').next()? {
        "17__class_type_infoE" => Some(Flavor::Class),
        "20__si_class_type_infoE" => Some(Flavor::SiClass),
        "21__vmi_class_type_infoE" => Some(Flavor::VmiClass),
        _ => None,
    }
}

fn relative(arch: Architecture, rel: &Relocation) -> bool {
    let RelocationFlags::Elf { r_type } = rel.flags() else { return false };
    r_type == match arch {
        Architecture::X86_64 | Architecture::X86_64_X32 => elf::R_X86_64_RELATIVE,
        Architecture::I386 => elf::R_386_RELATIVE,
        Architecture::Aarch64 => elf::R_AARCH64_RELATIVE,
        Architecture::Arm => elf::R_ARM_RELATIVE,
        Architecture::Riscv32 | Architecture::Riscv64 => elf::R_RISCV_RELATIVE,
        Architecture::PowerPc => elf::R_PPC_RELATIVE,
        Architecture::S390x => elf::R_390_RELATIVE,
        _ => return false,
    }
}

fn section_base(image: &Image<'_>, index: usize) -> Option<u64> {
    let rows = &image.sections.rows;
    rows[rows.binary_search_by_key(&index, |s| s.index).ok()?].row.address
}

fn fixup<'a>(
    image: &mut Image<'a>,
    arch: Architecture,
    symbols: &impl ObjectSymbolTable<'a>,
    at: u64,
    rel: Relocation,
) {
    let width = image.width();
    let rebase = relative(arch, &rel);
    if !rebase && (rel.kind() != RelocationKind::Absolute || rel.size() != (8 * width) as u8) {
        return;
    }
    let Some(raw) = image.raw(at) else { return };
    let addend = if rel.has_implicit_addend() { raw } else { rel.addend() as u64 };
    let mask = if width == 4 { u32::MAX as u64 } else { u64::MAX };
    let pointer = if rebase {
        // 链接映像使用原虚拟地址。REL 和已就地填好的 RELA 无需再建索引。
        if raw == addend & mask {
            return;
        }
        Pointer { value: Some(addend & mask), symbol: "", function: false }
    } else {
        let RelocationTarget::Symbol(index) = rel.target() else { return };
        let Ok(symbol) = symbols.symbol_by_index(index) else { return };
        let name = symbol.name().unwrap_or("");
        let base = if symbol.is_undefined() {
            None
        } else if image.sections.synthetic {
            symbol.section_index().and_then(|i| section_base(image, i.0))
                .and_then(|base| base.checked_add(symbol.address()))
        } else {
            Some(symbol.address())
        };
        let function = symbol.kind() == SymbolKind::Text
            || matches!(name, "__cxa_pure_virtual" | "__cxa_deleted_virtual")
            || (symbol.kind() == SymbolKind::Unknown && name.starts_with("_ZN"));
        let expected = if abi_vtable(name).is_some() { 2 * width } else { 0 };
        Pointer {
            value: base.map(|s| s.wrapping_add(addend) & mask),
            symbol: if addend == expected { name } else { "" },
            function,
        }
    };
    image.relocations.insert(at, pointer);
}

pub(super) fn relocate<'a>(file: &File<'a>, image: &mut Image<'a>) {
    let arch = file.architecture();
    if image.sections.synthetic {
        let Some(symbols) = file.symbol_table() else { return };
        let mut remaining = MAX_RELOCS;
        for section in file.sections() {
            let Some(base) = section_base(image, section.index().0) else { continue };
            if image.span(base).is_none() {
                continue;
            }
            for (offset, rel) in section.relocations().take(remaining) {
                if let Some(at) = base.checked_add(offset).filter(|_| offset < section.size()) {
                    fixup(image, arch, &symbols, at, rel);
                }
                remaining -= 1;
            }
            if remaining == 0 { break }
        }
    } else if let (Some(relocs), Some(symbols)) =
        (file.dynamic_relocations(), file.dynamic_symbol_table())
    {
        for (at, rel) in relocs.take(MAX_RELOCS) {
            fixup(image, arch, &symbols, at, rel);
        }
    }
}

#[derive(Default)]
struct Classes<'a> {
    groups: BTreeMap<u64, (&'a str, u64)>,
    types: HashMap<u64, &'a str>,
    abi: HashMap<u64, Flavor>,
    imported_types: bool,
}

impl<'a> Classes<'a> {
    fn new(image: &Image<'a>) -> Self {
        let mut classes = Self::default();
        let exports = if image.macho { image.inventory.exports.as_slice() } else { &[] };
        for symbol in exports.iter().chain(&image.inventory.symbols) {
            let Some(va) = symbol.address else { continue };
            let name = image.symbol_name(&symbol.name);
            if let Some(flavor) = abi_vtable(name) {
                if let Some(address) = va.checked_add(2 * image.width()) {
                    classes.abi.insert(address, flavor);
                }
            } else if let Some(class) = name.strip_prefix("_ZTI") {
                classes.types.insert(va, class);
            } else if let Some(class) = name.strip_prefix("_ZTV") {
                classes.groups.insert(va, (class, symbol.size));
            }
        }
        // 去符号映像仍可由 __class_type_info 等运行库虚表的重定位确定 RTTI。
        for (&at, ptr) in &image.relocations {
            if abi_vtable(ptr.symbol).is_some() {
                if let Some(name) = type_name(image, at) {
                    classes.types.insert(at, name);
                }
            } else if ptr.symbol.starts_with("_ZTI") {
                classes.imported_types = true;
            }
        }
        classes
    }

    fn resolve(&self, image: &Image<'a>, ptr: Pointer<'a>) -> Option<&'a str> {
        if let Some(name) = ptr.symbol.strip_prefix("_ZTI") {
            return Some(name);
        }
        let at = ptr.value.filter(|v| *v != 0)?;
        if let Some(&name) = self.types.get(&at) {
            return Some(name);
        }
        if !self.abi.is_empty() && self.abi.contains_key(&image.pointer(at)?.value?) {
            return type_name(image, at);
        }
        None
    }

    fn bases(&self, image: &Image<'a>, id: u64, reads: &mut usize) -> Option<Vec<Base>> {
        let runtime = image.pointer(id)?;
        let flavor = abi_vtable(runtime.symbol).or_else(|| self.abi.get(&runtime.value?).copied())?;
        let width = image.width();
        let span = image.span(id)?;
        let body = span.from(id)?.get(2 * width as usize..)?;
        let base = |at, offset, is_virtual| {
            let ptr = image.in_span(span, at);
            if ptr.value == Some(id) || ptr.value == Some(0) { return None }
            let name = class_name(self.resolve(image, ptr)?)?;
            Some(Base { name, rtti: ptr.value, offset, is_virtual })
        };
        match flavor {
            Flavor::Class => None,
            Flavor::SiClass => {
                body.get(..width as usize)?;
                super::reserve_bases(reads, 1)?;
                Some(vec![base(id + 2 * width, Some(0), false)?])
            }
            Flavor::VmiClass => {
                let count = image.refs.read_u32(body.get(4..8)?) as usize;
                if !(1..=1024).contains(&count) { return None }
                let stride = 2 * width as usize;
                let entries = body.get(8..8 + stride * count)?;
                super::reserve_bases(reads, count)?;
                let mut bases = Vec::with_capacity(count);
                for (i, entry) in entries.chunks_exact(stride).enumerate() {
                    let at = id + 2 * width + 8 + i as u64 * 2 * width;
                    let raw = image.refs.read_ptr(&entry[width as usize..]);
                    let flags = if width == 4 { raw as i32 as i64 } else { raw as i64 };
                    if flags & 0xfc != 0 || image.relocations.contains_key(&(at + width)) {
                        return None;
                    }
                    // 虚基的高位是虚表内的索引偏移，不能作为对象内偏移。
                    let is_virtual = flags & 1 != 0;
                    bases.push(base(at, (!is_virtual).then_some(flags >> 8), is_virtual)?);
                }
                Some(bases)
            }
        }
    }
}

fn type_name<'a>(image: &Image<'a>, at: u64) -> Option<&'a str> {
    let pointer = image.pointer(at.checked_add(image.width())?)?;
    if let Some(name) = pointer.symbol.strip_prefix("_ZTS") {
        return Some(name);
    }
    let mut addr = pointer.value?;
    // Apple libc++ 在 64 位类型名指针的最高位标记非唯一 RTTI。
    if image.macho && image.width() == 8 {
        addr &= !(1 << 63);
    }
    let bytes = image.span(addr)?.from(addr)?;
    let len = bytes.iter().take(MAX_NAME).position(|&b| b == 0)?;
    std::str::from_utf8(&bytes[..len]).ok().filter(|name| !name.is_empty())
}

fn class_name(mangled: &str) -> Option<String> {
    let spelling = mangled.strip_prefix('*').unwrap_or(mangled);
    if mangled.len() > MAX_NAME
        || !matches!(spelling.as_bytes().first(), Some(b'1'..=b'9' | b'N' | b'S' | b'Z'))
    {
        return None;
    }
    demangle_typeinfo_name(mangled).filter(|name| name.len() <= MAX_NAME)
}

// _ZTV 指向整组起点。虚基偏移可能在主表前，次表也有独立的表头。
fn scan(
    image: &Image<'_>,
    classes: &Classes<'_>,
    tables: &mut Tables,
    span: Span<'_>,
    start: u64,
    end: u64,
    group: Option<&str>,
) {
    let width = image.width();
    let mut at = start;
    let mut primary = false;
    while end.saturating_sub(at) >= 3 * width && !tables.full() {
        let header = at;
        at += width;
        let raw = image.refs.read_ptr(&span.bytes[(header - span.base) as usize..]);
        let top = if width == 4 { raw as i32 as i64 } else { raw as i64 };
        if !(-0x0100_0000..=0).contains(&top) || image.relocations.contains_key(&header) {
            continue;
        }
        let ptr = image.in_span(span, at);
        let address = at + width;
        let name = if let Some(class) = group {
            if (primary && top == 0) || (!primary && top != 0) { continue }
            // 禁用 RTTI 时，只有具名虚表范围内的零指针才是有效证据。
            if ptr.value != Some(0) {
                let resolved = classes.resolve(image, ptr);
                // 无长度的具名组后可能紧跟另一个去符号类的次表。
                if resolved.is_none() || image.macho {
                    let decoded = resolved.or_else(|| type_name(image, ptr.value?)).and_then(class_name);
                    if decoded.as_deref() != Some(class) { continue }
                }
            }
            if ptr.value == Some(0) && image.in_span(span, address).value == Some(0) {
                // 无 RTTI 的抽象类也可能以两个空析构槽开头。
                if end - address < 3 * width
                    || image.in_span(span, address + width).value != Some(0)
                    || image.in_span(span, address + 2 * width).symbol != "__cxa_pure_virtual"
                {
                    continue;
                }
            }
            class.to_owned()
        } else {
            let Some(mangled) = classes.resolve(image, ptr) else { continue };
            if tables.rows.contains_key(&address) { continue }
            let Some(name) = class_name(mangled) else { continue };
            name
        };
        let type_id = ptr.value.filter(|&a| a != 0);
        let table = Table {
            name,
            address,
            abi: "Itanium",
            offset: Some(top),
            rtti: type_id,
            type_id,
            bases: Vec::new(),
            slots: Vec::new(),
        };
        tables.add(image, table, end, |reads| classes.bases(image, type_id?, reads));
        if let Some(row) = tables.rows.get(&address) {
            at = address + row.slots.len() as u64 * width;
            primary = true;
        }
    }
}

pub(super) fn scan_image(image: &Image<'_>, tables: &mut Tables) {
    let classes = Classes::new(image);
    let mut remaining = MAX_SCAN_BYTES as u64;
    let mut groups = classes.groups.iter().peekable();
    while let Some((&base, &(mangled, size))) = groups.next() {
        if remaining == 0 || tables.full() { return }
        let Some(span) = image.span(base) else { continue };
        let Some(name) = class_name(mangled) else { continue };
        let size = if size == 0 { (MAX_SLOTS as u64 + 2) * image.width() } else { size };
        let mut end = span.end().min(base.saturating_add(size.min(remaining)));
        if let Some((&next, _)) = groups.peek() {
            end = end.min(next);
        }
        scan(image, &classes, tables, span, base, end, Some(&name));
        remaining -= end - base;
    }
    if classes.types.is_empty() && classes.abi.is_empty() && !classes.imported_types { return }
    // 仅检查存放常量对象的节，普通函数指针数组没有 RTTI 锚点。
    let relro = image.spans.iter().filter(|s| !image.macho && s.name.starts_with(".data.rel.ro"));
    let constants = image.spans.iter().filter(|s| {
        if image.macho {
            super::macho::table_section(s.name)
        } else {
            s.name.starts_with(".rodata") || s.name == ".data"
        }
    });
    for span in relro.chain(constants) {
        if remaining == 0 || tables.full() { break }
        let end = span.end().min(span.base.saturating_add(remaining));
        let Some(start) = span.base.checked_next_multiple_of(image.width()) else { continue };
        scan(image, &classes, tables, *span, start, end, None);
        remaining -= end - span.base;
    }
}
