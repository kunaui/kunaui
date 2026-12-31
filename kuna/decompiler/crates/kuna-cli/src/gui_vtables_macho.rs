use super::{itanium, objc, Image, Inventory, Pointer, Sections, Tables, MAX_RELOCS};
use kuna_analysis::loader::format::macho::{resolve_chained_fixups, resolve_dyld_info_binds};
use kuna_analysis::objc::sections::MachoImage;
use object::{File, Object};

pub(super) fn table_section(name: &str) -> bool {
    matches!(name, "__const" | "__data" | "__auth_const" | "__auth")
}

fn bind<'a>(image: &mut Image<'a>, at: u64, raw_name: &'a str, chained: bool) {
    let Some(raw) = image.raw(at) else { return };
    let symbol = image.symbol_name(raw_name);
    let function = matches!(symbol, "__cxa_pure_virtual" | "__cxa_deleted_virtual")
        || symbol.starts_with("_ZN")
        || symbol.starts_with("_ZTh")
        || symbol.starts_with("_ZTv")
        || symbol.starts_with("_ZTc");
    // 普通弱绑定可保留本地实现的地址。链式绑定的原值是编码后的序号。
    let value = (!chained && raw != 0 && image.sections.at(raw, 1).is_some()).then_some(raw);
    image.relocations.insert(at, Pointer { value, symbol, function });
}

pub(super) fn collect(
    file: &File<'_>,
    bytes: &[u8],
    sections: &Sections<'_>,
    inventory: &Inventory<'_>,
    tables: &mut Tables,
    metadata: &mut super::il2cpp::Metadata,
) -> Vec<objc::Class> {
    let chains = resolve_chained_fixups(file, bytes);
    let binds = resolve_dyld_info_binds(file, bytes);
    let mut image = Image::new(file, sections, inventory);
    for (&at, name) in binds.iter().take(MAX_RELOCS) {
        bind(&mut image, at, name, false);
    }
    for (at, import) in chains.binds().take(MAX_RELOCS - image.relocations.len()) {
        if let Ok(name) = std::str::from_utf8(&import.name) {
            bind(&mut image, at, name, true);
        }
    }
    for (at, target) in chains.rebases() {
        if image.relocations.len() >= MAX_RELOCS { break }
        if image.span(at).is_some_and(|s| table_section(s.name)) {
            image.relocations.insert(at, Pointer { value: Some(target), symbol: "", function: false });
        }
    }
    itanium::scan_image(&image, tables);
    if super::il2cpp::possible(&image) { *metadata = super::il2cpp::collect(&image); }
    drop(image);
    if !file.is_64() || !sections.rows.iter().any(|s| s.row.name.starts_with("__objc_")) {
        return Vec::new();
    }
    // 复用已解析的重定位和绑定，避免再次遍历整条 dyld 链。
    let objc_image = MachoImage::with_fixups(file, chains).with_binds(binds);
    objc::extract(file, sections, &objc_image)
}
