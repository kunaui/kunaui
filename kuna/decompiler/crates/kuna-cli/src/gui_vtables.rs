use super::{objc, Inventory, Item, Sections};
use kuna_analysis::analyzers::demangle::demangle_raw;
use kuna_analysis::analyzers::rtti::refkind::{End, RefKind};
use kuna_analysis::loader::kuna_globalref::holds_program_objects;
use object::{Architecture, BinaryFormat, File, Object, ObjectSection, SectionIndex, SectionKind};
use serde::Serialize;
use std::collections::{BTreeMap, HashMap};

#[path = "gui_il2cpp.rs"]
mod il2cpp;
pub(super) use il2cpp::CodeModule;
#[path = "gui_il2cpp_runtime.rs"]
mod il2cpp_runtime;
pub(super) use il2cpp_runtime::Runtime;
#[path = "gui_vtables_elf.rs"]
mod itanium;
#[path = "gui_vtables_macho.rs"]
mod macho;
#[path = "gui_vtables_pe.rs"]
mod msvc;
#[cfg(test)]
#[path = "gui_vtables_tests.rs"]
mod tests;

const MAX_SLOTS: usize = 4096;
const MAX_TABLES: usize = 32_768;
const MAX_TOTAL_SLOTS: usize = 262_144;
const MAX_TOTAL_BASES: usize = 262_144;
const MAX_TOTAL_NAMES: usize = 32 << 20;
const MAX_SCAN_BYTES: usize = 64 << 20;
const MAX_RELOCS: usize = 1 << 20;
const MAX_NAME: usize = 4096;

#[derive(Serialize)]
pub(super) struct Table {
    name: String,
    address: u64,
    abi: &'static str,
    offset: Option<i64>,
    rtti: Option<u64>,
    type_id: Option<u64>,
    bases: Vec<Base>,
    slots: Vec<Slot>,
}

#[derive(Serialize)]
struct Base {
    name: String,
    rtti: Option<u64>,
    offset: Option<i64>,
    #[serde(rename = "virtual")]
    is_virtual: bool,
}

#[derive(Serialize)]
struct Slot {
    address: u64,
    target: Option<u64>,
    name: String,
}

#[derive(Clone, Copy)]
struct Span<'a> {
    base: u64,
    bytes: &'a [u8],
    name: &'a str,
}

impl<'a> Span<'a> {
    fn from(self, address: u64) -> Option<&'a [u8]> {
        self.bytes.get(usize::try_from(address.checked_sub(self.base)?).ok()?..)
    }

    fn end(self) -> u64 {
        self.base + self.bytes.len() as u64
    }
}

#[derive(Clone, Copy)]
struct Pointer<'a> {
    value: Option<u64>,
    symbol: &'a str,
    function: bool,
}

struct Image<'a> {
    refs: RefKind,
    arm: bool,
    macho: bool,
    spans: Vec<Span<'a>>,
    sections: &'a Sections<'a>,
    inventory: &'a Inventory<'a>,
    relocations: HashMap<u64, Pointer<'a>>,
}

impl<'a> Image<'a> {
    fn new(file: &File<'a>, sections: &'a Sections<'a>, inventory: &'a Inventory<'a>) -> Self {
        let end = if file.is_little_endian() { End::Little } else { End::Big };
        let refs = RefKind::new(file.is_64(), file.relative_address_base(), end);
        let macho = file.format() == BinaryFormat::MachO;
        let mut spans = Vec::new();
        for &(base, index) in &sections.by_address {
            let section = &sections.rows[index];
            let name = section.row.name.as_ref();
            // object 对 __DATA_CONST、__AUTH_CONST 段的常量节可能返回 Unknown。
            if !holds_program_objects(name, section.kind)
                && !(macho && section.kind != SectionKind::Text && macho::table_section(name))
            {
                continue;
            }
            let Ok(raw) = file.section_by_index(SectionIndex(section.index)) else { continue };
            let Ok(bytes) = raw.data() else { continue };
            let len = bytes.len().min(section.row.size as usize);
            if len != 0 && base.checked_add(len as u64).is_some() {
                spans.push(Span { base, bytes: &bytes[..len], name });
            }
        }
        Self {
            refs,
            arm: file.architecture() == Architecture::Arm,
            macho,
            spans,
            sections,
            inventory,
            relocations: HashMap::new(),
        }
    }

    fn width(&self) -> u64 {
        self.refs.ptr_size() as u64
    }

    fn span(&self, address: u64) -> Option<Span<'a>> {
        let i = self.spans.partition_point(|s| s.base <= address);
        self.spans[..i].last().copied().filter(|s| address < s.end())
    }

    fn raw(&self, address: u64) -> Option<u64> {
        let bytes = self.span(address)?.from(address)?;
        Some(self.refs.read_ptr(bytes.get(..self.refs.ptr_size())?))
    }

    fn pointer(&self, address: u64) -> Option<Pointer<'a>> {
        if let Some(&pointer) = self.relocations.get(&address) {
            return Some(pointer);
        }
        Some(Pointer { value: Some(self.raw(address)?), symbol: "", function: false })
    }

    fn in_span(&self, span: Span<'_>, address: u64) -> Pointer<'a> {
        self.relocations.get(&address).copied().unwrap_or_else(|| {
            let value = self.refs.read_ptr(&span.bytes[(address - span.base) as usize..]);
            Pointer { value: Some(value), symbol: "", function: false }
        })
    }

    fn symbol_name<'s>(&self, name: &'s str) -> &'s str {
        if self.macho && (name.starts_with("__Z") || name.starts_with("___cxa_")) {
            &name[1..]
        } else {
            name
        }
    }

    fn method_name(&self, target: u64) -> &str {
        for rows in [&self.inventory.symbols, &self.inventory.exports] {
            let i = rows.partition_point(|s| s.address.is_some_and(|a| a < target));
            if let Some(item) = rows[i..].iter().take(32)
                .take_while(|s| s.address == Some(target))
                .find(|s| s.code && !s.name.starts_with('$'))
            {
                return self.symbol_name(&item.name);
            }
        }
        ""
    }

    fn method(&self, address: u64, pointer: Pointer<'_>) -> Option<Slot> {
        let target = match pointer.value {
            Some(raw) => {
                let va = if self.arm { raw & !1 } else { raw };
                if va == 0 || self.sections.at(va, 1)?.kind != SectionKind::Text {
                    return None;
                }
                Some(va)
            }
            None if pointer.function && !pointer.symbol.is_empty() => None,
            None => return None,
        };
        let raw = if pointer.symbol.is_empty() {
            self.method_name(target?)
        } else {
            pointer.symbol
        };
        let name = if raw.is_empty() || raw.len() > MAX_NAME {
            format!("sub_{:x}", target?)
        } else {
            demangle_raw(raw).filter(|s| s.len() <= MAX_NAME).unwrap_or_else(|| raw.to_owned())
        };
        Some(Slot { address, target, name })
    }
}

#[derive(Default)]
struct Tables {
    rows: BTreeMap<u64, Table>,
    slots: usize,
    base_reads: usize,
    names: usize,
}

// 损坏的继承树也计入读取上限，避免反复解析最后一项才失败的长列表。
fn reserve_bases(reads: &mut usize, count: usize) -> Option<()> {
    if count > MAX_TOTAL_BASES - *reads { return None }
    *reads += count;
    Some(())
}

impl Tables {
    fn full(&self) -> bool {
        self.rows.len() >= MAX_TABLES || self.slots >= MAX_TOTAL_SLOTS || self.names >= MAX_TOTAL_NAMES
    }

    fn add(
        &mut self,
        image: &Image<'_>,
        mut table: Table,
        end: u64,
        read_bases: impl FnOnce(&mut usize) -> Option<Vec<Base>>,
    ) {
        if self.full() || self.rows.contains_key(&table.address) {
            return;
        }
        let width = image.width();
        let limit = MAX_SLOTS.min(MAX_TOTAL_SLOTS - self.slots);
        let mut at = table.address;
        let Some(span) = image.span(at) else { return };
        let end = end.min(span.end());
        let mut holes = 0;
        let mut abstract_class = false;
        while end.saturating_sub(at) >= width && table.slots.len() + holes < limit {
            let pointer = image.in_span(span, at);
            // 抽象类的析构函数可占一对空槽，普通方法后的零值按表尾处理。
            if table.abi == "Itanium" && pointer.value == Some(0) && holes < 2
                && (table.slots.is_empty() || abstract_class)
            {
                holes += 1;
            } else if let Some(slot) = image.method(at, pointer) {
                while holes > 0 {
                    table.slots.push(Slot {
                        address: at - holes as u64 * width,
                        target: None,
                        name: "null".into(),
                    });
                    holes -= 1;
                }
                abstract_class |= slot.name == "__cxa_pure_virtual";
                self.names += slot.name.len();
                table.slots.push(slot);
                if self.names >= MAX_TOTAL_NAMES { break }
            } else {
                break;
            }
            at += width;
        }
        if !table.slots.is_empty() {
            self.slots += table.slots.len();
            self.names += table.name.len();
            // 确认有方法后才遍历继承树，损坏的父类记录不影响虚表。
            if self.names < MAX_TOTAL_NAMES {
                if let Some(bases) = read_bases(&mut self.base_reads) {
                    let names = bases.iter().map(|b| b.name.len()).sum::<usize>();
                    if self.names + names <= MAX_TOTAL_NAMES {
                        self.names += names;
                        table.bases = bases;
                    }
                }
            }
            self.rows.insert(table.address, table);
        }
    }
}

pub(super) fn extract<'a>(
    file: &File<'a>,
    sections: &'a Sections<'a>,
    out: &'a Inventory<'a>,
) -> (Vec<Table>, Vec<objc::Class>, il2cpp::Metadata) {
    let mut tables = Tables::default();
    let mut classes = Vec::new();
    let mut metadata = il2cpp::Metadata::default();
    match file.format() {
        BinaryFormat::Elf => {
            let cpp = out.symbols.iter().any(itanium::evidence);
            let mut image = Image::new(file, sections, out);
            let unity = il2cpp::possible(&image);
            if cpp || unity {
                itanium::relocate(file, &mut image);
                if cpp { itanium::scan_image(&image, &mut tables); }
                if unity { metadata = il2cpp::collect(&image); }
            }
        }
        BinaryFormat::MachO if !sections.synthetic => {
            let bytes = match file {
                File::MachO64(m) => m.data(),
                File::MachO32(m) => m.data(),
                _ => unreachable!(),
            };
            classes = macho::collect(file, bytes, sections, out, &mut tables, &mut metadata);
        }
        BinaryFormat::Pe => {
            let image = Image::new(file, sections, out);
            msvc::collect(&image, &mut tables);
            if il2cpp::possible(&image) { metadata = il2cpp::collect(&image); }
        }
        _ => {}
    }
    (tables.rows.into_values().collect(), classes, metadata)
}
