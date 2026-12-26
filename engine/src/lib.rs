//! The Quillframe native Typst compiler. The C interface is defined in
//! `quillframe_typst.h`; all handles are owned by this library.

mod completion;
mod packages;
mod sync;
mod world;

use std::collections::HashMap;
use std::ffi::{CStr, CString, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};
use std::ptr;
use std::time::Instant;

use serde::{Deserialize, Serialize};
use typst::diag::{Severity, SourceDiagnostic};
use typst::foundations::Bytes;
use typst::layout::{Abs, PagedDocument, Point};
use typst::syntax::Span;
use typst::{World, WorldExt};
use typst_ide::{Jump, jump_from_click};

use world::{CompileWorld, Snapshot, byte_offset, line_column, project_path, relative_path};

pub struct Engine {
    completion_world: CompileWorld,
    world: CompileWorld,
    preview: Option<Preview>,
}

struct Preview {
    document: PagedDocument,
    snapshot: Snapshot,
}

pub struct EngineResult {
    json: CString,
    pdf: Vec<u8>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Request {
    #[serde(deserialize_with = "Deserialize::deserialize")]
    root: Option<PathBuf>,
    entry: String,
    overlays: HashMap<String, String>,
    allow_network: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Response {
    diagnostics: Vec<Diagnostic>,
    page_count: usize,
    elapsed_ms: u64,
}

#[derive(Serialize)]
struct Diagnostic {
    severity: &'static str,
    message: String,
    hints: Vec<String>,
    #[serde(flatten)]
    location: Location,
}

#[derive(Serialize, Default)]
struct Location {
    path: Option<&'static str>,
    line: Option<usize>,
    column: Option<usize>,
}

#[derive(Serialize)]
struct PreviewLocation {
    page: usize,
    x: f64,
    y: f64,
}

impl Diagnostic {
    fn error(message: impl Into<String>) -> Self {
        Self {
            severity: "error",
            message: message.into(),
            hints: Vec::new(),
            location: Location::default(),
        }
    }
}

impl EngineResult {
    fn new(json: impl Serialize, pdf: Vec<u8>) -> Self {
        let json = serde_json::to_vec(&json)
            .ok()
            .and_then(|bytes| CString::new(bytes).ok())
            .expect("the fixed JSON response schema is serializable and NUL-free");
        Self { json, pdf }
    }

    fn compile(
        diagnostics: Vec<Diagnostic>,
        page_count: usize,
        now: Instant,
        pdf: Vec<u8>,
    ) -> Self {
        let elapsed_ms = now.elapsed().as_millis().try_into().unwrap_or(u64::MAX);
        Self::new(
            Response {
                diagnostics,
                page_count,
                elapsed_ms,
            },
            pdf,
        )
    }

    fn error(message: impl Into<String>, now: Instant) -> Self {
        Self::compile(vec![Diagnostic::error(message)], 0, now, Vec::new())
    }

    fn jump(json: impl Serialize) -> Self {
        Self::new(json, Vec::new())
    }

    fn into_raw(self) -> *mut Self {
        Box::into_raw(Box::new(self))
    }
}

impl Engine {
    fn new() -> Self {
        world::prepare_resources();
        Self {
            completion_world: CompileWorld::new(),
            world: CompileWorld::new(),
            preview: None,
        }
    }

    fn compile(&mut self, request: &CStr, now: Instant) -> EngineResult {
        self.preview = None;
        let request = match serde_json::from_slice::<Request>(request.to_bytes()) {
            Ok(request) => request,
            Err(err) => return EngineResult::error(format!("Invalid compile request: {err}"), now),
        };
        let Request {
            root,
            entry,
            overlays,
            allow_network,
        } = request;
        if let Some(root) = &root
            && (!root.is_absolute() || root.as_os_str().as_encoded_bytes().contains(&0))
        {
            return EngineResult::error(
                "The project root must be an absolute folder path or null.",
                now,
            );
        }
        let Some(entry) = relative_path(&entry) else {
            return EngineResult::error(
                "The entry must be a normalized project-relative slash path.",
                now,
            );
        };
        let mut files = HashMap::with_capacity(overlays.len());
        for (path, text) in overlays {
            let Some(path) = relative_path(&path) else {
                return EngineResult::error(
                    format!(
                        "Invalid overlay path {path:?}; expected a normalized project-relative slash path."
                    ),
                    now,
                );
            };
            files.insert(path.to_owned(), Bytes::from_string(text));
        }
        if let Err(message) = self
            .world
            .begin(root.as_deref(), entry, files, allow_network)
        {
            return EngineResult::error(message, now);
        }
        let main = self.world.main();
        let missing_main = self
            .world
            .source(main)
            .is_err()
            .then(|| project_path(main))
            .flatten();
        let typst::diag::Warned { output, warnings } = typst::compile::<PagedDocument>(&self.world);
        let mut diagnostics = Vec::new();
        let (page_count, pdf) = match output {
            Err(errors) => {
                diagnostics.extend(
                    errors
                        .iter()
                        .map(|error| diagnostic(&self.world, error, missing_main)),
                );
                (0, Vec::new())
            }
            Ok(document) => match typst_pdf::pdf(&document, &typst_pdf::PdfOptions::default()) {
                Err(errors) => {
                    diagnostics.extend(
                        errors
                            .iter()
                            .map(|error| diagnostic(&self.world, error, None)),
                    );
                    (0, Vec::new())
                }
                Ok(bytes) if bytes.is_empty() || document.pages.is_empty() => {
                    diagnostics.push(Diagnostic::error("Typst produced no PDF pages."));
                    (0, Vec::new())
                }
                Ok(bytes) => {
                    let pages = document.pages.len();
                    self.preview = Some(Preview {
                        document,
                        snapshot: self.world.snapshot(),
                    });
                    (pages, bytes)
                }
            },
        };
        diagnostics.extend(
            warnings
                .iter()
                .map(|warning| diagnostic(&self.world, warning, None)),
        );
        // Typst's global memoization is reused between compiles, but has no
        // automatic eviction; age cold entries without flushing warm ones.
        typst::comemo::evict(12);
        EngineResult::compile(diagnostics, page_count, now, pdf)
    }

    fn preview_location(&self, path: &Path, line: u32, column: u32) -> Option<PreviewLocation> {
        let preview = self.preview.as_ref()?;
        let source = preview.snapshot.project_source(path)?;
        let offset = byte_offset(source, line, column)?;
        let pos = sync::from_cursor(&preview.document, source, offset).or_else(|| {
            typst_ide::jump_from_cursor(&preview.document, source, offset)
                .into_iter()
                .next()
        })?;
        let x = pos.point.x.to_pt();
        let y = pos.point.y.to_pt();
        (x.is_finite() && y.is_finite()).then_some(PreviewLocation {
            page: pos.page.get(),
            x,
            y,
        })
    }

    fn source_location(&self, page: u32, x: f64, y: f64) -> Option<Location> {
        if !x.is_finite() || !y.is_finite() || x < 0.0 || y < 0.0 {
            return None;
        }
        let preview = self.preview.as_ref()?;
        let frame = &preview
            .document
            .pages
            .get(page.checked_sub(1)? as usize)?
            .frame;
        if x > frame.width().to_pt() || y > frame.height().to_pt() {
            return None;
        }
        let click = Point::new(Abs::pt(x), Abs::pt(y));
        let Jump::File(id, offset) =
            jump_from_click(&preview.snapshot, &preview.document, frame, click)?
        else {
            return None;
        };
        let path = project_path(id)?;
        let (line, column) = line_column(&preview.snapshot.source(id).ok()?, offset)?;
        Some(Location {
            path: Some(path),
            line: Some(line),
            column: Some(column),
        })
    }
}

fn diagnostic(
    world: &CompileWorld,
    item: &SourceDiagnostic,
    fallback_path: Option<&'static str>,
) -> Diagnostic {
    let location = span_location(world, item.span)
        .or_else(|| {
            item.trace
                .iter()
                .find_map(|trace| span_location(world, trace.span))
        })
        .unwrap_or(Location {
            path: fallback_path,
            ..Location::default()
        });
    Diagnostic {
        severity: match item.severity {
            Severity::Error => "error",
            Severity::Warning => "warning",
        },
        message: item.message.to_string(),
        hints: item.hints.iter().map(ToString::to_string).collect(),
        location,
    }
}

fn span_location(world: &CompileWorld, span: Span) -> Option<Location> {
    let id = span.id()?;
    let path = project_path(id)?;
    let position = world
        .range(span)
        .and_then(|range| line_column(&world.source(id).ok()?, range.start));
    Some(Location {
        path: Some(path),
        line: position.map(|p| p.0),
        column: position.map(|p| p.1),
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn qf_engine_new() -> *mut Engine {
    catch_unwind(|| Box::into_raw(Box::new(Engine::new()))).unwrap_or(ptr::null_mut())
}

/// # Safety
/// `engine` must be null or a live handle returned by `qf_engine_new` and not
/// concurrently in use by other calls.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn qf_engine_free(engine: *mut Engine) {
    if !engine.is_null() {
        unsafe {
            drop(Box::from_raw(engine));
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn qf_engine_version() -> *const c_char {
    c"0.14.2".as_ptr()
}

/// # Safety
/// `engine` must be null or a live, exclusively borrowed handle. `request_json`
/// must be null or point to a readable NUL-terminated string for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn qf_engine_compile(
    engine: *mut Engine,
    request_json: *const c_char,
) -> *mut EngineResult {
    let now = Instant::now();
    catch_unwind(AssertUnwindSafe(|| {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return EngineResult::error("Missing Typst engine handle.", now);
        };
        if request_json.is_null() {
            engine.preview = None;
            return EngineResult::error("Missing compile request.", now);
        }
        engine.compile(unsafe { CStr::from_ptr(request_json) }, now)
    }))
    .unwrap_or_else(|_| EngineResult::error("The Typst engine encountered an internal error.", now))
    .into_raw()
}

/// Return context-aware completion results without recompiling the preview.
///
/// # Safety
/// `engine` must be null or a live, exclusively borrowed handle. `request_json`
/// must be null or point to a readable NUL-terminated string for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn qf_engine_complete(
    engine: *mut Engine,
    request_json: *const c_char,
) -> *mut EngineResult {
    let response = catch_unwind(AssertUnwindSafe(|| {
        let engine = unsafe { engine.as_mut() }?;
        if request_json.is_null() {
            return None;
        }
        let request = unsafe { CStr::from_ptr(request_json) };
        let request = serde_json::from_slice(request.to_bytes()).ok()?;
        Some(completion::complete(&mut engine.completion_world, request))
    }))
    .ok()
    .flatten()
    .unwrap_or_else(completion::Response::empty);
    EngineResult::new(response, Vec::new()).into_raw()
}

/// # Safety
/// `result` must be null or a live result handle. The pointer is borrowed until
/// the result is freed and must not be modified.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn qf_result_json(result: *const EngineResult) -> *const c_char {
    unsafe { result.as_ref() }.map_or(ptr::null(), |result| result.json.as_ptr())
}

/// # Safety
/// `result` must be null or a live result handle. `length` must be null or valid
/// for writing one `size_t`. The returned bytes are borrowed until result free.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn qf_result_pdf(
    result: *const EngineResult,
    length: *mut usize,
) -> *const u8 {
    let bytes = unsafe { result.as_ref() }.map_or(&[][..], |result| result.pdf.as_slice());
    if let Some(length) = unsafe { length.as_mut() } {
        *length = bytes.len();
    }
    if bytes.is_empty() {
        ptr::null()
    } else {
        bytes.as_ptr()
    }
}

/// # Safety
/// `result` must be null or an undisposed result handle without active borrowers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn qf_result_free(result: *mut EngineResult) {
    if !result.is_null() {
        unsafe {
            drop(Box::from_raw(result));
        }
    }
}

/// # Safety
/// `engine` must be null or a live, exclusively borrowed handle. `path` must be
/// null or point to a readable NUL-terminated string for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn qf_engine_jump_from_source(
    engine: *mut Engine,
    path: *const c_char,
    line: u32,
    column: u32,
) -> *mut EngineResult {
    let jump = catch_unwind(AssertUnwindSafe(|| {
        let engine = unsafe { engine.as_ref() }?;
        if path.is_null() {
            return None;
        }
        let path = unsafe { CStr::from_ptr(path) }.to_str().ok()?;
        engine.preview_location(relative_path(path)?, line, column)
    }))
    .unwrap_or(None);
    EngineResult::jump(jump).into_raw()
}

/// # Safety
/// `engine` must be null or a live, exclusively borrowed handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn qf_engine_jump_from_preview(
    engine: *mut Engine,
    page: u32,
    x: f64,
    y: f64,
) -> *mut EngineResult {
    let jump = catch_unwind(AssertUnwindSafe(|| {
        unsafe { engine.as_ref() }?.source_location(page, x, y)
    }))
    .unwrap_or(None);
    EngineResult::jump(jump).into_raw()
}
