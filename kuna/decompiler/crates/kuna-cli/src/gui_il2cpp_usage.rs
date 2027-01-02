use super::Image;
use object::SectionKind;

const LIMIT: usize = 500_000;

// v27+ 的待初始化槽包含奇数令牌。保留槽的 VA，不能把令牌当作指针。
fn token(raw: u64) -> Option<u32> {
    let token = u32::try_from(raw).ok()?;
    ((1..=6).contains(&(token >> 29)) && token & 1 != 0 && (token & 0x1fff_ffff) >> 1 < 1_000_000)
        .then_some(token)
}

pub(super) fn encoded(image: &Image<'_>) -> Vec<(u64, u32)> {
    let width = image.refs.ptr_size();
    let mut result = Vec::new();
    for span in &image.spans {
        let Some(section) = image.sections.at(span.base, 1) else {
            continue;
        };
        if section.executable || !(section.kind == SectionKind::Data || span.name == "__data") {
            continue;
        }
        let skip = span.base.wrapping_neg() as usize % width;
        let Some(bytes) = span.bytes.get(skip..) else {
            continue;
        };
        for (i, word) in bytes.chunks_exact(width).enumerate() {
            let Some(value) = token(image.refs.read_ptr(word)) else {
                continue;
            };
            let address = span.base + (skip + i * width) as u64;
            if address != 0 && !image.relocations.contains_key(&address) {
                if result.len() == LIMIT {
                    return Vec::new();
                }
                result.push((address, value));
            }
        }
    }
    result
}

// v24 的索引是 destinationIndex，空槽不可删除或重排。
pub(super) fn slots(image: &Image<'_>, registration: u64) -> Vec<u64> {
    let width = image.width();
    let Some(count @ 1..=500_000) = image.raw(registration + 14 * width) else {
        return Vec::new();
    };
    let Some(table) = super::Table::read(image, registration + 15 * width, count as usize) else {
        return Vec::new();
    };
    (0..table.count)
        .map(|i| {
            table
                .entry(image, i)
                .filter(|&va| {
                    va != 0
                        && va % width == 0
                        && image.sections.at(va, width).is_some_and(|s| {
                            !s.executable
                                && matches!(
                                    s.kind,
                                    SectionKind::Data | SectionKind::UninitializedData
                                )
                        })
                })
                .unwrap_or(0)
        })
        .collect()
}

pub(super) fn method_specs(image: &Image<'_>, registration: u64) -> Vec<u32> {
    let width = image.width();
    let Some(count @ 1..=500_000) = image.raw(registration + 8 * width) else {
        return Vec::new();
    };
    let Some(va) = image
        .pointer(registration + 9 * width)
        .and_then(|p| p.value)
    else {
        return Vec::new();
    };
    let Some(data) = image
        .span(va)
        .and_then(|s| s.from(va))
        .and_then(|b| b.get(..count as usize * 12))
    else {
        return Vec::new();
    };
    data.chunks_exact(12)
        .map(|r| image.refs.read_u32(r))
        .collect()
}

#[test]
fn token_must_fit_the_slot_encoding() {
    assert_eq!(token(0xa000_0001), Some(0xa000_0001));
    for raw in [0, 1, 0x2000_0002, 0xe000_0001, 0x1_a000_0001, 0xa01e_8481] {
        assert_eq!(token(raw), None);
    }
}
