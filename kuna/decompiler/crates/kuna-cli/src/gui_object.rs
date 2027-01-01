use kuna_analysis::loader::{format, macho_fat, reloc_object};
use object::read::pe::{ExportTarget, ImageNtHeaders, Import, PeFile};
use object::{
    elf, pe, Architecture, BinaryFormat, File, LittleEndian as LE, Object, ObjectKind,
    ObjectSection, ObjectSegment, ObjectSymbol, Permissions, RelocationFlags, RelocationTarget,
    SectionFlags, SectionKind, SegmentFlags, SymbolFlags, SymbolKind,
};
use serde::Serialize;
use std::borrow::Cow;
use std::collections::BTreeMap;

#[path = "gui_objc.rs"]
mod objc;
#[path = "gui_vtables.rs"]
mod vtables;

#[derive(Serialize, Default)]
struct Inventory<'a> {
    format: String,
    arch: String,
    image_base: Option<u64>,
    imports: Vec<Item<'a>>,
    exports: Vec<Item<'a>>,
    sections: Vec<Section<'a>>,
    symbols: Vec<Item<'a>>,
    vtables: Vec<vtables::Table>,
    vtable_revision: u8,
    objc: Vec<objc::Class>,
    il2cpp: Vec<vtables::CodeModule>,
    il2cpp_revision: u8,
    #[serde(skip_serializing_if = "Option::is_none")]
    il2cpp_runtime: Option<vtables::Runtime>,
}

#[derive(Serialize)]
struct Item<'a> {
    name: Cow<'a, str>,
    address: Option<u64>,
    size: u64,
    detail: String,
    code: bool,
}

impl<'a> Item<'a> {
    fn import(
        name: Cow<'a, str>,
        library: &[u8],
        kind: &str,
        address: Option<u64>,
        size: u64,
    ) -> Self {
        let detail = if library.is_empty() {
            kind.to_owned()
        } else {
            format!("{} · {kind}", String::from_utf8_lossy(library))
        };
        Self {
            name,
            address,
            size,
            detail,
            code: false,
        }
    }
}

fn dedup(rows: &mut Vec<Item<'_>>) {
    rows.sort_unstable_by(|a, b| {
        a.address
            .is_none()
            .cmp(&b.address.is_none())
            .then_with(|| a.address.cmp(&b.address))
            .then_with(|| a.name.cmp(&b.name))
            .then_with(|| a.detail.cmp(&b.detail))
            .then_with(|| b.size.cmp(&a.size))
    });
    rows.dedup_by(|a, b| a.address == b.address && a.name == b.name && a.detail == b.detail);
}

#[derive(Serialize)]
struct Section<'a> {
    #[serde(flatten)]
    row: Item<'a>,
    #[serde(skip)]
    index: usize,
    #[serde(skip)]
    kind: SectionKind,
    #[serde(skip)]
    executable: bool,
}

impl Section<'_> {
    fn contains(&self, address: u64, size: u64) -> bool {
        self.row
            .address
            .and_then(|base| address.checked_sub(base))
            .is_some_and(|offset| offset < self.row.size && size <= self.row.size - offset)
    }
}

struct Sections<'a> {
    rows: Vec<Section<'a>>,
    by_address: Vec<(u64, usize)>,
    synthetic: bool,
}

impl<'a> Sections<'a> {
    fn new(file: &File<'a>) -> Self {
        Self::new_at(file, 0)
    }
    fn new_at(file: &File<'a>, file_offset: u64) -> Self {
        // 可重定位文件沿用加载器的节布局，保留原符号的未定义状态。
        let layout = format::detect(file)
            .ok()
            .filter(|fmt| fmt.relocatable_layout(file))
            .map(|fmt| reloc_object::layout_relocatable(file, fmt.as_ref()).section_info);
        let mut loaded = BTreeMap::new();
        if let Some(info) = &layout {
            loaded.extend(info.iter().map(|s| (s.index, (s.vma, s.size))));
        }
        let mut segments = Vec::new();
        if matches!(file.format(), BinaryFormat::MachO | BinaryFormat::Elf) {
            for segment in file.segments().filter(|s| s.size() != 0) {
                let permissions = match segment.flags() {
                    SegmentFlags::MachO { initprot, .. } => Permissions::new(
                        initprot & object::macho::VM_PROT_READ != 0,
                        initprot & object::macho::VM_PROT_WRITE != 0,
                        initprot & object::macho::VM_PROT_EXECUTE != 0,
                    ),
                    _ => segment.permissions(),
                };
                segments.push((segment.address(), segment.size(), permissions));
            }
            segments.sort_unstable_by_key(|s| s.0);
        }
        let mut rows = Vec::new();
        let mut by_address = Vec::new();
        for section in file.sections() {
            let index = section.index().0;
            let va = section.address();
            let segment = segments[..segments.partition_point(|s| s.0 <= va)]
                .last()
                .filter(|s| va - s.0 < s.1);
            let (permissions, mapped) = match section.flags() {
                SectionFlags::Elf { sh_flags } => {
                    let has = |bit: u32| sh_flags & u64::from(bit) != 0;
                    (
                        Permissions::new(
                            has(elf::SHF_ALLOC),
                            has(elf::SHF_WRITE),
                            has(elf::SHF_EXECINSTR),
                        ),
                        has(elf::SHF_ALLOC) && segment.is_some(),
                    )
                }
                SectionFlags::Coff { characteristics } => {
                    let has = |bit: u32| characteristics & bit != 0;
                    let p = Permissions::new(
                        has(pe::IMAGE_SCN_MEM_READ),
                        has(pe::IMAGE_SCN_MEM_WRITE),
                        has(pe::IMAGE_SCN_MEM_EXECUTE),
                    );
                    (
                        p,
                        file.format() == BinaryFormat::Pe && p != Permissions::default(),
                    )
                }
                SectionFlags::MachO { flags } => {
                    let p = segment.map(|s| s.2).unwrap_or_default();
                    (
                        p,
                        p != Permissions::default() && flags & object::macho::S_ATTR_DEBUG == 0,
                    )
                }
                _ => (Permissions::default(), false),
            };
            let (address, size) = if layout.is_some() {
                loaded
                    .get(&index)
                    .map_or((None, section.size()), |&(base, size)| (Some(base), size))
            } else {
                (
                    (mapped && section.size() != 0).then_some(va),
                    section.size(),
                )
            };
            if let Some(base) = address {
                by_address.push((base, rows.len()));
            }
            let name = match section.name_bytes() {
                Ok(bytes) if !bytes.is_empty() => String::from_utf8_lossy(bytes),
                _ => Cow::Owned(format!("#{index}")),
            };
            let kind = match section.flags() {
                SectionFlags::MachO { flags }
                    if flags & object::macho::SECTION_TYPE == object::macho::S_SYMBOL_STUBS
                        || flags & object::macho::S_ATTR_PURE_INSTRUCTIONS != 0 =>
                {
                    SectionKind::Text
                }
                _ => section.kind(),
            };
            let mut detail = format!(
                "{}{}{} · {kind:?}",
                if permissions.readable() { 'r' } else { '-' },
                if permissions.writable() { 'w' } else { '-' },
                if permissions.executable() { 'x' } else { '-' },
            );
            if let Ok(Some(segment)) = section.segment_name() {
                detail.push_str(" · ");
                detail.push_str(segment);
            }
            if let Some((offset, _)) = section.file_range() {
                use std::fmt::Write;
                let _ = write!(detail, " · file 0x{:x}", file_offset + offset);
            }
            rows.push(Section {
                row: Item {
                    name,
                    address,
                    size,
                    detail,
                    code: false,
                },
                index,
                kind,
                executable: permissions.executable(),
            });
        }
        by_address.sort_unstable();
        Self {
            rows,
            by_address,
            synthetic: layout.is_some(),
        }
    }
    fn at(&self, address: u64, size: u64) -> Option<&Section<'a>> {
        let end = self
            .by_address
            .partition_point(|&(base, _)| base <= address);
        let (_, i) = self.by_address[..end].last()?;
        let section = &self.rows[*i];
        section.contains(address, size).then_some(section)
    }
    fn export(&self, name: Cow<'a, str>, va: Option<u64>) -> Item<'a> {
        let section = va.and_then(|addr| self.at(addr, 1));
        let detail = section.map_or_else(
            || "Export".to_string(),
            |s| format!("{:?} · {}", s.kind, s.row.name),
        );
        Item {
            name,
            address: va.filter(|_| section.is_some()),
            size: 0,
            detail,
            code: section.is_some_and(|s| s.kind == SectionKind::Text),
        }
    }

    fn symbol(
        &self,
        symbol: &impl ObjectSymbol<'a>,
        name: Cow<'a, str>,
        arch: Architecture,
    ) -> Item<'a> {
        let kind = symbol.kind();
        let section = symbol.section_index().and_then(|index| {
            self.rows
                .binary_search_by_key(&index.0, |s| s.index)
                .ok()
                .map(|i| &self.rows[i])
        });
        let address = section.and_then(|s| {
            if matches!(kind, SymbolKind::File | SymbolKind::Tls) {
                return None;
            }
            let mut value = symbol.address();
            if arch == Architecture::Arm && kind == SymbolKind::Text {
                value &= !1;
            }
            let va = if self.synthetic {
                s.row.address?.checked_add(value)?
            } else {
                value
            };
            s.contains(va, 1).then_some(va)
        });
        let detail = match section {
            Some(s) => format!("{kind:?} · {}", s.row.name),
            None => format!("{kind:?} · {:?}", symbol.section()),
        };
        Item {
            name,
            address,
            size: symbol.size(),
            detail,
            code: address.is_some()
                && kind == SymbolKind::Text
                && section.is_some_and(|s| s.kind == SectionKind::Text),
        }
    }
}

fn slot_kind(arch: Architecture, ty: u32, section: &str) -> Option<&'static str> {
    use Architecture::*;
    let pair = match arch {
        X86_64 | X86_64_X32 => (elf::R_X86_64_GLOB_DAT, elf::R_X86_64_JUMP_SLOT),
        I386 => (elf::R_386_GLOB_DAT, elf::R_386_JMP_SLOT),
        Arm => (elf::R_ARM_GLOB_DAT, elf::R_ARM_JUMP_SLOT),
        Aarch64 => (elf::R_AARCH64_GLOB_DAT, elf::R_AARCH64_JUMP_SLOT),
        Aarch64_Ilp32 => (elf::R_AARCH64_P32_GLOB_DAT, elf::R_AARCH64_P32_JUMP_SLOT),
        Mips | Mips64 | Mips64_N32 => (elf::R_MIPS_GLOB_DAT, elf::R_MIPS_JUMP_SLOT),
        PowerPc | PowerPc64 => (elf::R_PPC_GLOB_DAT, elf::R_PPC_JMP_SLOT),
        Sparc | Sparc32Plus | Sparc64 => (elf::R_SPARC_GLOB_DAT, elf::R_SPARC_JMP_SLOT),
        S390x => (elf::R_390_GLOB_DAT, elf::R_390_JMP_SLOT),
        Riscv32 | Riscv64 if ty == elf::R_RISCV_JUMP_SLOT => return Some("JUMP_SLOT"),
        LoongArch32 | LoongArch64 if ty == elf::R_LARCH_JUMP_SLOT => return Some("JUMP_SLOT"),
        _ => return matches!(section, ".got" | ".got.plt" | ".igot.plt").then_some("GOT"),
    };
    if ty == pair.0 {
        Some("GLOB_DAT")
    } else if ty == pair.1 {
        Some("JUMP_SLOT")
    } else {
        None
    }
}

fn elf_tables<'a>(file: &File<'a>, sections: &Sections<'a>, out: &mut Inventory<'a>) {
    let width = if file.is_64() { 8 } else { 4 };
    let mut slots = BTreeMap::<usize, Vec<_>>::new();
    // 动态重定位引用的是 .dynsym 中的序号，不能按同名静态符号匹配。
    if let Some(relocs) = file.dynamic_relocations() {
        for (va, reloc) in relocs {
            let RelocationTarget::Symbol(index) = reloc.target() else {
                continue;
            };
            let RelocationFlags::Elf { r_type } = reloc.flags() else {
                continue;
            };
            let Some(s) = sections.at(va, width) else {
                continue;
            };
            if let Some(kind) = slot_kind(file.architecture(), r_type, &s.row.name) {
                slots.entry(index.0).or_default().push((va, kind));
            }
        }
    }
    // object 按动态符号表顺序返回具名导入及其版本库。
    let imports = file.imports().unwrap_or_default();
    let mut imports = imports.iter();
    for symbol in file.dynamic_symbols() {
        let Ok(raw) = symbol.name_bytes() else {
            continue;
        };
        if raw.is_empty() {
            continue;
        }
        let name = String::from_utf8_lossy(raw);
        if symbol.is_undefined() {
            let library = imports
                .next()
                .filter(|i| i.name() == raw)
                .map_or(&[][..], |i| i.library());
            if let Some(entries) = slots.get(&symbol.index().0) {
                for &(va, kind) in entries {
                    out.imports
                        .push(Item::import(name.clone(), library, kind, Some(va), width));
                }
            } else {
                out.imports
                    .push(Item::import(name.clone(), library, "Undefined", None, 0));
            }
        }
        let item = sections.symbol(&symbol, name, file.architecture());
        if !symbol.is_local()
            && symbol.section_index().is_some()
            && matches!(symbol.flags(),
            SymbolFlags::Elf { st_other, .. } if matches!(st_other & 3, elf::STV_DEFAULT | elf::STV_PROTECTED))
        {
            out.exports.push(Item {
                name: item.name.clone(),
                detail: item.detail.clone(),
                ..item
            });
        }
        out.symbols.push(item);
    }
}

fn pe_tables<'a, Pe: ImageNtHeaders>(
    file: &PeFile<'a, Pe>,
    sections: &Sections<'a>,
    out: &mut Inventory<'a>,
) {
    let base = file.relative_address_base();
    let width = if file.is_64() { 8 } else { 4 };
    if let Ok(Some(table)) = file.import_table() {
        if let Ok(mut descriptors) = table.descriptors() {
            while let Ok(Some(desc)) = descriptors.next() {
                let lib = table.name(desc.name.get(LE)).unwrap_or_default();
                let first = desc.first_thunk.get(LE);
                let lookup = desc.original_first_thunk.get(LE);
                let Ok(mut thunks) = table.thunks(if lookup == 0 { first } else { lookup }) else {
                    continue;
                };
                let mut slot = base.checked_add(u64::from(first)).filter(|_| first != 0);
                while let Ok(Some(thunk)) = thunks.next::<Pe>() {
                    let va = slot.filter(|&a| sections.at(a, width).is_some());
                    slot = slot.and_then(|a| a.checked_add(width));
                    let name = match table.import::<Pe>(thunk) {
                        Ok(Import::Name(_, name)) => String::from_utf8_lossy(name),
                        Ok(Import::Ordinal(n)) => Cow::Owned(format!("#{n}")),
                        Err(_) => continue,
                    };
                    out.imports.push(Item::import(name, lib, "IAT", va, width));
                }
            }
        }
    }
    let Ok(Some(table)) = file.export_table() else {
        return;
    };
    let mut named = vec![false; table.addresses().len()];
    let mut export = |index, name| {
        let detail = match table.target_by_index(index) {
            Ok(ExportTarget::Address(0)) | Err(_) => return,
            Ok(ExportTarget::Address(rva)) => {
                out.exports
                    .push(sections.export(name, base.checked_add(u64::from(rva))));
                return;
            }
            Ok(ExportTarget::ForwardByName(lib, target)) => format!(
                "Forward · {}.{}",
                String::from_utf8_lossy(lib),
                String::from_utf8_lossy(target)
            ),
            Ok(ExportTarget::ForwardByOrdinal(lib, n)) => {
                format!("Forward · {}.#{n}", String::from_utf8_lossy(lib))
            }
        };
        out.exports.push(Item {
            name,
            address: None,
            size: 0,
            detail,
            code: false,
        });
    };
    for (ptr, index) in table.name_iter() {
        let Some(flag) = named.get_mut(usize::from(index)) else {
            continue;
        };
        if let Ok(name) = table.name_from_pointer(ptr) {
            *flag = true;
            export(u32::from(index), String::from_utf8_lossy(name));
        }
    }
    for (i, has_name) in named.into_iter().enumerate() {
        if !has_name {
            let ordinal = u64::from(table.ordinal_base()) + i as u64;
            export(i as u32, Cow::Owned(format!("#{ordinal}")));
        }
    }
}

fn macho_tables<'a>(
    file: &File<'a>,
    bytes: &[u8],
    sections: &Sections<'a>,
    out: &mut Inventory<'a>,
) {
    let width = if file.is_64() { 8 } else { 4 };
    let mut names = BTreeMap::new();
    for import in file.imports().unwrap_or_default() {
        names.insert(import.name(), (import.library(), false));
    }
    for entry in format::resolve_imports(file, bytes) {
        let raw = entry.raw.unwrap_or(entry.name);
        let name = Cow::Owned(String::from_utf8_lossy(&raw).into_owned());
        if entry.kind == format::ImportSymKind::Export {
            out.exports.push(sections.export(name, Some(entry.addr)));
            continue;
        }
        let Some(s) = sections.at(entry.addr, 1) else {
            continue;
        };
        let (kind, size) = if s.kind == SectionKind::Text {
            ("Stub", 0)
        } else {
            ("Pointer", width)
        };
        let library = names
            .get_mut(raw.as_slice())
            .map_or(&[][..], |(lib, seen)| {
                *seen = true;
                *lib
            });
        let mut item = Item::import(name, library, kind, Some(entry.addr), size);
        item.code = s.kind == SectionKind::Text;
        out.imports.push(item);
    }
    for (raw, (library, seen)) in names {
        if !seen {
            out.imports.push(Item::import(
                String::from_utf8_lossy(raw),
                library,
                "Undefined",
                None,
                0,
            ));
        }
    }
    for export in file.exports().unwrap_or_default() {
        out.exports.push(sections.export(
            String::from_utf8_lossy(export.name()),
            Some(export.address()),
        ));
    }
}

#[derive(Serialize)]
struct Range<'a> {
    name: &'a str,
    address: u64,
    offset: u64,
    size: u64,
}

// 只索引原文件中的映射字节，跳过零填充和无地址的节。
pub(crate) fn ranges(path: &str) -> Result<(), String> {
    let pref = macho_fat::slice_pref(None, None);
    let (bytes, fileset) = crate::image::image_bytes_and_fileset(path, pref)?;
    let base = crate::image::slice_offset(path, pref);
    let len = std::fs::metadata(path).map_err(|e| e.to_string())?.len();
    if fileset.is_some() || (base == 0 && len != bytes.len() as u64) {
        return Err("此映像无法直接对应原文件偏移".into());
    }
    let file = kuna_analysis::loadimage_object::parse_object(&bytes).map_err(|e| e.to_string())?;
    let sections = Sections::new(&file);
    let mut rows = Vec::new();
    for &(_, i) in &sections.by_address {
        let section = &sections.rows[i];
        let raw = file
            .section_by_index(object::SectionIndex(section.index))
            .map_err(|e| e.to_string())?;
        let Some((start, length)) = raw.file_range() else {
            continue;
        };
        let size = length.min(section.row.size);
        let address = section.row.address.unwrap();
        if size == 0
            || start > bytes.len() as u64
            || size > bytes.len() as u64 - start
            || address.checked_add(size - 1).is_none()
        {
            continue;
        }
        rows.push(Range {
            name: &section.row.name,
            address,
            offset: base + start,
            size,
        });
    }
    crate::write_gui_json(&rows)
}

pub(crate) fn run(path: &str) -> Result<(), String> {
    let pref = macho_fat::slice_pref(None, None);
    let bytes = crate::image::image_bytes(path, pref)?;
    let file = kuna_analysis::loadimage_object::parse_object(&bytes)
        .map_err(|e| format!("{path}: {e}"))?;
    let sections = Sections::new_at(&file, crate::image::slice_offset(path, pref));
    let mut out = Inventory {
        format: format!("{:?}", file.format()),
        arch: format!("{:?}", file.architecture()),
        image_base: kuna_analysis::loadimage_object::static_image_base(&file),
        vtable_revision: 2,
        il2cpp_revision: 3,
        ..Inventory::default()
    };
    match &file {
        File::Elf32(_) | File::Elf64(_) => elf_tables(&file, &sections, &mut out),
        File::Pe32(pe) => pe_tables(pe, &sections, &mut out),
        File::Pe64(pe) => pe_tables(pe, &sections, &mut out),
        File::MachO32(_) | File::MachO64(_) => macho_tables(&file, &bytes, &sections, &mut out),
        _ => {}
    }
    for symbol in file.symbols() {
        let Ok(raw) = symbol.name_bytes() else {
            continue;
        };
        if raw.is_empty() {
            continue;
        }
        let name = String::from_utf8_lossy(raw);
        if file.kind() == ObjectKind::Relocatable
            && symbol.is_undefined()
            && file.format() != BinaryFormat::MachO
        {
            out.imports
                .push(Item::import(name.clone(), &[], "Undefined", None, 0));
        }
        out.symbols
            .push(sections.symbol(&symbol, name, file.architecture()));
    }
    dedup(&mut out.imports);
    dedup(&mut out.exports);
    dedup(&mut out.symbols);
    (out.vtables, out.objc, (out.il2cpp, out.il2cpp_runtime)) =
        vtables::extract(&file, &sections, &out);
    out.sections = sections.rows;
    crate::write_gui_json(&out)
}
