use std::ffi::{CStr, CString};
use std::fs;
use std::path::Path;
use std::ptr;
use std::slice;

use quillframe_typst::*;
use serde_json::{Value, json};

struct Handle(*mut Engine);
struct ResultHandle(*mut EngineResult);

impl Handle {
    fn new() -> Self {
        let handle = qf_engine_new();
        assert!(!handle.is_null());
        Self(handle)
    }

    fn compile(&mut self, root: Option<&Path>, entry: &str, overlays: Value) -> ResultHandle {
        self.request(
            &json!({
                "root": root, "entry": entry, "overlays": overlays, "allowNetwork": false,
            })
            .to_string(),
        )
    }

    fn draft(&mut self, text: &str) -> ResultHandle {
        self.compile(None, "main.typ", json!({"main.typ": text}))
    }

    fn request(&mut self, json: &str) -> ResultHandle {
        let json = CString::new(json).unwrap();
        ResultHandle(unsafe { qf_engine_compile(self.0, json.as_ptr()) })
    }

    fn to_preview(&self, path: &CStr, line: u32, column: u32) -> ResultHandle {
        ResultHandle(unsafe { qf_engine_jump_from_source(self.0, path.as_ptr(), line, column) })
    }

    fn to_source(&self, page: u32, x: f64, y: f64) -> ResultHandle {
        ResultHandle(unsafe { qf_engine_jump_from_preview(self.0, page, x, y) })
    }
}

impl Drop for Handle {
    fn drop(&mut self) {
        unsafe { qf_engine_free(self.0) };
    }
}

impl ResultHandle {
    fn json(&self) -> Value {
        assert!(!self.0.is_null());
        let value = unsafe { CStr::from_ptr(qf_result_json(self.0)) };
        serde_json::from_slice(value.to_bytes()).unwrap()
    }

    fn pdf(&self) -> &[u8] {
        let mut length = usize::MAX;
        let bytes = unsafe { qf_result_pdf(self.0, &mut length) };
        if length == 0 {
            assert!(bytes.is_null());
            &[]
        } else {
            assert!(!bytes.is_null());
            unsafe { slice::from_raw_parts(bytes, length) }
        }
    }

    fn check_pdf(&self, pages: usize) {
        let json = self.json();
        assert_eq!(json["pageCount"], pages, "{json}");
        assert!(json["elapsedMs"].is_u64(), "{json}");
        assert!(
            json["diagnostics"]
                .as_array()
                .unwrap()
                .iter()
                .all(|d| d["severity"] != "error"),
            "{json}"
        );
        assert!(self.pdf().starts_with(b"%PDF-1.7"));
        assert!(self.pdf().trim_ascii_end().ends_with(b"%%EOF"));
    }

    fn check_error(&self, message: &str) -> Value {
        let json = self.json();
        assert_eq!(json["pageCount"], 0, "{json}");
        assert!(self.pdf().is_empty());
        json["diagnostics"]
            .as_array()
            .unwrap()
            .iter()
            .find(|d| d["severity"] == "error" && d["message"].as_str().unwrap().contains(message))
            .unwrap_or_else(|| panic!("No diagnostic for {message:?}: {json}"))
            .clone()
    }
}

impl Drop for ResultHandle {
    fn drop(&mut self) {
        unsafe { qf_result_free(self.0) };
    }
}

#[test]
fn real_pdf_math_bundled_fonts_and_local_date() {
    let mut engine = Handle::new();
    assert_eq!(unsafe { CStr::from_ptr(qf_engine_version()) }, c"0.14.2");
    let result = engine.draft(concat!(
        "#set text(font: \"Libertinus Serif\")\n",
        "= Typst math and content\n",
        "#datetime.today().display() / #datetime.today(offset: 0).display()\n\n",
        "$ sum_(n=1)^5 n = frac(5 times 6, 2) $\n\n",
        "#pagebreak()\n",
        "#text(font: \"DejaVu Sans Mono\")[Second page]",
    ));
    result.check_pdf(2);
    assert_eq!(result.json()["diagnostics"], json!([]));
}

#[test]
fn in_memory_includes_imports_and_binary_read_share_current_buffers() {
    let mut engine = Handle::new();
    let main = concat!(
        "#import \"../shared/module.typ\": words\n",
        "#assert.eq(words, \"edited\")\n",
        "#assert.eq(read(\"../shared/raw.txt\"), \"live\")\n",
        "#include \"child.typ\"",
    );
    let first = engine.compile(
        None,
        "nested/main.typ",
        json!({
            "nested/main.typ": main,
            "nested/child.typ": "Printed from an unsaved buffer",
            "shared/module.typ": "#let words = \"edited\"",
            "shared/raw.txt": "live",
        }),
    );
    first.check_pdf(1);
    let second = engine.compile(
        None,
        "nested/main.typ",
        json!({
            "nested/main.typ": main,
            "nested/child.typ": "A different child",
            "shared/module.typ": "#let words = \"edited\"",
            "shared/raw.txt": "live",
        }),
    );
    second.check_pdf(1);
    assert_ne!(first.pdf(), second.pdf());
    let stale = engine.compile(
        None,
        "nested/main.typ",
        json!({
            "nested/main.typ": main,
            "nested/child.typ": "#assert(false)",
        }),
    );
    stale.check_error("file not found");
    // Result buffers remain valid across later compiles and engine destruction.
    drop(engine);
    first.check_pdf(1);
}

#[test]
fn disk_imports_overlays_and_root_changes_invalidate_cached_values() {
    let first = tempfile::tempdir().unwrap();
    let second = tempfile::tempdir().unwrap();
    for root in [first.path(), second.path()] {
        fs::write(
            root.join("main.typ"),
            "#include \"sub/import.typ\"\n#read(\"/asset.txt\")",
        )
        .unwrap();
        fs::create_dir(root.join("sub")).unwrap();
        fs::write(root.join("asset.txt"), "Root-relative data").unwrap();
    }
    let file = first.path().join("sub/import.typ");
    fs::write(&file, "From disk").unwrap();
    fs::write(second.path().join("sub/import.typ"), "#unknown_second").unwrap();
    let mut engine = Handle::new();
    let on_disk = engine.compile(Some(first.path()), "main.typ", json!({}));
    on_disk.check_pdf(1);
    let edited = engine.compile(
        Some(first.path()),
        "main.typ",
        json!({
            "sub/import.typ": "From editor",
            "asset.txt": "Edited data",
        }),
    );
    edited.check_pdf(1);
    assert_ne!(on_disk.pdf(), edited.pdf());
    assert_eq!(fs::read_to_string(&file).unwrap(), "From disk");
    let other_root = engine.compile(Some(second.path()), "main.typ", json!({}));
    assert_eq!(
        other_root.check_error("unknown_second")["path"],
        "sub/import.typ"
    );
    fs::write(&file, "Fresh on disk").unwrap();
    let reread = engine.compile(Some(first.path()), "main.typ", json!({}));
    reread.check_pdf(1);
    assert_ne!(reread.pdf(), on_disk.pdf());
    let mut other_handle = Handle::new();
    other_handle
        .draft("#include \"sub/import.typ\"")
        .check_error("file not found");
    engine
        .draft("#include \"sub/import.typ\"")
        .check_error("file not found");
}

#[cfg(unix)]
#[test]
fn lexical_and_symlink_escapes_cannot_read_outside_root() {
    use std::os::unix::fs::symlink;

    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("root");
    fs::create_dir(&root).unwrap();
    fs::write(tmp.path().join("outside.typ"), "Outside project").unwrap();
    fs::write(root.join("allowed.typ"), "In project").unwrap();
    symlink("allowed.typ", root.join("allowed-alias.typ")).unwrap();
    symlink("../outside.typ", root.join("relative-link.typ")).unwrap();
    symlink(
        tmp.path().join("outside.typ"),
        root.join("absolute-link.typ"),
    )
    .unwrap();
    symlink("..", root.join("dir-link")).unwrap();

    let mut engine = Handle::new();
    engine
        .compile(
            Some(&root),
            "main.typ",
            json!({
                "main.typ": "#include \"allowed-alias.typ\"",
            }),
        )
        .check_pdf(1);
    for path in [
        "../outside.typ",
        "relative-link.typ",
        "absolute-link.typ",
        "dir-link/outside.typ",
    ] {
        let document = format!("#include \"{path}\"");
        let result = engine.compile(Some(&root), "main.typ", json!({ "main.typ": document }));
        assert_eq!(result.check_error("access denied")["path"], "main.typ");
    }
    assert_eq!(
        engine
            .compile(Some(&root), "absolute-link.typ", json!({}))
            .check_error("access denied")["path"],
        "absolute-link.typ"
    );
}

#[test]
fn diagnostics_have_utf8_byte_columns_paths_hints_and_severity() {
    let mut engine = Handle::new();
    let error = engine.compile(
        None,
        "main.typ",
        json!({
            "main.typ": "#include \"nested/fail.typ\"",
            "nested/fail.typ": "先行\r\n前🙂 #missing_symbol",
        }),
    );
    let diagnostic = error.check_error("unknown variable: missing_symbol");
    assert_eq!(diagnostic["path"], "nested/fail.typ");
    assert_eq!(diagnostic["line"], 2);
    assert_eq!(diagnostic["column"], 10);
    assert_eq!(diagnostic["hints"], json!([]));

    let warnings = engine.draft("#set text(font: \"Quillframe Invalid Font\")\n**Warning**");
    warnings.check_pdf(1);
    let json = warnings.json();
    let warnings = json["diagnostics"].as_array().unwrap();
    assert!(
        warnings.iter().any(|d| {
            d["severity"] == "warning"
                && d["message"]
                    .as_str()
                    .unwrap()
                    .contains("unknown font family")
        }),
        "{json}"
    );
    assert!(
        warnings
            .iter()
            .any(|d| !d["hints"].as_array().unwrap().is_empty()),
        "{json}"
    );
}

#[test]
fn invalid_requests_yield_recoverable_diagnostics() {
    let mut engine = Handle::new();
    for input in [
        "invalid json",
        "{}",
        r#"{"entry":"main.typ","overlays":{},"allowNetwork":false}"#,
    ] {
        let d = engine.request(input).check_error("Invalid compile request");
        assert!(d["path"].is_null());
        assert!(d["column"].is_null());
    }
    engine
        .compile(Some(Path::new("relative")), "main.typ", json!({}))
        .check_error("absolute folder path");
    for path in [
        "",
        "/main.typ",
        "../main.typ",
        "sub//main.typ",
        "./main.typ",
        "sub/./main.typ",
        "main.typ/",
        "sub\\main.typ",
        "bad\0path",
    ] {
        engine
            .compile(None, path, json!({}))
            .check_error("normalized project-relative");
        engine
            .compile(None, "main.typ", json!({(path): "text"}))
            .check_error("Invalid overlay path");
    }
    ResultHandle(unsafe { qf_engine_compile(engine.0, ptr::null()) })
        .check_error("Missing compile request");
    ResultHandle(unsafe { qf_engine_compile(ptr::null_mut(), ptr::null()) })
        .check_error("Missing Typst engine");
    unsafe {
        qf_engine_free(ptr::null_mut());
        qf_result_free(ptr::null_mut());
        let mut length = 1;
        assert!(qf_result_pdf(ptr::null(), &mut length).is_null());
        assert_eq!(length, 0);
        assert!(qf_result_json(ptr::null()).is_null());
    }
    engine.draft("Recovered").check_pdf(1);
}

#[test]
fn jumps_use_current_render_and_return_null_for_unmatched_positions() {
    let mut engine = Handle::new();
    assert!(engine.to_preview(c"main.typ", 1, 1).json().is_null());
    let result = engine.compile(None, "main.typ", json!({
        "main.typ": "#set page(width: 300pt, height: 200pt, margin: 30pt)\n#include \"sub.typ\"",
        "sub.typ": "Welcome to Quillframe",
    }));
    result.check_pdf(1);
    let start = engine.to_preview(c"sub.typ", 1, 1).json();
    let pos = engine.to_preview(c"sub.typ", 1, 2).json();
    let end_column = "Welcome to Quillframe".len() as u32 + 1;
    let end = engine.to_preview(c"sub.typ", 1, end_column).json();
    let x = pos["x"].as_f64().unwrap();
    let y = pos["y"].as_f64().unwrap();
    assert!(start["x"].as_f64().unwrap() < x && x < end["x"].as_f64().unwrap());
    for (position, column) in [(&start, 1), (&pos, 2), (&end, end_column)] {
        assert_eq!(position["page"], 1, "{position}");
        let x = position["x"].as_f64().unwrap();
        let y = position["y"].as_f64().unwrap();
        assert!(
            (30.0..270.0).contains(&x) && (30.0..60.0).contains(&y),
            "{position}"
        );
        assert_eq!(
            engine.to_source(1, x, y).json(),
            json!({ "path": "sub.typ", "line": 1, "column": column })
        );
    }
    assert!(engine.to_preview(c"/sub.typ", 1, 1).json().is_null());
    assert!(engine.to_preview(c"sub.typ", 1, 99).json().is_null());
    assert!(engine.to_source(1, f64::NAN, y).json().is_null());
    assert!(engine.to_source(0, x, y).json().is_null());
    assert!(engine.to_source(1, 301.0, 80.0).json().is_null());
    engine
        .draft("#missing_symbol")
        .check_error("unknown variable");
    assert!(engine.to_preview(c"sub.typ", 1, 2).json().is_null());
    assert!(engine.to_source(1, x + 0.25, y - 1.0).json().is_null());
}
