use std::collections::HashMap;
use std::io::{self, Read};
use std::path::{Component, Path, PathBuf};
use std::sync::{LazyLock, Mutex, MutexGuard};

use cap_std::ambient_authority;
#[cfg(unix)]
use cap_std::fs::OpenOptionsExt;
use cap_std::fs::{Dir, OpenOptions};
use chrono::{DateTime, Datelike, FixedOffset, Local, Utc};
use typst::diag::{FileError, FileResult};
use typst::foundations::{Bytes, Datetime};
use typst::syntax::{FileId, Source, VirtualPath, is_newline};
use typst::text::{Font, FontBook};
use typst::utils::LazyHash;
use typst::{Library, LibraryExt, World};
use typst_ide::IdeWorld;
use typst_kit::fonts::{FontSlot, Fonts};

use crate::packages::Packages;

static LIBRARY: LazyLock<LazyHash<Library>> = LazyLock::new(|| LazyHash::new(Library::default()));

const CMU_SERIF_FAMILY: &str = "CMU Serif";
// Computer Modern Unicode 0.7.0; see engine/assets/cmu-serif/README.md.
const CMU_SERIF: [&[u8]; 4] = [
    include_bytes!("../assets/cmu-serif/cmunrm.otf"),
    include_bytes!("../assets/cmu-serif/cmunbx.otf"),
    include_bytes!("../assets/cmu-serif/cmunti.otf"),
    include_bytes!("../assets/cmu-serif/cmunbi.otf"),
];

static FONTS: LazyLock<SharedFonts> = LazyLock::new(|| {
    let discovered = Fonts::searcher().search();
    let mut book = FontBook::new();
    let mut fonts = Vec::with_capacity(discovered.fonts.len() + CMU_SERIF.len());
    for (index, slot) in discovered.fonts.into_iter().enumerate() {
        let info = discovered.book.info(index).expect("font slot has metadata");
        // An installed copy could otherwise win variant selection (e.g. if it
        // labels its Roman face weight 400 instead of the bundled face's 500).
        if !info.family.eq_ignore_ascii_case(CMU_SERIF_FAMILY) {
            book.push(info.clone());
            fonts.push(SharedFont::Discovered(slot));
        }
    }
    for data in CMU_SERIF {
        let font = Font::new(Bytes::new(data), 0).expect("bundled CMU Serif face is valid");
        book.push(font.info().clone());
        fonts.push(SharedFont::Embedded(font));
    }
    SharedFonts {
        book: LazyHash::new(book),
        fonts,
    }
});

/// Resolve the shared library and font index once on the engine's worker.
/// Font data itself stays lazy until a face is requested by a document.
pub(crate) fn prepare_resources() {
    LazyLock::force(&LIBRARY);
    LazyLock::force(&FONTS);
}

struct SharedFonts {
    book: LazyHash<FontBook>,
    fonts: Vec<SharedFont>,
}

enum SharedFont {
    Discovered(FontSlot),
    Embedded(Font),
}

#[derive(Default)]
struct Files {
    packages: Packages,
    slots: HashMap<FileId, FileSlot>,
    generation: u64,
}

#[derive(Default)]
struct FileSlot {
    used: u64,
    /// A single consistent snapshot per compile, shared by `source` and `file`.
    bytes: Option<FileResult<Bytes>>,
    source: Option<FileResult<Source>>,
    /// The last parsed source survives recompilation for incremental reparsing.
    parsed: Option<Source>,
}

impl FileSlot {
    fn read(
        &mut self,
        id: FileId,
        load: impl FnOnce(FileId) -> FileResult<Bytes>,
    ) -> FileResult<Bytes> {
        self.bytes.get_or_insert_with(|| load(id)).clone()
    }

    fn parse(
        &mut self,
        id: FileId,
        load: impl FnOnce(FileId) -> FileResult<Bytes>,
    ) -> FileResult<Source> {
        if let Some(source) = &self.source {
            return source.clone();
        }
        let source = self
            .read(id, load)
            .and_then(|bytes| Ok(self.replace(id, bytes.as_str()?)));
        self.source = Some(source.clone());
        source
    }

    fn replace(&mut self, id: FileId, text: &str) -> Source {
        match &mut self.parsed {
            Some(previous) => {
                if previous.text() != text {
                    previous.replace(text);
                }
                previous.clone()
            }
            None => {
                let source = Source::new(id, text.to_owned());
                self.parsed = Some(source.clone());
                source
            }
        }
    }
}

pub(crate) struct CompileWorld {
    root: Option<Dir>,
    main: FileId,
    overlays: HashMap<PathBuf, Bytes>,
    completion_source: Option<(Source, Bytes)>,
    allow_network: bool,
    date: DateTime<Utc>,
    files: Mutex<Files>,
}

impl CompileWorld {
    pub(crate) fn new() -> Self {
        Self {
            root: None,
            main: file_id("main.typ"),
            overlays: HashMap::new(),
            completion_source: None,
            allow_network: false,
            date: DateTime::<Utc>::UNIX_EPOCH,
            files: Mutex::new(Files {
                packages: Packages::system(),
                ..Files::default()
            }),
        }
    }

    pub(crate) fn begin(
        &mut self,
        root: Option<&Path>,
        entry: &Path,
        overlays: HashMap<PathBuf, Bytes>,
        allow_network: bool,
    ) -> Result<(), String> {
        let dir = root
            .map(|root| {
                Dir::open_ambient_dir(root, ambient_authority())
                    .map_err(|err| format!("Cannot open the project folder: {err}"))
            })
            .transpose()?;
        self.root = dir;
        self.main = file_id(entry);
        self.overlays = overlays;
        self.completion_source = None;
        self.allow_network = allow_network;
        self.date = Utc::now();
        let files = self.files.get_mut().unwrap_or_else(|err| err.into_inner());
        files.generation = files.generation.saturating_add(1);
        let generation = files.generation;
        files.slots.retain(|_, slot| {
            // Age out sources which the active project has not requested in a
            // while instead of accumulating every file opened by the editor.
            slot.bytes = None;
            slot.source = None;
            generation.saturating_sub(slot.used) <= 24
        });
        files.packages.begin();
        Ok(())
    }

    /// Use a repaired target only for one IDE query; don't update the parsed
    /// slot so future requests can still incrementally edit the real buffer.
    pub(crate) fn with_completion_source<T>(
        &mut self,
        source: &Source,
        query: impl FnOnce(&Self) -> T,
    ) -> T {
        self.completion_source = Some((source.clone(), Bytes::from_string(source.clone())));
        let result = query(self);
        self.completion_source = None;
        result
    }

    pub(crate) fn snapshot(&self) -> Snapshot {
        let sources = self
            .lock()
            .slots
            .iter()
            .filter_map(|(&id, slot)| Some((id, slot.source.as_ref()?.as_ref().ok()?.clone())))
            .collect();
        Snapshot {
            main: self.main,
            sources,
        }
    }

    fn lock(&self) -> MutexGuard<'_, Files> {
        self.files.lock().unwrap_or_else(|err| err.into_inner())
    }

    fn with_file<T>(
        &self,
        id: FileId,
        run: impl FnOnce(&mut FileSlot, &mut Packages) -> FileResult<T>,
    ) -> FileResult<T> {
        let mut files = self.lock();
        let Files {
            packages,
            slots,
            generation,
        } = &mut *files;
        let slot = slots.entry(id).or_default();
        slot.used = *generation;
        run(slot, packages)
    }

    fn load(&self, id: FileId, packages: &mut Packages) -> FileResult<Bytes> {
        let relative = id.vpath().as_rootless_path();
        if relative
            .components()
            .any(|part| !matches!(part, Component::Normal(_)))
        {
            return Err(FileError::AccessDenied);
        }
        if relative.as_os_str().is_empty() {
            return Err(FileError::IsDirectory);
        }
        if let Some(spec) = id.package() {
            let dir = packages.open(spec, self.allow_network)?;
            return read_file(&dir, relative);
        }
        if let Some(bytes) = self.overlays.get(relative) {
            return Ok(bytes.clone());
        }
        match &self.root {
            Some(dir) => read_file(dir, relative),
            None => Err(FileError::NotFound(relative.to_owned())),
        }
    }
}

impl World for CompileWorld {
    fn library(&self) -> &LazyHash<Library> {
        &LIBRARY
    }
    fn book(&self) -> &LazyHash<FontBook> {
        &FONTS.book
    }
    fn main(&self) -> FileId {
        self.main
    }

    fn source(&self, id: FileId) -> FileResult<Source> {
        if let Some((source, _)) = &self.completion_source
            && source.id() == id
        {
            return Ok(source.clone());
        }
        self.with_file(id, |slot, packages| {
            slot.parse(id, |id| self.load(id, packages))
        })
    }

    fn file(&self, id: FileId) -> FileResult<Bytes> {
        if let Some((source, bytes)) = &self.completion_source
            && source.id() == id
        {
            return Ok(bytes.clone());
        }
        self.with_file(id, |slot, packages| {
            slot.read(id, |id| self.load(id, packages))
        })
    }

    fn font(&self, index: usize) -> Option<Font> {
        match FONTS.fonts.get(index)? {
            SharedFont::Discovered(slot) => slot.get(),
            SharedFont::Embedded(font) => Some(font.clone()),
        }
    }
    fn today(&self, offset: Option<i64>) -> Option<Datetime> {
        today(self.date, offset)
    }
}

impl IdeWorld for CompileWorld {
    fn upcast(&self) -> &dyn World {
        self
    }

    fn files(&self) -> Vec<FileId> {
        // The current buffers are the file list supplied by the editor. Do not
        // crawl the filesystem or expose stale slots from a different root.
        self.overlays.keys().map(file_id).collect()
    }
}

/// Read-only world containing just the sources observed during a successful
/// render. Jumping must not pick up later on-disk file contents or fetch packages.
pub(crate) struct Snapshot {
    main: FileId,
    sources: HashMap<FileId, Source>,
}

impl Snapshot {
    pub(crate) fn project_source(&self, path: &Path) -> Option<&Source> {
        // Consult the snapshot before manufacturing a new Typst file ID; an
        // arbitrary path supplied to jump must not grow Typst's global interner.
        self.sources.values().find(|source| {
            let id = source.id();
            id.package().is_none() && id.vpath().as_rootless_path() == path
        })
    }
}

impl World for Snapshot {
    fn library(&self) -> &LazyHash<Library> {
        &LIBRARY
    }
    fn book(&self) -> &LazyHash<FontBook> {
        &FONTS.book
    }
    fn main(&self) -> FileId {
        self.main
    }

    fn source(&self, id: FileId) -> FileResult<Source> {
        self.sources
            .get(&id)
            .cloned()
            .ok_or_else(|| FileError::NotFound(id.vpath().as_rootless_path().to_owned()))
    }

    fn file(&self, _: FileId) -> FileResult<Bytes> {
        Err(FileError::AccessDenied)
    }
    fn font(&self, _: usize) -> Option<Font> {
        None
    }
    fn today(&self, _: Option<i64>) -> Option<Datetime> {
        None
    }
}

impl IdeWorld for Snapshot {
    fn upcast(&self) -> &dyn World {
        self
    }
}

#[cfg(unix)]
fn read_options() -> OpenOptions {
    let mut options = OpenOptions::new();
    // Opening a FIFO shouldn't block the editor before we can check its type.
    options
        .read(true)
        .custom_flags(libc::O_NONBLOCK | libc::O_NOCTTY);
    options
}

#[cfg(not(unix))]
fn read_options() -> OpenOptions {
    let mut options = OpenOptions::new();
    options.read(true);
    options
}

fn read_file(dir: &Dir, path: &Path) -> FileResult<Bytes> {
    let map_error = |err: io::Error| FileError::from_io(err, path);
    // A capability-relative open checks symlink targets at each component;
    // there is no canonicalize-then-reopen window allowing a path to escape.
    let mut file = dir.open_with(path, &read_options()).map_err(map_error)?;
    let kind = file.metadata().map_err(map_error)?.file_type();
    if kind.is_dir() {
        return Err(FileError::IsDirectory);
    }
    if !kind.is_file() {
        return Err(FileError::AccessDenied);
    }
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes).map_err(map_error)?;
    Ok(Bytes::new(bytes))
}

pub(crate) fn relative_path(value: &str) -> Option<&Path> {
    if value.contains(['\\', '\0']) || value.split('/').any(|part| matches!(part, "" | "." | ".."))
    {
        return None;
    }
    let path = Path::new(value);
    path.components()
        .all(|part| matches!(part, Component::Normal(_)))
        .then_some(path)
}

pub(crate) fn file_id(path: impl AsRef<Path>) -> FileId {
    FileId::new(None, VirtualPath::new(path))
}

/// Only return project-relative paths (package files are not editor documents).
pub(crate) fn project_path(id: FileId) -> Option<&'static str> {
    if id.package().is_some() {
        return None;
    }
    let path = id.vpath().as_rootless_path().to_str()?;
    relative_path(path)?;
    Some(path)
}

/// Locations use one-based UTF-8 byte positions, not Unicode scalars.
pub(crate) fn line_column(source: &Source, offset: usize) -> Option<(usize, usize)> {
    let line = source.lines().byte_to_line(offset)?;
    let start = source.lines().line_to_byte(line)?;
    Some((line + 1, offset - start + 1))
}

pub(crate) fn byte_offset(source: &Source, line: u32, col: u32) -> Option<usize> {
    let line = line.checked_sub(1)? as usize;
    let column = col.checked_sub(1)? as usize;
    let range = source.lines().line_to_range(line)?;
    let length = source.text()[range.clone()]
        .trim_end_matches(is_newline)
        .len();
    if column > length {
        return None;
    }
    let offset = range.start + column;
    source.text().is_char_boundary(offset).then_some(offset)
}

fn today(date: DateTime<Utc>, offset: Option<i64>) -> Option<Datetime> {
    let date = match offset {
        Some(hours) => {
            let seconds = i32::try_from(hours.checked_mul(3600)?).ok()?;
            date.with_timezone(&FixedOffset::east_opt(seconds)?)
                .date_naive()
        }
        None => date.with_timezone(&Local).date_naive(),
    };
    Datetime::from_ymd(date.year(), date.month() as u8, date.day() as u8)
}

#[cfg(test)]
mod tests {
    use std::fs;

    use typst::diag::{SourceResult, Warned};
    use typst::layout::{Frame, FrameItem, PagedDocument};
    use typst::text::TextItem;

    use super::*;

    fn package(base: &Path, namespace: &str, name: &str, source: &str) -> PathBuf {
        let root = base.join(namespace).join(name).join("0.1.0");
        fs::create_dir_all(&root).unwrap();
        fs::write(root.join("entry.typ"), source).unwrap();
        fs::write(
            root.join("typst.toml"),
            format!(
                "[package]\nname = {name:?}\nversion = \"0.1.0\"\nentrypoint = \"entry.typ\"\n"
            ),
        )
        .unwrap();
        root
    }

    fn render(
        world: &mut CompileWorld,
        text: &str,
        network: bool,
    ) -> Warned<SourceResult<PagedDocument>> {
        let entry = Path::new("main.typ");
        world
            .begin(
                None,
                entry,
                HashMap::from([(entry.to_owned(), Bytes::from_string(text.to_owned()))]),
                network,
            )
            .unwrap();
        typst::compile(world)
    }

    fn compile(world: &mut CompileWorld, text: &str, network: bool) -> Vec<String> {
        match render(world, text, network).output {
            Err(errors) => errors.iter().map(|d| d.message.to_string()).collect(),
            Ok(document) => {
                assert_eq!(document.pages.len(), 1);
                Vec::new()
            }
        }
    }

    fn collect_text<'a>(frame: &'a Frame, runs: &mut Vec<&'a TextItem>) {
        for (_, item) in frame.items() {
            match item {
                FrameItem::Group(group) => collect_text(&group.frame, runs),
                FrameItem::Text(text) => runs.push(text),
                _ => (),
            }
        }
    }

    // OpenType name ID 6 is the PostScript name carried into PDF fonts.
    fn postscript_name(text: &TextItem) -> String {
        text.font.find_name(6).unwrap()
    }

    #[test]
    fn renders_with_all_four_bundled_cmu_serif_faces() {
        let mut world = CompileWorld::new();
        assert_eq!(world.book().select_family("cmu serif").count(), 4);
        let result = render(
            &mut world,
            concat!(
                "#set text(font: \"CMU Serif\")\n",
                "Roman #strong[Heavy] #emph[Sloped] #strong[#emph[Both]]",
            ),
            false,
        );
        assert!(result.warnings.is_empty(), "{:?}", result.warnings);
        let document = result.output.unwrap();
        let mut runs = Vec::new();
        collect_text(&document.pages[0].frame, &mut runs);
        for ((label, name), bytes) in [
            ("Roman", "CMUSerif-Roman"),
            ("Heavy", "CMUSerif-Bold"),
            ("Sloped", "CMUSerif-Italic"),
            ("Both", "CMUSerif-BoldItalic"),
        ]
        .into_iter()
        .zip(CMU_SERIF)
        {
            let run = runs.iter().find(|run| run.text.contains(label)).unwrap();
            assert_eq!(postscript_name(run), name);
            assert!(
                run.font.data().as_slice() == bytes,
                "{name} was not bundled"
            );
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn mixed_template_uses_songti_for_chinese_and_its_punctuation() {
        let mut world = CompileWorld::new();
        if !world.book().contains_family("songti sc")
            && !Path::new("/System/Library/Fonts/Supplemental/Songti.ttc").is_file()
        {
            eprintln!("Songti SC is not installed; skipping the platform font check");
            return;
        }
        let result = render(
            &mut world,
            concat!(
                "#set text(lang: \"zh\", region: \"cn\", font: (\n",
                "  (name: \"CMU Serif\", covers: \"latin-in-cjk\"), \"Songti SC\"))\n",
                "English 中文，“宋体”——‘字号’·排版。 #strong[加粗 Heavy]",
            ),
            false,
        );
        assert!(result.warnings.is_empty(), "{:?}", result.warnings);
        let document = result.output.unwrap();
        let mut runs = Vec::new();
        collect_text(&document.pages[0].frame, &mut runs);
        for (probe, name) in [
            ("English", "CMUSerif-Roman"),
            ("Heavy", "CMUSerif-Bold"),
            ("加粗", "STSongti-SC-Bold"),
        ] {
            assert!(
                runs.iter()
                    .any(|run| { run.text.contains(probe) && postscript_name(run) == name }),
                "{probe:?} did not use {name}"
            );
        }
        for ch in "中文，。‘’“”—·".chars() {
            assert!(
                runs.iter().any(|run| {
                    run.text.contains(ch) && postscript_name(run) == "STSongti-SC-Regular"
                }),
                "{ch:?} did not use STSongti-SC-Regular"
            );
        }
        assert!(runs.iter().flat_map(|text| &text.glyphs).all(|g| g.id != 0));
    }

    #[test]
    fn local_and_cached_packages_render_without_network() {
        let local = tempfile::tempdir().unwrap();
        let cache = tempfile::tempdir().unwrap();
        package(
            local.path(),
            "local",
            "qf-fixture-a",
            "#let value = \"local\"",
        );
        package(
            cache.path(),
            "preview",
            "qf-fixture-b",
            "#let value = \"cached\"",
        );
        let mut world = CompileWorld::new();
        world.lock().packages = Packages::new(Some(local.path().into()), Some(cache.path().into()));
        let errors = compile(
            &mut world,
            concat!(
                "#import \"@local/qf-fixture-a:0.1.0\" as local\n",
                "#import \"@preview/qf-fixture-b:0.1.0\" as cached\n",
                "#assert.eq(local.value + cached.value, \"localcached\")\n",
                "Offline packages work.",
            ),
            false,
        );
        assert!(errors.is_empty(), "{errors:?}");
        let errors = compile(
            &mut world,
            "#import \"@preview/qf-not-installed:0.1.0\"",
            false,
        );
        assert!(
            errors.iter().any(|d| d.contains("downloads are disabled")),
            "{errors:?}"
        );
    }

    #[cfg(unix)]
    #[test]
    fn a_package_cannot_read_a_sibling_package_version() {
        let cache = tempfile::tempdir().unwrap();
        let next = package(
            cache.path(),
            "preview",
            "qf-fixture",
            "#include \"link.typ\"",
        );
        fs::write(next.parent().unwrap().join("secret.typ"), "Outside package").unwrap();
        std::os::unix::fs::symlink("../secret.typ", next.join("link.typ")).unwrap();
        let mut world = CompileWorld::new();
        world.lock().packages = Packages::new(None, Some(cache.path().into()));
        let errors = compile(&mut world, "#include \"@preview/qf-fixture:0.1.0\"", false);
        assert!(
            errors.iter().any(|d| d.contains("access denied")),
            "{errors:?}"
        );
    }

    #[test]
    #[ignore = "contacts the official Typst package registry; opt-in test"]
    fn downloads_package_only_when_enabled_and_reuses_cache_offline() {
        let cache = tempfile::tempdir().unwrap();
        let mut world = CompileWorld::new();
        world.lock().packages = Packages::new(None, Some(cache.path().into()));
        let input = "#import \"@preview/wordometer:0.1.4\"\nPackage loaded.";
        assert!(
            compile(&mut world, input, false)
                .iter()
                .any(|d| d.contains("downloads are disabled"))
        );
        let errors = compile(&mut world, input, true);
        assert!(errors.is_empty(), "{errors:?}");
        assert!(
            cache
                .path()
                .join("preview/wordometer/0.1.4/typst.toml")
                .is_file()
        );
        let errors = compile(&mut world, input, false);
        assert!(errors.is_empty(), "{errors:?}");
    }
}
