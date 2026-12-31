use super::{parse_args, scan, Attribution};
use kuna_analysis::listing::xrefs::Xref;
use serde::ser::{SerializeSeq, Serializer};
use serde::Serialize;
use std::collections::{BTreeMap, BTreeSet};

#[derive(Serialize)]
struct Function<'a> {
    address: u64,
    name: &'a str,
}

#[derive(Serialize)]
struct Site<'a> {
    address: u64,
    kind: &'static str,
    instruction: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    from_function: Option<Function<'a>>,
}

// 不复制指令和函数名，只保留当前字符串的边。
struct Sites<'a> {
    edges: &'a [(&'a Xref, Option<u64>)],
    names: &'a BTreeMap<u64, String>,
}

impl Serialize for Sites<'_> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut seq = serializer.serialize_seq(Some(self.edges.len()))?;
        for &(edge, owner) in self.edges {
            seq.serialize_element(&Site {
                address: edge.from,
                kind: edge.kind.as_str(),
                instruction: &edge.instruction,
                from_function: owner.map(|address| Function { address, name: &self.names[&address] }),
            })?;
        }
        seq.end()
    }
}

#[derive(Serialize)]
struct Entry<'a> {
    address: u64,
    text: &'a str,
    encoding: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    section: Option<&'a str>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    functions: Vec<Function<'a>>,
    xrefs: Sites<'a>,
}

pub(crate) fn gui(path: &str) -> Result<(), String> {
    let mut args = parse_args(&[path.into(), "--encoding".into(), "all".into(), "--json".into()])?;
    args.mode = Some(crate::xrefs::DEFAULT_MODE.into());
    let scan = scan(&args, super::DriverDefaults::Query)?;
    crate::output::emit_streamed(|out| {
        out.write_all(br#"{"strings":["#)?;
        if let Some(refs) = &scan.refs {
            write_rows(out, refs, &scan.found)?;
        }
        out.write_all(b"]}\n")
    }).map_err(|err| err.to_string())
}

fn write_rows(
    out: &mut dyn std::io::Write,
    refs: &Attribution,
    found: &[super::FoundString],
) -> std::io::Result<()> {
    let mut names = BTreeMap::new();
    let mut edges = Vec::new();
    let mut owners = BTreeSet::new();
    for (i, item) in found.iter().enumerate() {
        if i != 0 {
            out.write_all(b",")?;
        }
        edges.clear();
        owners.clear();
        for (edge, owner) in refs.sites(item) {
            if let Some(entry) = owner {
                if owners.insert(entry) {
                    names.entry(entry).or_insert_with(|| refs.name(entry));
                }
            }
            edges.push((edge, owner));
        }
        let row = Entry {
            address: item.addr,
            text: &item.text,
            encoding: item.encoding.as_str(),
            section: item.section.as_deref(),
            functions: owners.iter().map(|&address| Function { address, name: &names[&address] }).collect(),
            xrefs: Sites { edges: &edges, names: &names },
        };
        serde_json::to_writer(&mut *out, &row)?;
    }
    Ok(())
}
