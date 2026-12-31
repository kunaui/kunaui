use super::{Base, Image, Span, Table, Tables, MAX_NAME, MAX_SCAN_BYTES};
use kuna_analysis::analyzers::demangle::{demangle_raw, demangle_rtti_class_name};
use kuna_analysis::analyzers::rtti::models::{
    BaseClassDescriptor, ClassHierarchyDescriptor, CompleteObjectLocator, ImageBytes, TypeDescriptor,
};
use std::collections::BTreeMap;

struct Locator {
    address: u64,
    offset: i64,
    type_id: u64,
    hierarchy: ClassHierarchyDescriptor,
}

fn type_name(image: &Image<'_>, bytes: &ImageBytes<'_>, id: u64) -> Option<String> {
    id.checked_add(image.refs.type_descriptor_name_offset())?;
    let descriptor = TypeDescriptor::read(bytes, &image.refs, id)?;
    demangle_rtti_class_name(&descriptor.mangled_name).filter(|name| name.len() <= MAX_NAME)
}

// COL 内部字段在 PE32+ 中为 RVA，表前的元指针始终是完整 VA。
fn locator(image: &Image<'_>, bytes: &ImageBytes<'_>, at: u64) -> Option<(String, Locator)> {
    let refs = &image.refs;
    let header = image.span(at)?.from(at)?.get(..if refs.is64 { 24 } else { 20 })?;
    if refs.read_u32(header) != u32::from(refs.is64)
        || (refs.is64 && refs.resolve_ref(&header[20..])? != at)
    {
        return None;
    }
    let col = CompleteObjectLocator::read(bytes, refs, at)?;
    col.p_class_hierarchy.checked_add(16)?;
    let hierarchy = ClassHierarchyDescriptor::read(bytes, refs, col.p_class_hierarchy)?;
    let first = refs.resolve_ref(bytes.read(hierarchy.p_base_class_array, 4)?)?;
    let base = BaseClassDescriptor::read(bytes, refs, first)?;
    if base.p_type_descriptor != col.p_type_descriptor {
        return None;
    }
    let type_id = col.p_type_descriptor;
    let name = type_name(image, bytes, type_id)?;
    let offset = -i64::from(refs.read_u32(&header[4..]));
    Some((name, Locator { address: at, offset, type_id, hierarchy }))
}

fn bases(image: &Image<'_>, bytes: &ImageBytes<'_>, locator: &Locator, reads: &mut usize) -> Option<Vec<Base>> {
    let refs = &image.refs;
    let hierarchy = &locator.hierarchy;
    let count = hierarchy.num_base_classes as usize;
    if count == 1 { return None }
    let array = bytes.read(hierarchy.p_base_class_array, count * 4)?;
    let root = refs.resolve_ref(array)?;
    if refs.read_u32(&bytes.read(root, 8)?[4..]) as usize != count - 1 {
        return None;
    }
    // RTTI2 按先序存储，跳过每个直接基类的 numContainedBases 个后代。
    let mut index = 1;
    let mut bases = Vec::new();
    while index < count {
        super::reserve_bases(reads, 1)?;
        let address = refs.resolve_ref(&array[index * 4..])?;
        let record = bytes.read(address, 24)?;
        let id = refs.resolve_ref(record)?;
        let descendants = refs.read_u32(&record[4..]) as usize;
        if id == locator.type_id || descendants >= count - index { return None }
        let mdisp = refs.read_u32(&record[8..]) as i32;
        let pdisp = refs.read_u32(&record[12..]) as i32;
        if pdisp < -1 { return None }
        // 虚基要通过 vbtable 定位，mdisp 只是调整量。
        let is_virtual = pdisp != -1 || refs.read_u32(&record[20..]) & 0x10 != 0;
        bases.push(Base {
            name: type_name(image, bytes, id)?,
            rtti: Some(id),
            offset: (!is_virtual).then_some(i64::from(mdisp)),
            is_virtual,
        });
        index += 1 + descendants;
    }
    Some(bases)
}

fn symbol_class(raw: &str) -> Option<String> {
    if raw.len() > MAX_NAME || !raw.starts_with("??_7") {
        return None;
    }
    let demangled = demangle_raw(raw)?;
    let (name, _) = demangled.split_once("::`vftable'")?;
    let name = name.strip_prefix("const ").unwrap_or(name);
    Some(name.to_owned())
}

fn add(
    tables: &mut Tables,
    image: &Image<'_>,
    bytes: &ImageBytes<'_>,
    symbols: &BTreeMap<u64, &str>,
    span: Span<'_>,
    address: u64,
    name: String,
    locator: Option<Locator>,
) {
    let end = symbols.range(address + 1..).next().map_or(span.end(), |(&next, _)| next.min(span.end()));
    tables.add(image, Table {
        name,
        address,
        abi: "MSVC",
        offset: locator.as_ref().map(|col| col.offset),
        rtti: locator.as_ref().map(|col| col.address),
        type_id: locator.as_ref().map(|col| col.type_id),
        bases: Vec::new(),
        slots: Vec::new(),
    }, end, |reads| bases(image, bytes, locator.as_ref()?, reads));
}

pub(super) fn collect(image: &Image<'_>, tables: &mut Tables) {
    let symbols: BTreeMap<_, _> = image.inventory.symbols.iter().chain(&image.inventory.exports)
        .filter(|s| s.name.starts_with("??_7"))
        .filter_map(|s| Some((s.address?, s.name.as_ref())))
        .collect();
    let bytes = ImageBytes::from_spans(image.spans.iter().map(|s| (s.base, s.bytes)).collect());
    let width = image.width();
    let mut remaining = MAX_SCAN_BYTES;
    for &span in &image.spans {
        if remaining == 0 || tables.full() { break }
        if !span.name.starts_with(".rdata") { continue }
        let len = remaining.min(span.bytes.len());
        remaining -= len;
        let Some(start) = span.base.checked_next_multiple_of(width) else { continue };
        let mut at = start;
        let end = span.base + len as u64;
        while end.saturating_sub(at) >= width * 2 && !tables.full() {
            let ptr = image.refs.read_ptr(&span.bytes[(at - span.base) as usize..]);
            at += width;
            if ptr < span.base || ptr >= span.end() || ptr % 4 != 0 { continue }
            let Some((name, col)) = locator(image, &bytes, ptr) else { continue };
            add(tables, image, &bytes, &symbols, span, at, name, Some(col));
        }
    }
    // /GR- 没有 COL，只接受显式导出或 COFF 符号。
    for (&address, raw) in &symbols {
        if tables.full() { break }
        if tables.rows.contains_key(&address) { continue }
        let Some(span) = image.span(address) else { continue };
        let Some(name) = symbol_class(raw) else { continue };
        add(tables, image, &bytes, &symbols, span, address, name, None);
    }
}
