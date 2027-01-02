use super::{Image, MAX_SCAN_BYTES};
use serde::Serialize;
use std::collections::HashMap;

#[path = "gui_il2cpp_usage.rs"]
mod usage;

const MAX_TYPES: usize = 1_000_000;
const MAX_CLASSES: usize = 262_144;
const MAX_OFFSETS: usize = 2_000_000;
const MAX_GENERIC_ARGS: usize = 2_000_000;
const MAX_ARITY: usize = 4096;
const MAX_TAIL: usize = 4096;
const PTR: u8 = 0x0f;
const VALUETYPE: u8 = 0x11;
const CLASS: u8 = 0x12;
const VAR: u8 = 0x13;
const GENERICINST: u8 = 0x15;
const SZARRAY: u8 = 0x1d;
const MVAR: u8 = 0x1e;

#[derive(Serialize)]
pub struct Runtime {
    width: u8,
    types: Vec<Type>,
    offsets: Vec<Vec<i32>>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    usages: Vec<(u64, u32)>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    usage_slots: Vec<u64>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    method_specs: Vec<u32>,
}

#[derive(Serialize)]
struct Type {
    bits: u32,
    class_index: Option<u32>,
    element: Option<u32>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    generic_args: Vec<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    parameter: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    definition: Option<u32>,
}

impl Type {
    fn kind(&self) -> u8 {
        (self.bits >> 16) as u8
    }
}

#[derive(Clone, Copy)]
struct Table {
    base: u64,
    count: usize,
}

impl Table {
    fn read(image: &Image<'_>, at: u64, count: usize) -> Option<Self> {
        let base = image.pointer(at)?.value?;
        if base == 0 || base % image.width() != 0 {
            return None;
        }
        image
            .span(base)?
            .from(base)?
            .get(..count * image.refs.ptr_size())?;
        Some(Self { base, count })
    }

    fn entry(self, image: &Image<'_>, index: usize) -> Option<u64> {
        image
            .pointer(self.base + index as u64 * image.width())?
            .value
    }
}

struct Registration {
    types: Table,
    fields: Table,
    sizes: Table,
}

impl Registration {
    fn read(image: &Image<'_>, at: u64, bytes: &[u8]) -> Option<Self> {
        let width = image.refs.ptr_size();
        let count = |i: usize| super::il2cpp::count_word(image, &bytes[i * width..]);
        let classes = count(10)?;
        if !(1..=MAX_CLASSES).contains(&classes) || count(12)? != classes {
            return None;
        }
        let types = count(6)?;
        if !(classes..=MAX_TYPES).contains(&types) {
            return None;
        }
        let table = |i: u64, n| Table::read(image, at + i * image.width(), n);
        let types = table(7, types)?;
        let fields = table(11, classes)?;
        let sizes = table(13, classes)?;
        if types.base == fields.base || types.base == sizes.base || fields.base == sizes.base {
            return None;
        }
        Some(Self {
            types,
            fields,
            sizes,
        })
    }

    fn descriptor(&self, image: &Image<'_>, index: usize) -> Option<Type> {
        let va = self.types.entry(image, index)?;
        if va == 0 || va % image.width() != 0 {
            return None;
        }
        let width = image.refs.ptr_size();
        let bytes = image.span(va)?.from(va)?.get(..width + 4)?;
        let bits = image.refs.read_u32(&bytes[width..]);
        let mut ty = Type {
            bits,
            class_index: None,
            element: None,
            generic_args: Vec::new(),
            parameter: None,
            definition: None,
        };
        match ty.kind() {
            CLASS | VALUETYPE => {
                let class = image.refs.read_ptr(bytes) as u32;
                if class as usize >= self.sizes.count {
                    return None;
                }
                ty.class_index = Some(class);
            }
            VAR | MVAR => ty.parameter = Some(image.refs.read_ptr(bytes) as u32),
            0x01..=0x21 | 0x40 | 0x41 | 0x45 | 0x55 => {}
            _ => return None,
        }
        Some(ty)
    }

    // 泛型参数表也常有相同的计数，必须能关联到真实的类型定义。
    fn read_types(&self, image: &Image<'_>, types: &mut Vec<Type>) -> Option<()> {
        types.clear();
        let mut has_class = false;
        for i in 0..self.types.count {
            let ty = self.descriptor(image, i)?;
            has_class |= ty.class_index.is_some();
            types.push(ty);
        }
        if !has_class {
            return None;
        }
        for i in 0..self.sizes.count {
            let va = self.sizes.entry(image, i)?;
            if va == 0 || va % 4 != 0 {
                return None;
            }
            image.span(va)?.from(va)?.get(..16)?;
        }
        Some(())
    }

    fn generic(
        image: &Image<'_>,
        va: u64,
        indices: &HashMap<u64, u32>,
        types: &[Type],
        remaining: &mut usize,
    ) -> Option<(u32, Vec<u32>)> {
        // 新版 Il2CppGenericClass 以类型指针和 context.class_inst 开头。
        let class = Table::read(image, va, 2)?;
        let index = *indices.get(&class.entry(image, 0)?)?;
        let definition = types[index as usize].class_index?;
        let inst = class.entry(image, 1)?;
        if inst == 0 || inst % image.width() != 0 {
            return None;
        }
        let bytes = image
            .span(inst)?
            .from(inst)?
            .get(..2 * image.refs.ptr_size())?;
        let count = image.refs.read_u32(bytes) as usize;
        if !(1..=MAX_ARITY).contains(&count) {
            return None;
        }
        let argv = Table::read(image, inst + image.width(), count)?;
        // 无效参数也消耗预算，不返回残缺列表。
        *remaining = remaining.checked_sub(count)?;
        let mut args = Vec::with_capacity(count);
        for i in 0..count {
            args.push(*indices.get(&argv.entry(image, i)?)?);
        }
        Some((definition, args))
    }

    fn resolve_references(&self, image: &Image<'_>, types: &mut [Type]) -> Option<()> {
        if !types
            .iter()
            .any(|ty| matches!(ty.kind(), PTR | SZARRAY | GENERICINST))
        {
            return Some(());
        }
        let mut indices = HashMap::with_capacity(self.types.count);
        for i in 0..self.types.count {
            let va = self.types.entry(image, i)?;
            indices.entry(va).or_insert(i as u32);
        }
        let mut remaining = MAX_GENERIC_ARGS;
        for i in 0..types.len() {
            match types[i].kind() {
                PTR | SZARRAY => {
                    let va = self.types.entry(image, i)?;
                    types[i].element = image
                        .pointer(va)?
                        .value
                        .and_then(|v| indices.get(&v).copied());
                }
                GENERICINST => {
                    let va = self.types.entry(image, i)?;
                    if let Some((definition, args)) =
                        Self::generic(image, va, &indices, types, &mut remaining)
                    {
                        types[i].definition = Some(definition);
                        types[i].generic_args = args;
                    }
                }
                _ => {}
            }
        }
        Some(())
    }

    fn read_offsets(&self, image: &Image<'_>) -> Option<Vec<Vec<i32>>> {
        let mut rows = vec![Vec::new(); self.fields.count];
        let mut locations = Vec::new();
        for i in 0..self.fields.count {
            if let Some(va) = self.fields.entry(image, i) {
                if va != 0 && va % 4 == 0 && image.span(va).is_some() {
                    locations.push((va, i));
                }
            }
        }
        // 按地址倒序，折叠相同指针时仍保留每个类的行号。
        locations.sort_unstable();
        let mut remaining = MAX_OFFSETS;
        let mut next = None;
        while let Some((va, index)) = locations.pop() {
            let span = image.span(va)?;
            let bytes = span.from(va)?;
            let limit = match next {
                Some(end) if end <= span.end() => ((end - va) / 4) as usize,
                _ => MAX_TAIL,
            };
            let count = limit.min(bytes.len() / 4);
            remaining = remaining.checked_sub(count)?;
            rows[index] = bytes[..count * 4]
                .chunks_exact(4)
                .map(|b| image.refs.read_u32(b) as i32)
                .collect();
            while let Some(&(same, other)) = locations.last() {
                if same != va {
                    break;
                }
                remaining = remaining.checked_sub(count)?;
                rows[other] = rows[index].clone();
                locations.pop();
            }
            next = Some(va);
        }
        Some(rows)
    }
}

pub(super) fn scan(image: &Image<'_>) -> Option<Runtime> {
    let width = image.refs.ptr_size();
    let mut found = None;
    let mut candidate = Vec::new();
    let mut left = MAX_SCAN_BYTES;
    let mut reads = 4 * MAX_TYPES;
    for span in &image.spans {
        left = left.checked_sub(span.bytes.len())?;
        let skip = span.base.wrapping_neg() as usize % width;
        for offset in (skip..span.bytes.len().saturating_sub(14 * width - 1)).step_by(width) {
            let at = span.base + offset as u64;
            let Some(reg) = Registration::read(image, at, &span.bytes[offset..]) else {
                continue;
            };
            // 损坏候选也占读取预算，超限时无法证明唯一性。
            reads = reads.checked_sub(reg.types.count + reg.sizes.count)?;
            if reg.read_types(image, &mut candidate).is_some() {
                if found.is_some() {
                    return None;
                }
                found = Some((at, reg, std::mem::take(&mut candidate)));
            }
        }
    }
    let (at, reg, mut types) = found?;
    reg.resolve_references(image, &mut types)?;
    Some(Runtime {
        width: width as u8,
        types,
        offsets: reg.read_offsets(image)?,
        usages: usage::encoded(image),
        usage_slots: usage::slots(image, at),
        method_specs: usage::method_specs(image, at),
    })
}

#[cfg(test)]
mod tests {
    use super::super::{End, Inventory, Pointer, RefKind, Sections, Span};
    use super::*;
    use serde_json::json;

    const BASE: u64 = 0x1000;

    struct Fixture {
        refs: RefKind,
        bytes: Vec<u8>,
    }

    impl Fixture {
        fn put(&mut self, at: usize, value: u64, n: usize) {
            let out = &mut self.bytes[at..at + n];
            match self.refs.end {
                End::Little => out.copy_from_slice(&value.to_le_bytes()[..n]),
                End::Big => out.copy_from_slice(&value.to_be_bytes()[8 - n..]),
            }
        }

        fn new(is64: bool, end: End) -> Self {
            let refs = RefKind::new(is64, 0, end);
            let w = refs.ptr_size();
            let mut f = Self {
                refs,
                bytes: vec![0; 0x288],
            };
            f.put(6 * w, 6, 4);
            f.put(10 * w, 4, 4);
            f.put(11 * w, BASE + 0x140, w);
            f.put(12 * w, 4, 4);
            f.put(13 * w, BASE + 0x160, w);
            for (i, (data, bits)) in [
                (0xfeed_1234_0000_0002, 0x4012_0016),
                (3, 0x11_0000),
                (0, 0x1d_0000),
                (BASE + 0x1a0, 0x0f_0000),
                (BASE + 0x181, 0x1d_0000),
                (2, 0x08_0000),
            ]
            .into_iter()
            .enumerate()
            {
                let at = 0x180 + 16 * i;
                f.put(0x100 + i * w, BASE + at as u64, w);
                f.put(at, data, w);
                f.put(at + w, bits, 4);
            }
            for (i, off) in [0x280, 0, 0x270, 0x270].into_iter().enumerate() {
                if off != 0 {
                    f.put(0x140 + i * w, BASE + off, w);
                }
                f.put(0x160 + i * w, BASE + 0x1f0, w);
            }
            for (i, value) in [0, 8, 32, 40, 7, 0xffff_fffb].into_iter().enumerate() {
                f.put(0x270 + 4 * i, value, 4);
            }
            f
        }

        fn generic(is64: bool, end: End) -> Self {
            let mut f = Self::new(is64, end);
            let w = f.refs.ptr_size();
            f.put(0x1b0, 0, w);
            f.put(0x1b0 + w, 0x1e_0000, 4);
            f.put(0x1c0, BASE + 0x200, w);
            f.put(0x1c0 + w, 0x15_0000, 4);
            f.put(0x1d0, 3589, w);
            f.put(0x1d0 + w, 0x13_0000, 4);
            f.put(0x200, BASE + 0x190, w);
            f.put(0x200 + w, BASE + 0x220, w);
            f.put(0x220, 3, 4);
            f.put(0x220 + w, BASE + 0x240, w);
            f.put(0x240, BASE + 0x1d0, w);
            f.put(0x240 + w, BASE + 0x1b0, w);
            f.put(0x240 + 2 * w, BASE + 0x1a0, w);
            f
        }

        fn decode(&self) -> Option<Runtime> {
            self.decode_with(&[])
        }

        fn decode_with(&self, extra: &[(u64, u64)]) -> Option<Runtime> {
            let sections = Sections {
                rows: vec![],
                by_address: vec![],
                synthetic: false,
            };
            let pointer = |value| Pointer {
                value: Some(value),
                symbol: "",
                function: false,
            };
            let mut relocations = HashMap::from([
                (BASE + 7 * self.refs.ptr_size() as u64, pointer(BASE + 0x100)),
                (BASE + 0x1a0, pointer(BASE + 0x180)),
            ]);
            for &(at, target) in extra {
                relocations.insert(BASE + at, pointer(BASE + target));
            }
            scan(&Image {
                refs: self.refs,
                arm: false,
                macho: false,
                spans: vec![Span {
                    base: BASE,
                    bytes: &self.bytes,
                    name: ".data",
                }],
                inventory: &Inventory::default(),
                sections: &sections,
                relocations,
            })
        }
    }

    #[test]
    fn preserves_native_indices_and_signed_offsets_across_pointer_widths() {
        for (is64, end) in [(true, End::Little), (false, End::Big), (true, End::Big)] {
            let runtime = Fixture::new(is64, end).decode().unwrap();
            assert_eq!(
                serde_json::to_value(runtime).unwrap(),
                json!({
                    "width": if is64 { 8 } else { 4 },
                    "types": [
                        {"bits": 0x4012_0016, "class_index": 2, "element": null},
                        {"bits": 0x11_0000, "class_index": 3, "element": null},
                        {"bits": 0x1d_0000, "class_index": null, "element": 0},
                        {"bits": 0x0f_0000, "class_index": null, "element": 2},
                        {"bits": 0x1d_0000, "class_index": null, "element": null},
                        {"bits": 0x08_0000, "class_index": null, "element": null}
                    ],
                    "offsets": [[7, -5], [], [0, 8, 32, 40], [0, 8, 32, 40]]
                })
            );
        }
    }

    #[test]
    fn distinguishes_definition_parameter_and_registered_argument_indices() {
        for (is64, end) in [(true, End::Little), (false, End::Big), (true, End::Big)] {
            let runtime = Fixture::generic(is64, end).decode().unwrap();
            let types = serde_json::to_value(runtime.types).unwrap();
            assert_eq!(types[3]["parameter"], 0);
            assert_eq!(types[5]["parameter"], 3589);
            assert_eq!(
                types[4],
                json!({
                    "bits": 0x15_0000, "class_index": null, "element": null,
                    "definition": 3, "generic_args": [5, 3, 2]
                })
            );
        }
    }

    #[test]
    fn follows_relocations_at_every_generic_pointer() {
        let mut f = Fixture::generic(true, End::Little);
        let links = [
            (0x100, 0x180),
            (0x120, 0x1c0),
            (0x1c0, 0x200),
            (0x200, 0x180),
            (0x208, 0x220),
            (0x228, 0x240),
            (0x240, 0x1c0),
            (0x248, 0x180),
        ];
        for &(at, _) in &links {
            f.put(at as usize, 0, 8);
        }
        let runtime = f.decode_with(&links).unwrap();
        assert_eq!(runtime.types[4].definition, Some(2));
        assert_eq!(runtime.types[4].generic_args, [4, 0, 2]);
    }

    #[test]
    fn bounds_generic_arity_even_when_all_pointers_resolve() {
        let mut f = Fixture::generic(true, End::Little);
        let count = MAX_ARITY + 1;
        f.bytes.resize(0x300 + 8 * count, 0);
        f.put(0x220, count as u64, 4);
        f.put(0x228, BASE + 0x300, 8);
        for i in 0..count {
            f.put(0x300 + 8 * i, BASE + 0x180, 8);
        }
        assert!(f.decode().unwrap().types[4].generic_args.is_empty());
    }

    #[test]
    fn drops_incomplete_generics_without_discarding_registered_types() {
        for (at, bad) in [
            (0x1c0, u64::MAX - 7),
            (0x200, BASE + 0x1d0),
            (0x200, BASE + 0x260),
            (0x208, BASE + 0x221),
            (0x208, BASE + 0x280),
            (0x220, 0),
            (0x228, BASE + 0x278),
            (0x250, BASE + 0x260),
        ] {
            let mut f = Fixture::generic(true, End::Little);
            f.bytes.copy_within(0x190..0x1a0, 0x260);
            f.put(at, bad, 8);
            let runtime = f.decode().unwrap();
            assert_eq!(runtime.types[0].class_index, Some(2));
            assert_eq!(runtime.types[4].definition, None, "invalid value at {at:#x}");
            assert!(runtime.types[4].generic_args.is_empty());
        }
    }

    #[test]
    fn rejects_ambiguous_and_broken_registrations() {
        let mut f = Fixture::new(true, End::Little);
        f.bytes.copy_within(..14 * 8, 0x80);
        f.put(0x80 + 7 * 8, BASE + 0x100, 8);
        assert!(f.decode().is_none());
        for (at, bad) in [
            (6 * 8, MAX_TYPES as u64 + 1),
            (10 * 8, 3),
            (11 * 8, BASE + 0x280),
            (13 * 8, 0),
            (0x100, BASE + 0x280),
            (0x160, BASE + 0x280),
            (0x180, 4),
        ] {
            let mut f = Fixture::new(true, End::Little);
            f.put(at, bad, 8);
            assert!(f.decode().is_none(), "invalid value at {at:#x}");
        }
    }

    #[test]
    fn bounds_last_offset_row_and_keeps_missing_rows_empty() {
        let mut f = Fixture::new(false, End::Little);
        f.bytes.resize(0x280 + (MAX_TAIL + 1) * 4, 0);
        f.put(0x144, 0xffff_fffc, 4);
        let runtime = f.decode().unwrap();
        assert_eq!(runtime.offsets[0].len(), MAX_TAIL);
        assert_eq!(&runtime.offsets[0][..2], &[7, -5]);
        assert!(runtime.offsets[1].is_empty());
    }
}
