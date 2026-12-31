use super::{Image, SectionKind, MAX_SCAN_BYTES};
use serde::Serialize;

const MAX_METHODS: usize = 1_000_000;
const MAX_MODULES: usize = 4096;

#[derive(Serialize)]
pub struct CodeModule {
    name: String,
    methods: Vec<u64>,
}

// 先查映像名后缀，普通 ELF 无需建立重定位表。
pub(super) fn possible(image: &Image<'_>) -> bool {
    if image.sections.synthetic {
        return false;
    }
    let mut left = MAX_SCAN_BYTES;
    for span in &image.spans {
        let n = left.min(span.bytes.len());
        if span.bytes[..n].windows(5).any(|b| b == b".dll\0") {
            return true;
        }
        left -= n;
        if left == 0 {
            break;
        }
    }
    false
}

fn module(image: &Image<'_>, at: u64, count: usize, budget: &mut usize) -> Option<CodeModule> {
    let width = image.width();
    let name_va = image.pointer(at)?.value?;
    let raw = image.span(name_va)?.from(name_va)?;
    let end = raw.iter().take(512).position(|&b| b == 0)?;
    let name = std::str::from_utf8(&raw[..end]).ok()?;
    if !name.ends_with(".dll")
        || name.len() == 4
        || name.contains(['/', '\\'])
        || name.chars().any(char::is_control)
    {
        return None;
    }
    let table = image.pointer(at + 2 * width)?.value?;
    if table == 0 || table % width != 0 {
        return None;
    }
    let span = image.span(table)?;
    span.from(table)?.get(..count * width as usize)?;
    // 抽象、泛型方法可以留空，不能移动后续槽号。
    let mut methods = Vec::new();
    for i in 0..count {
        *budget = budget.checked_sub(1)?;
        let raw = image.in_span(span, table + i as u64 * width).value?;
        let target = if image.arm { raw & !1 } else { raw };
        if raw != 0 {
            let code = image.sections.at(target, 1)?;
            if target == 0 || !code.executable || code.kind != SectionKind::Text {
                return None;
            }
        }
        methods.push(target);
    }
    if methods.iter().all(|&v| v == 0) {
        return None;
    }
    Some(CodeModule {
        name: name.to_owned(),
        methods,
    })
}

pub type Metadata = (Vec<CodeModule>, Option<super::Runtime>);

// 计数是 int32，64 位映像在其后补齐一字。
pub(super) fn count_word(image: &Image<'_>, bytes: &[u8]) -> Option<usize> {
    if image.refs.is64 && image.refs.read_u32(&bytes[4..]) != 0 {
        return None;
    }
    Some(image.refs.read_u32(bytes) as usize)
}

pub(super) fn collect(image: &Image<'_>) -> Metadata {
    let modules = scan(image);
    let runtime = if modules.is_empty() {
        None
    } else {
        super::il2cpp_runtime::scan(image)
    };
    (modules, runtime)
}

fn scan(image: &Image<'_>) -> Vec<CodeModule> {
    let mut result = Vec::new();
    let width = image.width() as usize;
    let mut budget = MAX_METHODS;
    let mut left = MAX_SCAN_BYTES;
    for span in &image.spans {
        let size = span.bytes.len().min(left);
        left -= size;
        let skip = span.base.wrapping_neg() as usize % width;
        // 模块头依次为映像名指针、槽数、方法指针表。
        for offset in (skip..size.saturating_sub(3 * width - 1)).step_by(width) {
            let Some(count) = count_word(image, &span.bytes[offset + width..]) else {
                continue;
            };
            if count == 0 || count > MAX_METHODS {
                continue;
            }
            if let Some(entry) = module(image, span.base + offset as u64, count, &mut budget) {
                result.push(entry);
            }
            // 达到上限时不能确认映像唯一性。
            if budget == 0 || result.len() >= MAX_MODULES {
                return Vec::new();
            }
        }
        if left == 0 {
            break;
        }
    }
    result
}

#[cfg(test)]
mod tests {
    use super::super::super::{Item, Section, Sections};
    use super::super::{End, Inventory, Pointer, RefKind, Span};
    use super::*;
    use std::collections::HashMap;

    #[test]
    fn relocated_thumb_slots_preserve_holes_and_reject_invalid_targets() {
        let mut sections = Sections {
            rows: vec![Section {
                row: Item {
                    name: ".text".into(),
                    address: Some(0x1000),
                    size: 16,
                    detail: String::new(),
                    code: true,
                },
                kind: SectionKind::Text,
                index: 1,
                executable: true,
            }],
            by_address: vec![(0x1000, 0)],
            synthetic: false,
        };
        let inventory = Inventory::default();
        let mut data = [0u8; 64];
        data[..9].copy_from_slice(b"Game.dll\0");
        data[20] = 3;
        data[24..28].copy_from_slice(&0x2020u32.to_le_bytes());
        data[32..36].copy_from_slice(&0x1001u32.to_le_bytes());
        data[40..44].copy_from_slice(&0x1005u32.to_le_bytes());
        let collect = |bytes: &[u8], sections: &Sections<'_>| {
            let image = Image {
                refs: RefKind::new(false, 0, End::Little),
                arm: true,
                macho: false,
                spans: vec![Span {
                    base: 0x2000,
                    bytes,
                    name: ".data",
                }],
                sections,
                inventory: &inventory,
                relocations: HashMap::from([(
                    0x2010,
                    Pointer {
                        value: Some(0x2000),
                        symbol: "",
                        function: false,
                    },
                )]),
            };
            assert!(possible(&image));
            let (modules, runtime) = super::collect(&image);
            assert!(runtime.is_none());
            modules
        };
        let entries = collect(&data, &sections);
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].name, "Game.dll");
        assert_eq!(entries[0].methods, [0x1000, 0, 0x1004]);
        assert!(collect(&data[..43], &sections).is_empty());
        sections.rows[0].executable = false;
        assert!(collect(&data, &sections).is_empty());
        sections.rows[0].executable = true;
        data[40] = 0x11;
        assert!(collect(&data, &sections).is_empty());
    }
}
