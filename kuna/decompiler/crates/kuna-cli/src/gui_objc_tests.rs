use super::super::{vtables, Inventory, Sections};
use object::{macho, File};

const BASE: u64 = 0x1_0000_0000;

fn put<const N: usize>(buf: &mut [u8], offset: usize, bytes: [u8; N]) {
    buf[offset..offset + N].copy_from_slice(&bytes);
}

// 一个类、一个外部类的分类。根指针、方法和选择子都通过同一条链解析。
#[test]
fn arm64_chained_methods_and_imported_category() {
    let mut bytes = vec![0u8; 0xa00];
    let sections = [
        (b"__text".as_slice(), 0x280u32, 0x20u64),
        (b"__objc_classlist", 0x300, 8),
        (b"__objc_catlist", 0x308, 8),
        (b"__objc_nlcatlist", 0x310, 8),
        (b"__objc_const", 0x400, 0x400),
    ];
    let size = 72 + 80 * sections.len() as u32;
    for (i, word) in [
        macho::MH_MAGIC_64, macho::CPU_TYPE_ARM64, 0, macho::MH_EXECUTE, 2, size + 16,
        macho::MH_PIE, 0, macho::LC_SEGMENT_64, size,
    ].into_iter().enumerate() {
        put(&mut bytes, i * 4, word.to_le_bytes());
    }
    put(&mut bytes, 40, *b"__TEXT");
    put(&mut bytes, 56, BASE.to_le_bytes());
    put(&mut bytes, 64, 0x1000u64.to_le_bytes());
    put(&mut bytes, 80, 0xa00u64.to_le_bytes());
    put(&mut bytes, 88, 5u32.to_le_bytes());
    put(&mut bytes, 92, 5u32.to_le_bytes());
    put(&mut bytes, 96, (sections.len() as u32).to_le_bytes());
    for (i, (name, offset, len)) in sections.into_iter().enumerate() {
        let at = 104 + 80 * i;
        bytes[at..at + name.len()].copy_from_slice(name);
        put(&mut bytes, at + 16, *b"__TEXT");
        put(&mut bytes, at + 32, (BASE + u64::from(offset)).to_le_bytes());
        put(&mut bytes, at + 40, len.to_le_bytes());
        put(&mut bytes, at + 48, offset.to_le_bytes());
    }
    for (i, word) in [macho::LC_DYLD_CHAINED_FIXUPS, 16, 0x900, 0x80].into_iter().enumerate() {
        put(&mut bytes, 32 + size as usize + i * 4, word.to_le_bytes());
    }
    // DYLD_CHAINED_PTR_64_OFFSET，单页链从 0x300 开始，绑定序号 0 指向 UIView。
    for (i, word) in [
        0u32, 28, 60, 64, 1, 1, 0, 1, 8, 24, (6 << 16) | 4096, 0, 0, 0, (0x300 << 16) | 1, 1,
    ].into_iter().enumerate() {
        put(&mut bytes, 0x900 + i * 4, word.to_le_bytes());
    }
    put(&mut bytes, 0x940, *b"_OBJC_CLASS_$_UIView\0");
    let pointers = [
        (0x300usize, 0x400u64), (0x308, 0x480), (0x310, 0x480),
        (0x400, 0x430), (0x420, 0x503), (0x450, 0x550),
        (0x480, 0x740), (0x488, 1 << 63), (0x490, 0x690),
        (0x518, 0x700), (0x520, 0x600), (0x570, 0x640),
        (0x608, 0x710), (0x618, 0x280), (0x620, 0x710), (0x630, 0x400),
        (0x680, 0x720), (0x698, 0x730), (0x6a8, 0x288),
    ];
    for (i, (slot, target)) in pointers.iter().copied().enumerate() {
        let delta = pointers.get(i + 1).map_or(0, |(next, _)| (next - slot) / 4);
        put(&mut bytes, slot, (target | ((delta as u64) << 51)).to_le_bytes());
    }
    put(&mut bytes, 0x600, ((2u64 << 32) | 24).to_le_bytes());
    put(&mut bytes, 0x640, ((1u64 << 32) | 0x8000_000c).to_le_bytes());
    put(&mut bytes, 0x648, (0x680i32 - 0x648).to_le_bytes());
    put(&mut bytes, 0x650, (0x284i32 - 0x650).to_le_bytes());
    put(&mut bytes, 0x690, ((1u64 << 32) | 24).to_le_bytes());
    put(&mut bytes, 0x700, *b"Canvas\0");
    put(&mut bytes, 0x710, *b"paint:\0");
    put(&mut bytes, 0x720, *b"shared\0");
    put(&mut bytes, 0x730, *b"layout:\0");
    put(&mut bytes, 0x740, *b"Layout\0");

    let file = File::parse(bytes.as_slice()).unwrap();
    let sections = Sections::new(&file);
    let (_, classes, _) = vtables::extract(&file, &sections, &Inventory::default());
    assert_eq!(classes.len(), 2);
    let canvas = &classes[0];
    assert_eq!((canvas.name.as_str(), canvas.address), ("Canvas", BASE + 0x400));
    assert_eq!(canvas.methods.len(), 2);
    let paint = &canvas.methods[0];
    assert_eq!((paint.class_method, paint.selector.as_str(), paint.imp), (false, "paint:", BASE + 0x280));
    let shared = &canvas.methods[1];
    assert_eq!((shared.class_method, shared.selector.as_str(), shared.imp), (true, "shared", BASE + 0x284));
    assert_eq!(shared.selector_va, BASE + 0x720);
    let category = &classes[1];
    assert_eq!((category.name.as_str(), category.address), ("UIView(Layout)", BASE + 0x480));
    let layout = &category.methods[0];
    assert_eq!((layout.class_method, layout.selector.as_str(), layout.imp), (false, "layout:", BASE + 0x288));
}
