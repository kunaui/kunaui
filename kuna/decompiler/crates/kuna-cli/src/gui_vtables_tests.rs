use super::super::{dedup, elf_tables, macho_tables, Section};
use super::*;
use object::{elf, write, Endianness, ObjectSymbol, RelocationFlags, SymbolFlags, SymbolKind, SymbolScope};

fn tables_from(bytes: &[u8]) -> Vec<Table> {
    let file = File::parse(bytes).unwrap();
    let sections = Sections::new(&file);
    let mut out = Inventory::default();
    match file.format() {
        BinaryFormat::Elf => elf_tables(&file, &sections, &mut out),
        BinaryFormat::MachO => macho_tables(&file, bytes, &sections, &mut out),
        BinaryFormat::Pe => {}
        _ => unreachable!(),
    }
    for symbol in file.symbols() {
        let name = symbol.name().unwrap();
        if !name.is_empty() {
            out.symbols.push(sections.symbol(&symbol, name.into(), file.architecture()));
        }
    }
    dedup(&mut out.symbols);
    extract(&file, &sections, &out).0
}

fn put<const N: usize>(buf: &mut [u8], at: usize, bytes: [u8; N]) {
    buf[at..at + N].copy_from_slice(&bytes);
}

#[test]
fn stripped_elf_reports_direct_bases_on_both_widget_tables() {
    let tables = tables_from(include_bytes!("../../kuna-analysis/tests/fixtures/itaniumrtti_x86_64.so"));
    let class = |name: &str| tables.iter().find(|t| t.name == name).unwrap();
    let shape = class("shapes::Shape");
    assert!(shape.bases.is_empty());
    assert!(shape.type_id.is_some());
    let circle = class("shapes::Circle");
    assert_eq!(circle.bases.len(), 1);
    assert_eq!(circle.bases[0].rtti, shape.type_id);
    assert_eq!(circle.bases[0].offset, Some(0));
    let primary = class("shapes::Widget");
    let secondary = tables.iter().find(|t| t.name == primary.name && t.offset == Some(-16)).unwrap();
    assert_eq!(primary.type_id, secondary.type_id);
    assert_ne!(primary.type_id, None);
    for table in [primary, secondary] {
        assert_eq!(table.type_id, table.rtti);
        assert_eq!(table.bases.len(), 2);
        for (index, (name, offset)) in [("shapes::Loggable", 0), ("shapes::Drawable", 16)].into_iter().enumerate() {
            let base = &table.bases[index];
            assert_eq!(base.name, name);
            assert_eq!(base.rtti, class(name).type_id);
            assert_eq!(base.offset, Some(offset));
            assert!(!base.is_virtual);
        }
    }
}

#[test]
fn macho_classic_and_chained_si_link_to_the_same_shape_descriptor() {
    for bytes in [
        include_bytes!("../tests/fixtures/itaniumrtti_macho/libshapes_arm64.dylib").as_slice(),
        include_bytes!("../tests/fixtures/itaniumrtti_macho/libshapes_arm64_classic.dylib").as_slice(),
    ] {
        let tables = tables_from(bytes);
        let shape = tables.iter().find(|t| t.name == "Shape").unwrap();
        assert!(shape.type_id.is_some());
        assert!(shape.bases.is_empty());
        for name in ["Circle", "Square"] {
            let table = tables.iter().find(|t| t.name == name).unwrap();
            assert_eq!(table.bases.len(), 1);
            assert_eq!(table.bases[0].name, "Shape");
            assert_eq!(table.bases[0].rtti, shape.type_id);
            assert_eq!(table.bases[0].offset, Some(0));
        }
    }
}

#[test]
fn pe_uses_type_descriptor_ids_for_va_and_rva_hierarchies() {
    for (bytes, child, parent) in [
        (include_bytes!("../../kuna-analysis/tests/fixtures/msvc_rtti_x86.exe").as_slice(), 0x403010u64, 0x403030u64),
        (include_bytes!("../../kuna-analysis/tests/fixtures/msvc_rtti_x64.exe").as_slice(), 0x140003010, 0x140003030),
    ] {
        let tables = tables_from(bytes);
        let table = tables.iter().find(|t| t.name == "Box").unwrap();
        assert_ne!(table.rtti, table.type_id);
        let row = serde_json::to_value(table).unwrap();
        assert_eq!(row["type_id"], child);
        assert_eq!(row["bases"], serde_json::json!([
            {"name": "Shape", "rtti": parent, "offset": 0, "virtual": false}
        ]));
    }
}

// 只留动态符号。表头、方法和 RTTI 名字都依靠 RELA 写入，磁盘值为零。
#[test]
fn stripped_rela_preserves_secondary_address_points_and_pure_slots() {
    let mut bytes = vec![0u8; 0x700];
    put(&mut bytes, 0, *b"\x7fELF\x02\x01\x01");
    put(&mut bytes, 16, elf::ET_DYN.to_le_bytes());
    put(&mut bytes, 18, elf::EM_X86_64.to_le_bytes());
    put(&mut bytes, 20, 1u32.to_le_bytes());
    put(&mut bytes, 32, 64u64.to_le_bytes());
    put(&mut bytes, 40, 0x500u64.to_le_bytes());
    for (i, value) in [64u16, 56, 1, 64, 7, 4].into_iter().enumerate() {
        put(&mut bytes, 52 + 2 * i, value.to_le_bytes());
    }
    put(&mut bytes, 64, elf::PT_LOAD.to_le_bytes());
    put(&mut bytes, 68, 5u32.to_le_bytes());
    put(&mut bytes, 96, 0x700u64.to_le_bytes());
    put(&mut bytes, 104, 0x700u64.to_le_bytes());
    let mut next = 0x201;
    let mut string = |s: &str| {
        let offset = next - 0x200;
        bytes[next..next + s.len()].copy_from_slice(s.as_bytes());
        next += s.len() + 1;
        offset as u32
    };
    let names = [".text", ".data.rel.ro", ".dynsym", ".dynstr", ".rela.dyn", ".rodata"].map(&mut string);
    let symbols = ["_ZTVN10__cxxabiv117__class_type_infoE", "__cxa_pure_virtual", "_ZN1C1fEv"].map(string);
    for (i, (ty, addr, size, flags, link, stride)) in [
        (elf::SHT_PROGBITS, 0x100u64, 16u64, 6u64, 0u32, 0u64),
        (elf::SHT_PROGBITS, 0x120, 0x80, 3, 0, 0),
        (elf::SHT_DYNSYM, 0x1a0, 96, 2, 4, 24),
        (elf::SHT_STRTAB, 0x200, 0x100, 2, 0, 0),
        (elf::SHT_RELA, 0x300, 8 * 24, 2, 3, 24),
        (elf::SHT_PROGBITS, 0x400, 8, 2, 0, 0),
    ].into_iter().enumerate() {
        let at = 0x540 + 64 * i;
        put(&mut bytes, at, names[i].to_le_bytes());
        put(&mut bytes, at + 4, ty.to_le_bytes());
        put(&mut bytes, at + 8, flags.to_le_bytes());
        put(&mut bytes, at + 16, addr.to_le_bytes());
        put(&mut bytes, at + 24, addr.to_le_bytes());
        put(&mut bytes, at + 32, size.to_le_bytes());
        put(&mut bytes, at + 40, link.to_le_bytes());
        put(&mut bytes, at + 48, 8u64.to_le_bytes());
        put(&mut bytes, at + 56, stride.to_le_bytes());
    }
    for (i, name) in symbols.into_iter().enumerate() {
        let at = 0x1b8 + i * 24;
        put(&mut bytes, at, name.to_le_bytes());
        bytes[at + 4] = 0x10 | if i == 0 { elf::STT_OBJECT } else { elf::STT_FUNC };
        if i == 2 {
            put(&mut bytes, at + 6, 1u16.to_le_bytes());
            put(&mut bytes, at + 8, 0x100u64.to_le_bytes());
        }
    }
    put(&mut bytes, 0x120, 32u64.to_le_bytes());
    put(&mut bytes, 0x148, (-8i64).to_le_bytes());
    put(&mut bytes, 0x400, *b"1C\0");
    for (i, (cell, symbol, addend)) in [
        (0x130u64, 0u64, 0x180u64), (0x138, 2, 0), (0x140, 3, 0),
        (0x150, 0, 0x180), (0x158, 0, 0x108), (0x180, 1, 16), (0x188, 0, 0x400),
        (0x170, 0, 0x100), // 无表头的普通函数指针
    ].into_iter().enumerate() {
        let at = 0x300 + i * 24;
        let ty = if symbol == 0 { elf::R_X86_64_RELATIVE } else { elf::R_X86_64_64 };
        put(&mut bytes, at, cell.to_le_bytes());
        put(&mut bytes, at + 8, ((symbol << 32) | u64::from(ty)).to_le_bytes());
        put(&mut bytes, at + 16, addend.to_le_bytes());
    }
    let tables = tables_from(&bytes);
    assert_eq!(tables.len(), 2);
    let first = &tables[0];
    assert_eq!((first.name.as_str(), first.address, first.rtti), ("C", 0x138, Some(0x180)));
    assert_eq!(first.slots.len(), 2);
    assert_eq!(first.slots[0].name, "__cxa_pure_virtual");
    assert_eq!(first.slots[0].target, None);
    assert_eq!(first.slots[1].name, "C::f()");
    assert_eq!(first.slots[1].target, Some(0x100));
    assert_eq!(tables[1].address, 0x158);
    assert_eq!(tables[1].offset, Some(-8));
    assert_eq!(tables[1].slots.len(), 1);
    assert_eq!(tables[1].slots[0].target, Some(0x108));
}

#[test]
fn named_relocatable_group_without_rtti_stops_at_symbol_extent() {
    let mut obj = write::Object::new(BinaryFormat::Elf, Architecture::X86_64, Endianness::Little);
    let text = obj.section_id(write::StandardSection::Text);
    obj.set_section_data(text, vec![0xc3], 1);
    let data = obj.add_section(Vec::new(), b".data.rel.ro".to_vec(), SectionKind::Data);
    obj.set_section_data(data, vec![0; 32], 8);
    let mut symbol = |name: &[u8], kind, section, size| obj.add_symbol(write::Symbol {
        name: name.to_vec(), value: 0, size, kind, scope: SymbolScope::Linkage, weak: false,
        section: write::SymbolSection::Section(section), flags: SymbolFlags::None,
    });
    symbol(b"_ZTVN1N1CE", SymbolKind::Data, data, 24);
    let method = symbol(b"_ZN1N1C1fEv", SymbolKind::Text, text, 1);
    for offset in [16, 24] {
        obj.add_relocation(data, write::Relocation {
            offset, symbol: method, addend: 0,
            flags: RelocationFlags::Elf { r_type: elf::R_X86_64_64 },
        }).unwrap();
    }
    let tables = tables_from(&obj.write().unwrap());
    assert_eq!(tables.len(), 1);
    assert_eq!(tables[0].name, "N::C");
    assert_eq!(tables[0].slots.len(), 1);
    assert_eq!(tables[0].slots[0].name, "N::C::f()");
    assert_eq!(tables[0].rtti, None);
    assert_eq!(tables[0].type_id, None);
    assert!(tables[0].bases.is_empty());
}

// 主表已去符号，次表复用带标志位的类型名。另一个具名类禁用 RTTI。
#[test]
fn macho_arm64_dyld_recovers_stripped_named_secondary_and_pure_slots() {
    use object::macho;
    let base = 0x1_0000_0000u64;
    let text = base + 0x300;
    let data = base + 0x400;
    let mut bytes = vec![0u8; 0x700];
    for (i, word) in [
        macho::MH_MAGIC_64, macho::CPU_TYPE_ARM64, 0, macho::MH_EXECUTE, 4, 456, macho::MH_PIE,
    ].into_iter().enumerate() {
        put(&mut bytes, i * 4, word.to_le_bytes());
    }
    let mut at = 32;
    for (seg, start, prot, sections) in [
        (b"__TEXT", 0u64, 5u32, &[
            (b"__text".as_slice(), 0x300u32, 0x20u64), (b"__const".as_slice(), 0x340, 16),
        ][..]),
        (b"__DATA", 0x400, 3, &[(b"__const".as_slice(), 0x400, 0x180)][..]),
    ] {
        let size = 72 + sections.len() * 80;
        put(&mut bytes, at, macho::LC_SEGMENT_64.to_le_bytes());
        put(&mut bytes, at + 4, (size as u32).to_le_bytes());
        put(&mut bytes, at + 8, *seg);
        put(&mut bytes, at + 24, (base + start).to_le_bytes());
        put(&mut bytes, at + 32, 0x400u64.to_le_bytes());
        put(&mut bytes, at + 40, start.to_le_bytes());
        put(&mut bytes, at + 48, (0x700 - start).min(0x400).to_le_bytes());
        put(&mut bytes, at + 56, prot.to_le_bytes());
        put(&mut bytes, at + 60, prot.to_le_bytes());
        put(&mut bytes, at + 64, (sections.len() as u32).to_le_bytes());
        for (i, &(name, offset, len)) in sections.iter().enumerate() {
            let s = at + 72 + 80 * i;
            bytes[s..s + name.len()].copy_from_slice(name);
            put(&mut bytes, s + 16, *seg);
            put(&mut bytes, s + 32, (base + u64::from(offset)).to_le_bytes());
            put(&mut bytes, s + 40, len.to_le_bytes());
            put(&mut bytes, s + 48, offset.to_le_bytes());
        }
        at += size;
    }
    let binds = b"\x11\x51\x40__ZTVN10__cxxabiv117__class_type_infoE\0\x60\x10\x71\0\x90\x40___cxa_pure_virtual\0\x60\0\x71\x28\x90\0";
    let weak = b"\x51\x40__ZN1C1fEv\0\x71\x30\x90\0";
    put(&mut bytes, 0x600, *binds);
    put(&mut bytes, 0x660, *weak);
    for (i, word) in [macho::LC_DYLD_INFO_ONLY, 48, 0, 0, 0x600, binds.len() as u32, 0x660, weak.len() as u32]
        .into_iter().enumerate()
    {
        put(&mut bytes, at + i * 4, word.to_le_bytes());
    }
    at += 48;
    for (i, word) in [macho::LC_SYMTAB, 24, 0x680, 1, 0x6c0, 32].into_iter().enumerate() {
        put(&mut bytes, at + i * 4, word.to_le_bytes());
    }
    put(&mut bytes, 0x680, 1u32.to_le_bytes());
    bytes[0x684] = macho::N_SECT | macho::N_EXT;
    bytes[0x685] = 3;
    put(&mut bytes, 0x688, (data + 0x68).to_le_bytes());
    put(&mut bytes, 0x6c1, *b"__ZTVN1N1DE\0");
    put(&mut bytes, 0x340, *b"1C\0");
    for (i, word) in [
        16, (base + 0x340) | (1 << 63), 0, data, text, 0, text + 4,
        (-8i64) as u64, data, text + 8, 0, 0, text + 12, 0, 0, text + 16,
    ].into_iter().enumerate() {
        put(&mut bytes, 0x400 + i * 8, word.to_le_bytes());
    }
    let file = File::parse(bytes.as_slice()).unwrap();
    let sections = Sections::new(&file);
    let mut out = Inventory::default();
    for symbol in file.symbols() {
        out.symbols.push(sections.symbol(&symbol, symbol.name().unwrap().into(), file.architecture()));
    }
    let (tables, _, _) = extract(&file, &sections, &out);
    assert_eq!(tables.len(), 3);
    assert_eq!(tables[0].name, "C");
    assert_eq!(tables[0].address, data + 0x20);
    assert_eq!(tables[0].rtti, Some(data));
    assert_eq!(tables[0].slots.len(), 3);
    assert_eq!(tables[0].slots[0].target, Some(text));
    assert_eq!(tables[0].slots[1].name, "__cxa_pure_virtual");
    assert_eq!(tables[0].slots[1].target, None);
    assert_eq!(tables[0].slots[2].name, "C::f()");
    assert_eq!(tables[0].slots[2].target, Some(text + 4));
    assert_eq!(tables[1].address, data + 0x48);
    assert_eq!(tables[1].offset, Some(-8));
    assert_eq!(tables[1].slots.len(), 1);
    assert_eq!(tables[2].name, "N::D");
    assert_eq!(tables[2].address, data + 0x78);
    assert_eq!(tables[2].rtti, None);
}

fn text_sections(address: u64) -> Sections<'static> {
    Sections {
        rows: vec![Section {
            row: Item { name: ".text".into(), address: Some(address), size: 16, detail: String::new(), code: true },
            index: 1,
            kind: SectionKind::Text,
            executable: true,
        }],
        by_address: vec![(address, 0)],
        synthetic: false,
    }
}

#[test]
fn big_endian_vmi_distinguishes_virtual_imports_and_rejects_damaged_lists() {
    let sections = text_sections(0x1000);
    let mut inventory = Inventory::default();
    inventory.symbols.push(Item {
        name: "_ZTVN10__cxxabiv121__vmi_class_type_infoE".into(),
        address: Some(0x3000), size: 0, detail: String::new(), code: false,
    });
    let collect = |data: &[u8]| {
        let image = Image {
            refs: RefKind::new(false, 0, End::Big), arm: false, macho: false,
            spans: vec![Span { base: 0x2000, bytes: data, name: ".data.rel.ro" }],
            sections: &sections, inventory: &inventory,
            relocations: HashMap::from([
                (0x2014, Pointer { value: None, symbol: "_ZTS1C", function: false }),
                (0x2020, Pointer { value: None, symbol: "_ZTI1A", function: false }),
                (0x2028, Pointer { value: None, symbol: "_ZTI1B", function: false }),
            ]),
        };
        let mut tables = Tables::default();
        itanium::scan_image(&image, &mut tables);
        tables.rows.remove(&0x2008).unwrap()
    };
    let mut data = [0u8; 48];
    put(&mut data, 4, 0x2010u32.to_be_bytes());
    put(&mut data, 8, 0x1000u32.to_be_bytes());
    put(&mut data, 16, 0x3008u32.to_be_bytes());
    put(&mut data, 28, 2u32.to_be_bytes());
    put(&mut data, 36, ((-12i32 << 8) | 3).to_be_bytes());
    put(&mut data, 44, ((-8i32 << 8) | 2).to_be_bytes());
    let table = collect(&data);
    assert_eq!(serde_json::to_value(table).unwrap()["bases"], serde_json::json!([
        {"name": "A", "rtti": null, "offset": null, "virtual": true},
        {"name": "B", "rtti": null, "offset": -8, "virtual": false}
    ]));
    assert!(collect(&data[..47]).bases.is_empty());
    put(&mut data, 28, u32::MAX.to_be_bytes());
    assert!(collect(&data).bases.is_empty());
}

#[test]
fn msvc_rejects_invalid_self_reference_and_uses_negative_offset() {
    let base = 0x140000000u64;
    let mut data = [0u8; 512];
    put(&mut data, 0, (base + 0x2040).to_le_bytes());
    put(&mut data, 8, (base + 0x1000).to_le_bytes());
    put(&mut data, 0x40, 1u32.to_le_bytes());
    put(&mut data, 0x44, 16u32.to_le_bytes());
    put(&mut data, 0x4c, 0x20c0u32.to_le_bytes());
    put(&mut data, 0x50, 0x2060u32.to_le_bytes());
    put(&mut data, 0x54, 0x2040u32.to_le_bytes());
    put(&mut data, 0x68, 1u32.to_le_bytes());
    put(&mut data, 0x6c, 0x2080u32.to_le_bytes());
    put(&mut data, 0x80, 0x2090u32.to_le_bytes());
    put(&mut data, 0x90, 0x20c0u32.to_le_bytes());
    put(&mut data, 0xd0, *b".?AVChild@ns@@\0");
    let inventory = Inventory::default();
    let sections = text_sections(base + 0x1000);
    let collect = |bytes: &[u8]| {
        let image = Image {
            refs: RefKind::new(true, base, End::Little), arm: false, macho: false,
            spans: vec![Span { base: base + 0x2000, bytes, name: ".rdata" }],
            sections: &sections, inventory: &inventory, relocations: HashMap::new(),
        };
        let mut tables = Tables::default();
        msvc::collect(&image, &mut tables);
        tables.rows
    };
    let tables = collect(&data);
    let table = &tables[&(base + 0x2008)];
    assert_eq!(table.name, "ns::Child");
    assert_eq!(table.offset, Some(-16));
    assert_eq!(table.rtti, Some(base + 0x2040));
    assert_eq!(table.slots[0].target, Some(base + 0x1000));
    assert_eq!(table.type_id, Some(base + 0x20c0));
    assert!(table.bases.is_empty());

    // Child -> Left -> Ancestor，Child -> virtual Right。
    put(&mut data, 0x68, 4u32.to_le_bytes());
    put(&mut data, 0x94, 3u32.to_le_bytes());
    for (i, id) in [0x2100u32, 0x2120, 0x2140].into_iter().enumerate() {
        let at = 0x160 + 0x20 * i;
        put(&mut data, 0x84 + 4 * i, (0x2000 + at as u32).to_le_bytes());
        put(&mut data, at, id.to_le_bytes());
        put(&mut data, at + 12, (-1i32).to_le_bytes());
    }
    put(&mut data, 0x110, *b".?AVLeft@@\0");
    put(&mut data, 0x130, *b".?AVAncestor@@\0");
    put(&mut data, 0x150, *b".?AVRight@@\0");
    put(&mut data, 0x164, 1u32.to_le_bytes());
    put(&mut data, 0x168, 16u32.to_le_bytes());
    put(&mut data, 0x1ac, 8u32.to_le_bytes());
    put(&mut data, 0x1b0, 4u32.to_le_bytes());
    let tables = collect(&data);
    let parents = &tables[&(base + 0x2008)].bases;
    assert_eq!(parents.len(), 2);
    assert_eq!(parents[0].name, "Left");
    assert_eq!(parents[0].offset, Some(16));
    assert_eq!(parents[1].name, "Right");
    assert!(parents[1].is_virtual);
    assert_eq!(parents[1].offset, None);
    put(&mut data, 0x1a4, u32::MAX.to_le_bytes());
    assert!(collect(&data)[&(base + 0x2008)].bases.is_empty());
    put(&mut data, 0x1a4, 0u32.to_le_bytes());
    put(&mut data, 0x1a0, 0x20c0u32.to_le_bytes());
    assert!(collect(&data)[&(base + 0x2008)].bases.is_empty());
    data[0x54] = 0;
    assert!(collect(&data).is_empty());
}
