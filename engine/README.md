# Quillframe Typst engine

A persistent Rust C ABI embedding the official Typst 0.14.2 compiler, PDF exporter, and IDE tools. It compiles the editor's UTF-8 buffers directly into memory, without starting a subprocess or depending on a local Typst install.

## Build and verify

Run from this directory on the Mac that will run the app (Rust 1.96.0 and Xcode Command Line Tools were tested):

```sh
mkdir -p .cargo-home .tmp
export CARGO_HOME="$PWD/.cargo-home" TMPDIR="$PWD/.tmp"
export MACOSX_DEPLOYMENT_TARGET=14.0
cargo build --release --locked
cargo test --release --locked --offline
```

The result is `target/release/libquillframe_typst.dylib`, with install ID `@rpath/libquillframe_typst.dylib`. Copy it into the application bundle's Frameworks directory and sign it as part of the bundle. Pass its full bundle path to `dlopen` and keep the library loaded for the lifetime of its handles. The first build needs to fetch the Cargo dependencies; subsequent builds can use `--offline`. The compiler's basic rendering and the default tests use no network. The optional live package test contacts the official registry and writes only to its temporary test cache:

```sh
cargo test --release --locked --offline downloads_package_only_when_enabled_and_reuses_cache_offline -- --ignored
```

## ABI

The declarations are in [quillframe_typst.h](quillframe_typst.h). Create one engine for a series of compiles. Serialize calls on that engine and free it when done. Each call returning a result gives the caller ownership of one independent result, even when compilation failed or a jump has no match. The result JSON and PDF byte pointers are borrowed and read-only; copy them before freeing the result. `qf_result_pdf` returns a null pointer and zero length when there is no PDF. `qf_engine_version()` returns an immutable, library-owned C string containing the Typst version (`0.14.2`).

`qf_engine_compile` accepts one NUL-terminated JSON object with all four fields:

```json
{"root":"/absolute/project","entry":"chapters/main.typ","overlays":{"chapters/main.typ":"= Live buffer","chapters/other.typ":"Draft"},"allowNetwork":false}
```

- `root` is an absolute directory or `null`. A draft (`null`) can only access its current overlays as project files; it never reads the working directory or a previously selected project folder.
- `entry` and overlay keys are nonempty, slash-separated project-relative paths with no leading or trailing slash, empty components, `.` or `..` components, backslash or NUL. Overlays replace the full previous overlay set on every compile, take priority over disk, and may name files that do not yet exist. Overlay values are UTF-8 strings, including for text used via `read`.
- Project filesystem reads are relative to a directory capability, rather than a canonicalize-and-reopen check. Parent traversal out of that capability and symlink escapes are blocked; relative symlinks that stay within it are permitted. Absolute symlink targets are rejected. Typst's own `/file.typ` syntax refers to a file at the project root, not the OS root.
- Typst packages are a separate, version-scoped lookup. On macOS the engine checks `~/Library/Application Support/typst/packages` first and `~/Library/Caches/typst/packages` second. Packages can be imported offline, even by drafts, if already installed; their project-style paths are scoped to their own package version. Only an explicitly enabled `allowNetwork` permits a missing `@preview` package to be downloaded from the official Typst registry. Downloads use Typst's package tooling and are staged in the standard cache before publication. The engine never uploads document buffers. The host needs network/cache permissions if its app sandbox is enabled.

Compile JSON has exactly the following shape:

```json
{"diagnostics":[{"severity":"error","message":"unknown variable: missing","hints":[],"path":"chapters/main.typ","line":2,"column":8}],"pageCount":0,"elapsedMs":1}
```

`severity` is `error` or `warning`. `path` is project-relative or null; `line` and `column` are 1-based or null. Columns count **UTF-8 bytes** from Typst's line start, not screen columns, Unicode scalars or UTF-16 units; a tab counts for one byte. For example, the `missing` in `前🙂 #missing` starts at byte column 10. Diagnostics within external packages link to the first applicable project trace location when one is available. Success requires a non-null, nonempty PDF and positive `pageCount`; a successful result may contain warnings. `elapsedMs` is the floor in milliseconds of wall-clock time from request decoding through compile/export (so a fast compile can report zero).

A successful compile retains its frames and source snapshot for `qf_engine_jump_from_source` (`{"page":1,"x":72,"y":72}` or `null`) and `qf_engine_jump_from_preview` (`{"path":"chapters/main.typ","line":2,"column":8}` or `null`). Page numbers are 1-based; `x`/`y` are PDF points measured from the top-left. Source-to-preview is best-effort for visible text/math, using the first matching page; reverse lookup returns only a source position (not a PDF hyperlink/URL). A failed compile invalidates jump results, and jumps never read updated disk files or fetch packages.

## Contextual completion

`qf_engine_complete` uses the pinned official `typst_ide::autocomplete`. Use a separate engine handle and a background queue for completion if it must run alongside PDF compiles, and discard responses for stale editor revisions. Completion has no effect on the compiler's source slots or retained PDF/jump snapshot, even when called on the same handle.

Pass a NUL-terminated JSON object with the same project fields as compile, plus `path` (the active file's project-relative path; it need not be `entry`), `cursorByte` (a zero-based UTF-8 byte offset on a character boundary), and `explicit` (true for a manually requested completion):

```json
{"root":null,"entry":"main.typ","overlays":{"main.typ":"#al"},"allowNetwork":false,"path":"main.typ","cursorByte":3,"explicit":false}
```

Set `allowNetwork` to `false`; autocomplete never downloads packages, even if this flag is set to `true`. Installed/cached packages and files inside the selected project may be read as in compilation, but no document is written. File path suggestions use the overlay list, and the completer does not use an earlier PDF to suggest labels. Semantic completion can internally trace Typst expressions and analyze imports, but does not render or export a new preview.

Math completion works in inline and display equations, including while the closing `$` is missing. For example, `$fra` suggests `frac`, `$frac(sq` suggests `sqrt`, and `$mat(del` suggests the `delim` parameter, all from Typst's IDE. When editing an existing function name, keep the real argument list rather than appending a new one.

A completion result has no PDF. Read its JSON and free its result with the usual ABI functions. A shortened response for `#al`:

```json
{"replaceStartByte":1,"replaceEndByte":3,"items":[{"label":"align","apply":"align(${})","kind":"func","detail":"Aligns content horizontally and vertically."}]}
```

Replace `[replaceStartByte, replaceEndByte)` in the same editor revision. The end can be after the caret when completing within an existing token. Use `label` when `apply` is null; otherwise `apply` may include Typst's snippet placeholders, `${}` or `${placeholder}`. `detail` may be null. The available kind strings are `syntax`, `func`, `type`, `param`, `constant`, `path`, `package`, `label`, `font`, and `symbol`. `items` is empty for unavailable or invalid completions; ignore the range when empty.

## Incremental compilation

The world keeps Typst source identities and syntax trees across calls, reusing the unchanged tree or incrementally reparsing changed text. Each compile reads a referenced file at most once through the world; project disk files are refreshed between compiles rather than relying on timestamps. Byte and source lookups share a scoped file snapshot. Typst's memoization is used across compiles and aged periodically. Bundled fonts and system font metadata are scanned once per process; font files are loaded on demand. `datetime.today()` uses the current local calendar date (or the requested UTC-hour offset), with one captured time per compile.

## Upstream licenses

The official [Typst](https://github.com/typst/typst) and [Typst Assets](https://github.com/typst/typst-assets) crates are Apache-2.0. The pinned asset release contains [Libertinus Serif](https://github.com/alerque/libertinus) under the SIL Open Font License 1.1, [New Computer Modern / New Computer Modern Math](https://ctan.org/pkg/newcomputermodern) under the GUST Font License / LPPL 1.3c (as declared in the embedded fonts' name tables), [DejaVu Sans Mono](https://dejavu-fonts.github.io/License.html) under the DejaVu/Bitstream Vera terms, and Foxit PDF fallback assets under the PDFium BSD terms. System fonts are not shipped. The macOS bundle includes dependency and font notices; see [Cargo.lock](Cargo.lock) for the locked Rust dependency set.
