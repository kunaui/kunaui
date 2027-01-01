// 与命令行共用分发逻辑，入口只在独立工作进程中调用。
include!("main.rs");

mod gui_object;

fn gui_calls(path: &str) -> Result<(), String> {
    use decompile_all::{load_program, mode_options_for_binary, Args, DriverDefaults};
    let args = Args {
        binary: path.to_owned(),
        options: mode_options_for_binary(Some(xrefs::DEFAULT_MODE), path, Vec::new())?,
        no_vars: true,
        ..Args::serial()
    };
    let prog = load_program(&args, DriverDefaults::Query)?;
    let pref = kuna_analysis::loader::macho_fat::slice_pref(None, None);
    let graph = callgraph::CallGraph::build(&prog, path, pref)?;
    #[derive(serde::Serialize)]
    struct Switch<'a> {
        dispatch: u64,
        table: Option<u64>,
        cases: Option<usize>,
        truncated: bool,
        targets: &'a [u64],
    }
    #[derive(serde::Serialize)]
    struct Relations<'a> {
        calls: Vec<callgraph::CallSite>,
        switches: Vec<Switch<'a>>,
    }
    let switches = graph
        .switch_tables()
        .iter()
        .map(|s| Switch {
            dispatch: s.dispatch,
            table: s.table,
            cases: s.cases,
            truncated: s.truncated,
            targets: &s.targets,
        })
        .collect();
    write_gui_json(&Relations {
        calls: graph.call_sites(),
        switches,
    })
}

// 由 Zig 结束进程，返回前必须刷完标准输出。
fn write_gui_json(value: &impl serde::Serialize) -> Result<(), String> {
    use std::io::Write;
    let mut out = std::io::BufWriter::new(std::io::stdout().lock());
    serde_json::to_writer(&mut out, value).map_err(|e| e.to_string())?;
    out.write_all(b"\n")
        .and_then(|_| out.flush())
        .map_err(|e| e.to_string())
}

fn worker(args: Vec<String>) -> ExitCode {
    // Windows 命令行装不下的参数由父进程写入标准输入。
    let mut args = if matches!(args.as_slice(), [_, command] if command == "gui-args") {
        match serde_json::from_reader(std::io::stdin().lock()) {
            Ok(values) => values,
            Err(error) => {
                eprintln!("invalid worker arguments: {error}");
                return ExitCode::FAILURE;
            }
        }
    } else {
        args
    };
    if args.get(1).is_some_and(|arg| arg == "--gui-slice") {
        if args.len() < 3 {
            eprintln!("missing architecture after --gui-slice");
            return ExitCode::FAILURE;
        }
        let slice = args.remove(2);
        args.remove(1);
        // The worker handles one request and then exits, so this process-local
        // selector cannot leak into another analysis. All image re-readers use
        // the same KUNA_MACHO_SLICE preference through slice_pref.
        std::env::set_var("KUNA_MACHO_SLICE", slice);
    }
    let result = match args.as_slice() {
        [_, command, path] if command == "gui-object" => gui_object::run(path),
        [_, command, path] if command == "gui-ranges" => gui_object::ranges(path),
        [_, command, path] if command == "gui-calls" => gui_calls(path),
        [_, command, path] if command == "gui-strings" => strings::gui(path),
        _ => return dispatch(args),
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("{message}");
            ExitCode::FAILURE
        }
    }
}

#[no_mangle]
pub extern "C" fn kuna_worker_main() -> i32 {
    let worker_mode = std::env::args().nth(1).as_deref() == Some("--kuna-worker");
    // 在创建线程前固定使用内置引擎和规格。The slice override belongs to
    // the private worker protocol, so an ordinary CLI invocation keeps its
    // inherited KUNA_MACHO_SLICE just as before.
    for key in ["KUNA_ROOT", "KUNA_SPECS", "KUNA_DECOMP_DBG", "KUNA_SLACOMP"] {
        std::env::remove_var(key);
    }
    if worker_mode {
        std::env::remove_var("KUNA_MACHO_SLICE");
    }
    let status = if worker_mode {
        worker(std::env::args().skip(1).collect())
    } else {
        main()
    };
    if status == ExitCode::SUCCESS {
        0
    } else {
        1
    }
}
