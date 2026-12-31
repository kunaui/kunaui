use super::Sections;
use kuna_analysis::demangle::kuna_swift::demangle_swift_name;
use kuna_analysis::objc::{classt, methods, sections::{MachoImage, RECORD_WORK}};
use object::{Architecture, File, Object, ObjectSection, SectionKind};
use serde::Serialize;
use std::collections::HashSet;

#[cfg(test)]
#[path = "gui_objc_tests.rs"]
mod tests;

#[derive(Serialize)]
pub(super) struct Class {
    name: String,
    address: u64,
    methods: Vec<Method>,
}

#[derive(Serialize)]
struct Method {
    selector: String,
    class_method: bool,
    imp: u64,
    selector_va: u64,
}

fn display(name: String) -> String {
    if name.starts_with("_Tt") {
        if let Some(readable) = demangle_swift_name(&name) {
            return readable;
        }
    }
    name
}

fn read_class(image: &MachoImage, address: u64) -> Option<(classt::ClassT, String)> {
    let class = classt::read_class_t(image, address)?;
    let name = classt::class_name(image, class.ro)?;
    (!name.is_empty()).then(|| (class, display(name)))
}

// Kuna 的 categories() 不保留 category_t 地址。这里保留该地址供浏览器定位，
// 类、绑定和方法仍通过同一份 MachoImage 读取。
fn category_name(image: &MachoImage, address: u64) -> Option<String> {
    let name = image.read_cstr(image.rebase_ptr(address)?)?;
    if name.is_empty() {
        return None;
    }
    let slot = address.checked_add(8)?;
    let owner = if let Some(class) = image.rebase_ptr(slot) {
        read_class(image, class).map(|(_, name)| name)
    } else {
        image.bind_name(slot)
            .and_then(|symbol| symbol.strip_prefix("_OBJC_CLASS_$_"))
            .map(|name| display(name.to_owned()))
    };
    Some(format!("{}({name})", owner.as_deref().unwrap_or_default()))
}

fn read_methods(
    image: &MachoImage,
    sections: &Sections,
    arch: Architecture,
    lists: impl IntoIterator<Item = u64>,
    class_method: bool,
    out: &mut Vec<Method>,
) {
    for list in lists {
        if image.read(list, 8).is_none() {
            continue;
        }
        for method in methods::walk_method_list(image, list, arch) {
            // 忽略没有实现的声明、未解析的绑定和指向数据区的损坏条目。
            if method.imp == 0 || method.selector.is_empty()
                || !sections.at(method.imp, 1).is_some_and(|s| s.kind == SectionKind::Text)
            {
                continue;
            }
            out.push(Method {
                selector: method.selector,
                class_method,
                imp: method.imp,
                selector_va: method.selector_va,
            });
        }
    }
}

pub(super) fn extract(file: &File, sections: &Sections, image: &MachoImage) -> Vec<Class> {
    let mut classes = Vec::new();
    let mut seen = HashSet::new();
    let arch = file.architecture();
    for section in file.sections() {
        let category = match section.name() {
            Ok("__objc_classlist" | "__objc_nlclslist") => false,
            Ok("__objc_catlist" | "__objc_nlcatlist" | "__objc_catlist2") => true,
            _ => continue,
        };
        let Ok(bytes) = section.data() else { continue };
        for (i, _) in bytes.chunks_exact(8).enumerate() {
            let Some(slot) = section.address().checked_add((i * 8) as u64) else { break };
            let Some(address) = image.rebase_ptr(slot) else { continue };
            if !image.charge(RECORD_WORK) {
                break;
            }
            // 实现 +load 的类和分类还会出现在 non-lazy 列表中。
            if !seen.insert(address) {
                continue;
            }
            let mut methods = Vec::new();
            let name = if category {
                let Some(name) = category_name(image, address) else { continue };
                for (off, class_method) in [(16, false), (24, true)] {
                    let list = address.checked_add(off).and_then(|slot| image.rebase_ptr(slot));
                    read_methods(image, sections, arch, list, class_method, &mut methods);
                }
                name
            } else {
                let Some((class, name)) = read_class(image, address) else { continue };
                for (ro, class_method) in [(Some(class.ro), false), (classt::metaclass_ro(image, class.isa), true)] {
                    let Some(ro) = ro else { continue };
                    read_methods(image, sections, arch, classt::method_lists(image, ro), class_method, &mut methods);
                }
                name
            };
            methods.sort_unstable_by(|a, b| {
                a.class_method.cmp(&b.class_method)
                    .then_with(|| a.selector.cmp(&b.selector))
                    .then_with(|| a.imp.cmp(&b.imp))
                    .then_with(|| a.selector_va.cmp(&b.selector_va))
            });
            methods.dedup_by(|a, b| a.class_method == b.class_method && a.selector == b.selector && a.imp == b.imp);
            // 函数列表会为每个 IMP 展开一次类名，计入同一个元数据读取预算。
            if !image.charge((name.len() as u64).saturating_mul(methods.len() as u64)) {
                break;
            }
            classes.push(Class { name, address, methods });
        }
    }
    classes.sort_unstable_by(|a, b| a.name.cmp(&b.name).then_with(|| a.address.cmp(&b.address)));
    classes
}
