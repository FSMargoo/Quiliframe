use std::ffi::{CStr, CString};
use std::path::Path;
use std::ptr;

use quillframe_typst::*;
use serde_json::{Value, json};

struct EngineHandle(*mut Engine);

impl EngineHandle {
    fn new() -> Self {
        let engine = qf_engine_new();
        assert!(!engine.is_null());
        Self(engine)
    }

    fn complete(&mut self, request: Value) -> Value {
        let request = CString::new(request.to_string()).unwrap();
        completion_json(unsafe { qf_engine_complete(self.0, request.as_ptr()) })
    }

    fn draft(&mut self, text: &str, cursor: usize) -> Value {
        self.complete(request(None, "main.typ", json!({"main.typ": text}), cursor))
    }
}

impl Drop for EngineHandle {
    fn drop(&mut self) {
        unsafe { qf_engine_free(self.0) };
    }
}

fn completion_json(result: *mut EngineResult) -> Value {
    assert!(!result.is_null());
    unsafe {
        let mut length = usize::MAX;
        assert!(qf_result_pdf(result, &mut length).is_null());
        assert_eq!(length, 0);
        let data = CStr::from_ptr(qf_result_json(result)).to_bytes();
        let json = serde_json::from_slice(data).unwrap();
        qf_result_free(result);
        json
    }
}

fn request(root: Option<&Path>, path: &str, overlays: Value, cursor: usize) -> Value {
    json!({
        "root": root,
        "entry": "main.typ",
        "path": path,
        "overlays": overlays,
        "cursorByte": cursor,
        "allowNetwork": false,
        "explicit": false,
    })
}

fn item<'a>(result: &'a Value, label: &str) -> &'a Value {
    result["items"]
        .as_array()
        .unwrap()
        .iter()
        .find(|item| item["label"] == label)
        .unwrap_or_else(|| panic!("missing {label:?} in {result}"))
}

#[test]
fn live_arguments_support_auto_pairs_and_unfinished_delimiters() {
    let mut engine = EngineHandle::new();
    for text in ["#set text(siz)", "#set text(siz"] {
        let result = engine.draft(text, 13);
        assert_eq!(result["replaceStartByte"], 10, "{result}");
        assert_eq!(result["replaceEndByte"], 13, "{result}");
        let size = item(&result, "size");
        assert_eq!(size["kind"], "param");
        assert_eq!(size["apply"], "size: ${}");
        assert!(size["detail"].is_string());
    }

    let text = "#include \"ch";
    let result = engine.complete(request(
        None,
        "main.typ",
        json!({"main.typ": text, "chapters/one.typ": "Unsaved chapter"}),
        text.len(),
    ));
    let path = item(&result, "\"chapters/one.typ\"");
    assert_eq!(path["kind"], "path");
    assert!(path["apply"].is_null());
    assert_eq!(result["replaceStartByte"], 9);
    assert_eq!(result["replaceEndByte"], text.len());
}

#[test]
fn mid_identifier_completion_reuses_existing_parentheses_and_keeps_byte_offsets() {
    let mut engine = EngineHandle::new();
    let prefix = "前🙂 #al";
    let text = format!("{prefix}ign()");
    let result = engine.draft(&text, prefix.len());
    let align = item(&result, "align");
    assert_eq!(align["kind"], "func");
    assert!(align["apply"].is_null());
    assert_eq!(result["replaceStartByte"], "前🙂 #".len());
    assert_eq!(result["replaceEndByte"], "前🙂 #align".len());

    let at_end = engine.draft("#al", 3);
    assert_eq!(at_end["items"][0]["label"], "align");
    assert_eq!(at_end["items"][0]["apply"], "align(${})");
}

#[test]
fn math_scope_works_inline_display_and_without_a_closing_dollar() {
    let mut engine = EngineHandle::new();
    for (leading, name, trailing, label, apply) in [
        ("$", "fra", " $", "frac", "frac(${})"),
        ("前🙂 $", "fra", " $ 后", "frac", "frac(${})"),
        ("$\n  ", "sq", "\n$", "sqrt", "sqrt(${})"),
        ("$\n  ", "sq", "", "sqrt", "sqrt(${})"),
        ("$", "fra", "", "frac", "frac(${})"),
        ("$x^", "sq", "$", "sqrt", "sqrt(${})"),
        ("$x/", "sq", "$", "sqrt", "sqrt(${})"),
    ] {
        let prefix = format!("{leading}{name}");
        let result = engine.draft(&format!("{prefix}{trailing}"), prefix.len());
        assert_eq!(result["replaceStartByte"], leading.len(), "{prefix:?}");
        assert_eq!(result["replaceEndByte"], prefix.len(), "{prefix:?}");
        assert_eq!(result["items"][0]["label"], label, "{prefix:?}");
        assert_eq!(result["items"][0]["apply"], apply, "{prefix:?}");
    }
}

#[test]
fn math_scope_handles_nested_calls_roots_and_existing_delimiters() {
    let mut engine = EngineHandle::new();
    for (leading, name, trailing, suffix_len, label, apply) in [
        ("前🙂 $", "fra", "c(1, 2)$", 1, "frac", Value::Null),
        ("$", "fra", "()$", 0, "frac", Value::Null),
        ("$frac(", "sq", ", x)$", 0, "sqrt", json!("sqrt(${})")),
        ("$frac(x, ", "sq", ")$", 0, "sqrt", json!("sqrt(${})")),
        ("$frac(", "sq", " $", 0, "sqrt", json!("sqrt(${})")),
        ("$frac(", "sq", "", 0, "sqrt", json!("sqrt(${})")),
        ("$frac(root(", "sq", "(), x))$", 0, "sqrt", Value::Null),
        ("$mat(x, y; ", "sq", ", z)$", 0, "sqrt", json!("sqrt(${})")),
        ("$frac(size: ", "sq", ")$", 0, "sqrt", json!("sqrt(${})")),
        ("$√", "sq", "$", 0, "sqrt", json!("sqrt(${})")),
        ("$frac(#", "al", ", x)$", 0, "align", json!("align(${})")),
    ] {
        let prefix = format!("{leading}{name}");
        let result = engine.draft(&format!("{prefix}{trailing}"), prefix.len());
        assert_eq!(
            result["replaceStartByte"],
            leading.len(),
            "{prefix:?}: {result}"
        );
        assert_eq!(
            result["replaceEndByte"],
            prefix.len() + suffix_len,
            "{prefix:?}: {result}"
        );
        let item = item(&result, label);
        assert_eq!(item["kind"], "func");
        assert_eq!(item["apply"], apply);
    }
}

#[test]
fn math_named_params_and_symbol_fields_use_official_candidates() {
    let mut engine = EngineHandle::new();
    for (before, after) in [("$mat(del", ")$"), ("$mat(del", ""), ("$mat(x, del", ")$")] {
        let result = engine.draft(&format!("{before}{after}"), before.len());
        assert_eq!(result["replaceStartByte"], before.len() - 3);
        assert_eq!(result["replaceEndByte"], before.len());
        let delim = item(&result, "delim");
        assert_eq!(delim["kind"], "param");
        assert_eq!(delim["apply"], "delim: ${}");
    }
    for (before, after) in [
        ("$mat(delim: \"(\", del", ")$"),
        ("$mat(del", ", delim: \"(\")$"),
        ("#let mat(x) = x\n$mat(del", ")$"),
    ] {
        let result = engine.draft(&format!("{before}{after}"), before.len());
        assert_eq!(item(&result, "delta")["kind"], "symbol");
        assert!(
            result["items"]
                .as_array()
                .unwrap()
                .iter()
                .all(|item| item["label"] != "delim")
        );
    }
    for (before, after) in [
        ("$arrow.r", "$"),
        ("$arrow.r", ""),
        ("$frac(arrow.r", ")$"),
        ("$frac(arrow.r", "$"),
    ] {
        let result = engine.draft(&format!("{before}{after}"), before.len());
        assert_eq!(result["replaceStartByte"], before.len() - 1);
        assert_eq!(result["replaceEndByte"], before.len());
        assert_eq!(item(&result, "r")["kind"], "symbol");
    }
}

#[test]
fn explicit_completion_in_an_empty_math_argument_stays_in_math() {
    let mut engine = EngineHandle::new();
    for (before, after) in [("$mat(", ")$"), ("$mat(x, ", ")$"), ("$mat( ", "")] {
        let text = format!("{before}{after}");
        let mut input = request(None, "main.typ", json!({"main.typ": text}), before.len());
        input["explicit"] = json!(true);
        let result = engine.complete(input);
        assert_eq!(result["replaceStartByte"], before.len(), "{before:?}");
        assert_eq!(result["replaceEndByte"], before.len(), "{before:?}");
        assert_eq!(item(&result, "delim")["kind"], "param");
        assert_eq!(item(&result, "sqrt")["kind"], "func");
        assert!(
            result["items"]
                .as_array()
                .unwrap()
                .iter()
                .all(|item| item["label"] != "colbreak")
        );
    }
}

#[test]
fn math_fallback_does_not_trigger_in_text_strings_comments_or_raw() {
    let mut engine = EngineHandle::new();
    for (before, after) in [
        ("fra", " $"),
        ("\\$fra", ""),
        ("`$fra", " $`"),
        ("// $fra", " $"),
        ("$frac(/* sq", " */)$"),
        ("$frac(\"fra", "\")$"),
    ] {
        let result = engine.draft(&format!("{before}{after}"), before.len());
        assert_eq!(result["items"], json!([]), "{before:?}: {result}");
    }
}

#[test]
fn nested_overlay_imports_and_buffer_changes_reach_typst() {
    let mut engine = EngineHandle::new();
    let text = "#import \"../shared.typ\": *\n中文🙂 #nested-va";
    for (binding, value) in [("nested-value", 7), ("nested-variant", 9)] {
        let request = request(
            None,
            "chapters/chapter.typ",
            json!({
                "main.typ": "#include \"chapters/chapter.typ\"",
                "chapters/chapter.typ": text,
                "shared.typ": format!("#let {binding} = {value}"),
            }),
            text.len(),
        );
        let result = engine.complete(request);
        assert_eq!(result["replaceStartByte"], text.rfind('#').unwrap() + 1);
        assert_eq!(result["replaceEndByte"], text.len());
        let binding = item(&result, binding);
        assert_eq!(binding["kind"], "constant");
        assert_eq!(binding["detail"], value.to_string());
        assert!(binding["apply"].is_null());
    }
    let after_removal = engine.complete(request(
        None,
        "chapters/chapter.typ",
        json!({"chapters/chapter.typ": text}),
        text.len(),
    ));
    assert_eq!(after_removal["items"], json!([]));
}

#[cfg(unix)]
#[test]
fn completion_reads_disk_inside_root_but_not_outside_it() {
    use std::fs;
    use std::os::unix::fs::symlink;

    let project = tempfile::tempdir().unwrap();
    let root = project.path().join("project");
    fs::create_dir(&root).unwrap();
    fs::write(root.join("inside.typ"), "#let binding-inside = 7").unwrap();
    fs::write(
        project.path().join("outside.typ"),
        "#let binding-outside = 7",
    )
    .unwrap();
    symlink("../outside.typ", root.join("escape.typ")).unwrap();
    let mut engine = EngineHandle::new();
    for (import, expected) in [
        ("inside.typ", Some("binding-inside")),
        ("escape.typ", None),
        ("../outside.typ", None),
    ] {
        let text = format!("#import \"{import}\": *\n#binding-");
        let result = engine.complete(request(
            Some(&root),
            "main.typ",
            json!({"main.typ": text}),
            text.len(),
        ));
        if let Some(label) = expected {
            assert_eq!(item(&result, label)["kind"], "constant");
        } else {
            assert_eq!(result["items"], json!([]));
        }
    }
}

#[test]
fn invalid_and_comment_requests_do_not_change_preview_snapshot() {
    let mut engine = EngineHandle::new();
    let compile = CString::new(r#"{"root":null,"entry":"main.typ","overlays":{"main.typ":"Rendered text"},"allowNetwork":false}"#).unwrap();
    unsafe {
        let result = qf_engine_compile(engine.0, compile.as_ptr());
        let mut size = 0;
        assert!(!qf_result_pdf(result, &mut size).is_null());
        assert!(size > 100);
        qf_result_free(result);
    }
    let jump = |engine: &EngineHandle| {
        let result = unsafe { qf_engine_jump_from_source(engine.0, c"main.typ".as_ptr(), 1, 5) };
        completion_json(result)
    };
    let initial = jump(&engine);
    assert_eq!(initial["page"], 1);
    assert_eq!(engine.draft("// #al", 6)["items"], json!([]));
    assert_eq!(item(&engine.draft("#al", 3), "align")["kind"], "func");
    assert_eq!(engine.draft("🙂 #al", 2)["items"], json!([]));
    assert_eq!(engine.draft("#al", usize::MAX)["items"], json!([]));
    assert_eq!(engine.complete(json!("not an object"))["items"], json!([]));
    assert_eq!(
        completion_json(unsafe { qf_engine_complete(engine.0, ptr::null()) })["items"],
        json!([])
    );
    assert_eq!(jump(&engine), initial);
}
