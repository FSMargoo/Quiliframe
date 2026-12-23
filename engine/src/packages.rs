use std::collections::HashMap;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use cap_std::{ambient_authority, fs::Dir};
use typst::diag::{FileError, FileResult, PackageError};
use typst::syntax::package::PackageSpec;
use typst_kit::download::{Downloader, ProgressSink};
use typst_kit::package::{
    DEFAULT_NAMESPACE, PackageStorage, default_package_cache_path, default_package_path,
};

/// Resolve packages separately from the project. A package's files can only be
/// opened relative to its version directory, not its parent or the project.
#[derive(Default)]
pub(crate) struct Packages {
    local: Option<PathBuf>,
    cache: Option<PathBuf>,
    resolved: HashMap<PackageSpec, FileResult<Arc<Dir>>>,
}

impl Packages {
    pub(crate) fn system() -> Self {
        Self::new(default_package_path(), default_package_cache_path())
    }

    pub(crate) fn new(local: Option<PathBuf>, cache: Option<PathBuf>) -> Self {
        Self {
            local,
            cache,
            resolved: HashMap::new(),
        }
    }

    pub(crate) fn begin(&mut self) {
        self.resolved.clear();
    }

    pub(crate) fn open(&mut self, spec: &PackageSpec, allow_network: bool) -> FileResult<Arc<Dir>> {
        if let Some(resolved) = self.resolved.get(spec) {
            return resolved.clone();
        }
        let resolved = self.resolve(spec, allow_network).map(Arc::new);
        self.resolved.insert(spec.clone(), resolved.clone());
        resolved
    }

    fn resolve(&self, spec: &PackageSpec, allow_network: bool) -> FileResult<Dir> {
        let parent = Path::new(spec.namespace.as_str()).join(spec.name.as_str());
        let version = spec.version.to_string();
        let relative = parent.join(&version);
        for base in [self.local.as_ref(), self.cache.as_ref()]
            .into_iter()
            .flatten()
        {
            match Dir::open_ambient_dir(base, ambient_authority())
                .and_then(|dir| dir.open_dir(&relative))
            {
                Ok(dir) => return Ok(dir),
                Err(err) if err.kind() == io::ErrorKind::NotFound => (),
                Err(err) => return Err(FileError::from_io(err, &relative)),
            }
        }

        if spec.namespace != DEFAULT_NAMESPACE {
            return Err(PackageError::NotFound(spec.clone()).into());
        }
        if !allow_network {
            return Err(package_error(format!(
                "{spec} is not installed and package downloads are disabled"
            )));
        }
        let cache_path = self
            .cache
            .as_deref()
            .ok_or_else(|| package_error("no package cache directory is available".into()))?;
        Self::fetch(spec, cache_path, &parent, &relative)
    }

    fn fetch(
        spec: &PackageSpec,
        cache_path: &Path,
        parent: &Path,
        relative: &Path,
    ) -> FileResult<Dir> {
        let cache_error =
            |err: io::Error| package_error(format!("cannot write package cache: {err}"));
        fs::create_dir_all(cache_path).map_err(cache_error)?;
        let cache = Dir::open_ambient_dir(cache_path, ambient_authority()).map_err(cache_error)?;
        cache.create_dir_all(parent).map_err(cache_error)?;

        // Let the official tooling fetch and unpack into a private staging
        // directory. Publish only the completed version via capability-relative
        // rename so an existing cache entry cannot redirect unpacking.
        let staging = tempfile::Builder::new()
            .prefix(".quillframe-")
            .tempdir_in(cache_path)
            .map_err(cache_error)?;
        let storage = PackageStorage::new(
            Some(staging.path().to_owned()),
            Some(staging.path().join("local")),
            Downloader::new(concat!("Quillframe/", env!("CARGO_PKG_VERSION"))),
        );
        storage.prepare_package(spec, &mut ProgressSink)?;
        let staged =
            Dir::open_ambient_dir(staging.path(), ambient_authority()).map_err(cache_error)?;
        let publish = staged.rename(relative, &cache, relative);
        match cache.open_dir(relative) {
            Ok(dir) => Ok(dir), // another process may have installed the same version
            Err(err) => Err(cache_error(publish.err().unwrap_or(err))),
        }
    }
}

fn package_error(message: String) -> FileError {
    PackageError::Other(Some(message.into())).into()
}
