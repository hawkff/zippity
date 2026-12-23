use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    hash::{Hash, Hasher},
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::{Path, PathBuf},
    process::Command,
    time::{Duration, UNIX_EPOCH},
};

use serde::{Deserialize, Serialize};

use crate::{
    engine,
    error::{Error, Result},
    finder,
    listing::{self, Entry},
    process,
    source::{Format, folder},
};

#[derive(Clone, Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum Change {
    Delete { path: String },
    Rename { from: String, to: String },
    Put(Put),
}

/// A local file, folder, or link to add at `path`, as it was when it was staged.
#[derive(Clone, Deserialize, Serialize)]
pub struct Put {
    pub path: String,
    pub source: PathBuf,
    pub stamp: String,
}

#[derive(Clone, Serialize)]
pub struct Planned {
    #[serde(flatten)]
    pub entry: Entry,
    pub origin: Option<String>,
    pub input: Option<PathBuf>,
    pub stamp: Option<String>,
}

#[derive(Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Options {
    #[serde(default = "normal_compression")]
    pub level: u8,
    #[serde(default)]
    pub encrypt_headers: bool,
    #[serde(default)]
    pub zip_crypto: bool,
    pub volume_bytes: Option<u64>,
    /// Compression method, such as LZMA2, PPMd, or Deflate.
    pub method: Option<String>,
    /// Dictionary size, or memory for PPMd, such as 64m.
    pub dictionary: Option<String>,
    /// Fast bytes for LZMA and Deflate, model order for PPMd.
    pub word_size: Option<u32>,
    /// Solid blocks: on, off, or a block size such as 4g for 7z; on or off for RAR.
    pub solid: Option<String>,
}

/// A size such as 64m: digits and a k, m, or g unit, read the same way by 7zz and rar.
fn size_value(size: &str) -> Result<&str> {
    let valid = size.strip_suffix(['k', 'm', 'g']).is_some_and(|digits| {
        (1..=5).contains(&digits.len())
            && !digits.starts_with('0')
            && digits.bytes().all(|b| b.is_ascii_digit())
    });
    if valid {
        Ok(size)
    } else {
        Err(Error::new(
            "request",
            "Sizes are a number with k, m, or g, such as 64m",
        ))
    }
}

/// 7-Zip's method string for `options`, such as PPMd:mem=256m:o=16, with the property
/// names each method reads and the word sizes its encoder accepts.
fn method_value(format: Format, options: &Options) -> Result<String> {
    let requested = options
        .method
        .as_deref()
        .unwrap_or(if format == Format::Zip {
            "Deflate"
        } else {
            "LZMA2"
        });
    let known = [
        "LZMA2",
        "LZMA",
        "PPMd",
        "BZip2",
        "Deflate",
        "Deflate64",
        "Copy",
    ];
    let method = known
        .into_iter()
        .find(|name| name.eq_ignore_ascii_case(requested))
        .filter(|name| format == Format::SevenZip || *name != "LZMA2")
        .ok_or_else(|| Error::new("request", "This format has no such compression method"))?;
    let (dictionary, word) = match method {
        "LZMA2" | "LZMA" => (Some("d"), Some(("fb", 5, 273))),
        // ZIP's PPMd variant stops at model order 16.
        "PPMd" => (
            Some("mem"),
            Some(("o", 2, if format == Format::Zip { 16 } else { 32 })),
        ),
        "BZip2" => (Some("d"), None),
        "Deflate" => (None, Some(("fb", 3, 258))),
        "Deflate64" => (None, Some(("fb", 3, 257))),
        _ => (None, None),
    };
    let mut value = method.to_owned();
    if let Some(size) = &options.dictionary {
        let name = dictionary
            .ok_or_else(|| Error::new("request", "This method has no dictionary size"))?;
        value += &format!(":{name}={}", size_value(size)?);
    }
    if let Some(size) = options.word_size {
        let (name, low, high) =
            word.ok_or_else(|| Error::new("request", "This method has no word size"))?;
        if !(low..=high).contains(&size) {
            return Err(Error::new(
                "request",
                format!("{method} word size must be {low} to {high}"),
            ));
        }
        value += &format!(":{name}={size}");
    }
    Ok(value)
}

/// Whether PATH holds an executable `program`.
fn available(program: &str) -> bool {
    std::env::var_os("PATH").is_some_and(|paths| {
        std::env::split_paths(&paths).any(|path| {
            fs::metadata(path.join(program)).is_ok_and(|m| m.is_file() && m.mode() & 0o111 != 0)
        })
    })
}

pub fn rar_available() -> bool {
    available("rar")
}

fn normal_compression() -> u8 {
    5
}

fn input_stamp(path: &Path) -> Result<String> {
    let meta = fs::symlink_metadata(path)?;
    if !meta.is_file() && !meta.is_dir() && !meta.file_type().is_symlink() {
        return Err(Error::new(
            "unsupported",
            "Archive inputs must be files, folders, or symbolic links, not special files",
        ));
    }
    let mut hash = std::collections::hash_map::DefaultHasher::new();
    (
        meta.dev(),
        meta.ino(),
        meta.len(),
        meta.mtime(),
        meta.mtime_nsec(),
        meta.ctime(),
        meta.ctime_nsec(),
        meta.mode(),
    )
        .hash(&mut hash);
    Ok(format!("{:016x}", hash.finish()))
}

impl Put {
    /// What the archive will hold, unless the input changed since it was staged.
    pub fn entry(&self) -> Result<Entry> {
        listing::validate_path(&self.path)?;
        if input_stamp(&self.source)? != self.stamp {
            return Err(Error::new(
                "changed",
                "An added file changed; add it again before saving",
            ));
        }
        input_entry(&self.path, &self.source)
    }
}

fn input_entry(path: &str, source: &Path) -> Result<Entry> {
    let meta = fs::symlink_metadata(source)?;
    let link = if meta.file_type().is_symlink() {
        let target = fs::read_link(source)?;
        let target = target
            .to_str()
            .ok_or_else(|| Error::new("unsupported", "Link targets must be valid UTF-8"))?;
        Some(target.to_owned())
    } else {
        None
    };
    Ok(Entry {
        path: path.into(),
        original_path: path.into(),
        directory: meta.is_dir(),
        // A link is stored with its target, and has no data of its own.
        size: if meta.is_dir() || link.is_some() {
            0
        } else {
            meta.len()
        },
        modified: meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_secs_f64()),
        mode: Some(meta.mode() & 0o777),
        link,
        ..Entry::default()
    })
}

/// Lists local inputs for an archive. `skip_finder_files` leaves out Finder metadata files
/// found inside folders; archive members copied out for Save As keep theirs.
pub fn stage(sources: &[PathBuf], prefix: &str, skip_finder_files: bool) -> Result<Vec<Put>> {
    if !prefix.is_empty() {
        listing::validate_path(prefix)?;
    }
    let mut changes = Vec::new();
    fn visit(source: &Path, path: String, skip: bool, changes: &mut Vec<Put>) -> Result<()> {
        listing::validate_path(&path)?;
        let stamp = input_stamp(source)?;
        // A link is kept as a link, so only its folder is resolved.
        let source = if fs::symlink_metadata(source)?.file_type().is_symlink() {
            let name = source
                .file_name()
                .ok_or_else(|| Error::new("unsupported", "Input needs a filename"))?;
            folder(source).canonicalize()?.join(name)
        } else {
            source.canonicalize()?
        };
        changes.push(Put {
            path: path.clone(),
            source: source.clone(),
            stamp,
        });
        if changes.len() > listing::MAX_ENTRIES {
            return Err(Error::new("limit", "Too many archive inputs"));
        }
        if fs::symlink_metadata(&source)?.is_dir() {
            for child in fs::read_dir(&source)? {
                let child = child?;
                let name = child
                    .file_name()
                    .into_string()
                    .map_err(|_| Error::new("unsupported", "Input names must be valid UTF-8"))?;
                // Finder's folder settings, folder icons, and AppleDouble files; a selected
                // one is still added.
                if skip
                    && (name == ".DS_Store" || name == "Icon\r" || name.starts_with("._"))
                    && child.file_type()?.is_file()
                {
                    continue;
                }
                visit(&child.path(), format!("{path}/{name}"), skip, changes)?;
            }
        }
        Ok(())
    }
    for source in sources {
        let name = source
            .file_name()
            .and_then(|v| v.to_str())
            .ok_or_else(|| Error::new("unsupported", "Input needs a filename"))?;
        let path = if prefix.is_empty() {
            name.to_owned()
        } else {
            format!("{prefix}/{name}")
        };
        visit(source, path, skip_finder_files, &mut changes)?;
    }
    Ok(changes)
}

pub(crate) fn under(path: &str, parent: &str) -> bool {
    path == parent
        || path
            .strip_prefix(parent)
            .is_some_and(|s| s.starts_with('/'))
}

/// `root`, which callers check exists, and every key below it. Those keys sort from
/// `root/` up to `root0`, because '0' follows '/'.
fn subtree(entries: &BTreeMap<String, Planned>, root: &str) -> Vec<String> {
    let mut keys: Vec<_> = entries
        .range(format!("{root}/")..format!("{root}0"))
        .map(|(key, _)| key.clone())
        .collect();
    keys.push(root.to_owned());
    keys
}

pub fn plan(index: &engine::Index, changes: &[Change]) -> Result<Vec<Planned>> {
    if changes.len() > 10_000 {
        return Err(Error::new("limit", "Too many pending edits"));
    }
    let mut entries: BTreeMap<String, Planned> = index
        .entries
        .iter()
        .cloned()
        .map(|mut entry| {
            // The plugin shows none of these for an edit session.
            (entry.crc, entry.packed, entry.group) = (None, None, None);
            (
                entry.path.clone(),
                Planned {
                    origin: Some(entry.path.clone()),
                    entry,
                    input: None,
                    stamp: None,
                },
            )
        })
        .collect();
    for change in changes {
        let path = match change {
            Change::Delete { path } => {
                listing::validate_path(path)?;
                if !entries.contains_key(path) {
                    return Err(Error::new("missing", "Deleted member does not exist"));
                }
                for key in subtree(&entries, path) {
                    entries.remove(&key);
                }
                continue;
            }
            Change::Rename { from, to } => {
                listing::validate_path(from)?;
                listing::validate_path(to)?;
                if from == to {
                    continue;
                }
                if under(to, from) || under(from, to) {
                    return Err(Error::new(
                        "conflict",
                        "Rename source and destination overlap",
                    ));
                }
                if !entries.contains_key(from) {
                    return Err(Error::new("missing", "Renamed member does not exist"));
                }
                let moved = subtree(&entries, from);
                let mut replacements = Vec::new();
                for old in &moved {
                    let next = format!("{to}{}", &old[from.len()..]);
                    listing::validate_path(&next)?;
                    if entries.contains_key(&next) {
                        return Err(Error::new("conflict", "Rename destination already exists"));
                    }
                    replacements.push((old.clone(), next));
                }
                for (old, next) in replacements {
                    let mut value = entries.remove(&old).expect("selected entry");
                    value.entry.path = next.clone();
                    entries.insert(next, value);
                }
                to.as_str()
            }
            Change::Put(put) => {
                let (path, entry) = (&put.path, put.entry()?);
                if entries
                    .get(path)
                    .is_some_and(|old| old.entry.directory != entry.directory)
                {
                    return Err(Error::new(
                        "conflict",
                        "A file and directory cannot replace each other",
                    ));
                }
                entries.insert(
                    path.clone(),
                    Planned {
                        entry,
                        origin: None,
                        input: Some(put.source.clone()),
                        stamp: Some(put.stamp.clone()),
                    },
                );
                path.as_str()
            }
        };
        let mut parent = path;
        while let Some((next, _)) = parent.rsplit_once('/') {
            parent = next;
            if entries.get(parent).is_some_and(|e| !e.entry.directory) {
                return Err(Error::new(
                    "conflict",
                    "A file blocks a member's parent directory",
                ));
            }
            entries.entry(parent.into()).or_insert_with(|| Planned {
                entry: Entry::implied(parent),
                origin: None,
                input: None,
                stamp: None,
            });
        }
        if entries.len() > listing::MAX_ENTRIES {
            return Err(Error::new("limit", "Too many archive entries"));
        }
    }
    // A hidden member would keep the archive from being edited again.
    let mut planned: Vec<Entry> = entries.values().map(|p| p.entry.clone()).collect();
    if listing::contain_links(&mut planned) > 0 {
        return Err(Error::new(
            "unsupported",
            "Links that point outside the archive cannot be added",
        ));
    }
    // A `._name` file beside a member of that name is Finder metadata, which listings leave
    // out, and an edit can put a member beside one, as by renaming `a` to `b` next to `._b`.
    listing::split_mac_metadata(&mut planned);
    let shown: BTreeMap<String, bool> = planned
        .into_iter()
        .map(|entry| (entry.path, entry.finder))
        .collect();
    entries.retain(|path, planned| {
        let finder = shown.get(path);
        planned.entry.finder |= finder == Some(&true);
        finder.is_some()
    });
    Ok(entries.into_values().collect())
}

fn run(command: Command, password: Option<&str>) -> Result<()> {
    process::run(
        vec![command],
        &process::password_input(password)?,
        &mut std::io::sink(),
        16 * 1024 * 1024,
        Duration::from_secs(3600),
        false,
    )?;
    Ok(())
}

fn private_directory(parent: &Path) -> Result<tempfile::TempDir> {
    let dir = tempfile::Builder::new()
        .prefix(".zippity-write-")
        .tempdir_in(parent)?;
    fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700))?;
    if fs::metadata(dir.path())?.mode() & 0o077 != 0 {
        return Err(Error::new(
            "privacy",
            "This filesystem cannot provide private archive staging",
        ));
    }
    Ok(dir)
}

struct StagedDirectories(Vec<PathBuf>);

impl Drop for StagedDirectories {
    fn drop(&mut self) {
        // Restore parent access first so private staging can be removed on every exit path.
        for directory in &self.0 {
            let _ = fs::set_permissions(directory, fs::Permissions::from_mode(0o700));
        }
    }
}

fn publish_new(source: &Path, destination: &Path) -> Result<()> {
    use rustix::{fs::CWD, io::Errno};
    // Another writer took the name after the early check.
    let exists = || Error::new("exists", "Archive destination already exists");
    let flags = rustix::fs::RenameFlags::NOREPLACE;
    match rustix::fs::renameat_with(CWD, source, CWD, destination, flags) {
        Ok(()) => Ok(()),
        Err(Errno::EXIST) => Err(exists()),
        // A volume that cannot rename without replacing; see `engine::claim`.
        Err(Errno::NOTSUP) => {
            let folder = source.is_dir();
            engine::claim(destination, folder).map_err(|err| {
                if err.kind() == std::io::ErrorKind::AlreadyExists {
                    exists()
                } else {
                    err.into()
                }
            })?;
            fs::rename(source, destination)
                .inspect_err(|_| engine::release(destination, folder))?;
            Ok(())
        }
        Err(err) => Err(std::io::Error::from(err).into()),
    }
}

fn options(
    command: &mut Command,
    format: Format,
    options: &Options,
    password: Option<&str>,
) -> Result<()> {
    if ![0, 1, 3, 5, 7, 9].contains(&options.level) {
        return Err(Error::new(
            "request",
            "Compression level must be 0, 1, 3, 5, 7, or 9",
        ));
    }
    // tar, alone or compressed, and single compressed files take a level and nothing else.
    if !matches!(format, Format::Zip | Format::SevenZip | Format::Rar) {
        if password.is_some() || options.encrypt_headers || options.zip_crypto {
            return Err(Error::new(
                "request",
                "tar and single compressed files cannot be encrypted",
            ));
        }
        if options.volume_bytes.is_some()
            || options.method.is_some()
            || options.dictionary.is_some()
            || options.word_size.is_some()
            || options.solid.is_some()
        {
            return Err(Error::new(
                "request",
                "tar and single compressed files take only a compression level",
            ));
        }
        if format.single_file() && format != Format::Zstd {
            command.arg(format!("-mx={}", options.level));
        }
        return Ok(());
    }
    if options.zip_crypto && format != Format::Zip {
        return Err(Error::new("request", "ZipCrypto is only available for ZIP"));
    }
    if options.encrypt_headers && format == Format::Zip {
        return Err(Error::new(
            "request",
            "ZIP does not support encrypted filenames",
        ));
    }
    if (options.encrypt_headers || options.zip_crypto) && password.is_none() {
        return Err(Error::new(
            "request",
            "Encryption options require a password",
        ));
    }
    if let Some(size) = options.volume_bytes {
        if size < 1024 * 1024 {
            return Err(Error::new(
                "request",
                "Split volumes must be at least 1 MiB",
            ));
        }
        command.arg(format!("-v{size}b"));
    }
    if format == Format::Rar {
        let level = match options.level {
            0 => 0,
            1 => 1,
            3 => 2,
            5 => 3,
            7 => 4,
            _ => 5,
        };
        command.arg(format!("-m{level}"));
        if password.is_some() {
            command.arg(if options.encrypt_headers { "-hp" } else { "-p" });
        }
        if options.method.is_some() || options.word_size.is_some() {
            return Err(Error::new(
                "request",
                "RAR takes only a dictionary size and solid on or off",
            ));
        }
        if let Some(size) = &options.dictionary {
            command.arg(format!("-md{}", size_value(size)?));
        }
        match options.solid.as_deref() {
            None => {}
            Some("on") => {
                command.arg("-s");
            }
            Some("off") => {
                command.arg("-s-");
            }
            Some(_) => return Err(Error::new("request", "RAR solid is on or off")),
        }
    } else {
        command.arg(format!("-mx={}", options.level));
        if password.is_some() {
            command.arg("-p");
            if format == Format::Zip {
                command.arg(if options.zip_crypto {
                    "-mem=ZipCrypto"
                } else {
                    "-mem=AES256"
                });
            }
            if format == Format::SevenZip && options.encrypt_headers {
                command.arg("-mhe=on");
            }
        }
        if options.method.is_some() || options.dictionary.is_some() || options.word_size.is_some() {
            let switch = if format == Format::Zip { "-mm" } else { "-m0" };
            command.arg(format!("{switch}={}", method_value(format, options)?));
        }
        match (format, options.solid.as_deref()) {
            (_, None) => {}
            (Format::SevenZip, Some(solid @ ("on" | "off"))) => {
                command.arg(format!("-ms={solid}"));
            }
            (Format::SevenZip, Some(size)) => {
                command.arg(format!("-ms={}", size_value(size)?));
            }
            _ => return Err(Error::new("request", "ZIP has no solid blocks")),
        }
    }
    Ok(())
}

/// Whether a file added with a password is stored encrypted. 7z writes no stream, and so
/// nothing to encrypt, for an empty file.
fn encrypts(format: Format, size: u64) -> bool {
    format != Format::SevenZip || size > 0
}

/// What verification compares for a member: kind, size, encryption, and link target. Links
/// leave encryption out, since some formats encrypt a link's data and RAR keeps none.
fn shape(entry: &Entry, encrypted: bool) -> (bool, u64, bool, Option<String>) {
    let encrypted = encrypted && !entry.directory && entry.link.is_none();
    (entry.directory, entry.size, encrypted, entry.link.clone())
}

/// The file extension of an archive written in `format`.
fn extension(format: Format) -> &'static str {
    match format {
        Format::Zip => "zip",
        Format::SevenZip => "7z",
        Format::Rar => "rar",
        Format::Tar => "tar",
        Format::TarGzip => "tar.gz",
        Format::TarBzip2 => "tar.bz2",
        Format::TarXz => "tar.xz",
        Format::TarZstd => "tar.zst",
        Format::Gzip => "gz",
        Format::Bzip2 => "bz2",
        Format::Xz => "xz",
        _ => "zst",
    }
}

/// The command that compresses `input`, or without one its standard input, into `output`
/// for a compressed tar or a single compressed file. 7zz cannot write zstd, so zstd does.
fn compressor(format: Format, level: u8, output: &Path, input: Option<&Path>) -> Command {
    if matches!(format, Format::TarZstd | Format::Zstd) {
        let level = match level {
            0 | 1 => 1,
            3 => 2,
            5 => 3,
            7 => 12,
            _ => 19,
        };
        let mut command = Command::new("zstd");
        command.arg("-q").arg(format!("-{level}")).arg("-o");
        command.arg(output);
        if let Some(input) = input {
            command.arg("--").arg(input);
        }
        return command;
    }
    let mut command = base_command(format, "a");
    let kind = format.compression().expect("compressed format");
    command.arg(format!("-t{kind}")).arg(format!("-mx={level}"));
    match input {
        Some(input) => command.arg(output).arg(input),
        None => command.arg("-si").arg(output),
    };
    command
}

fn base_command(format: Format, action: &str) -> Command {
    let mut command = Command::new(if format == Format::Rar { "rar" } else { "7zz" });
    command.arg(action).env("TZ", "UTC");
    if format == Format::Rar {
        command.args(["-idq", "-y", "-cfg-"]);
    } else {
        command.args(["-bd", "-bb0", "-bso0", "-bse2", "-bsp0", "-spd", "-y"]);
    }
    command
}

/// Copies `changes` into the private folder `inputs`, with their metadata, and returns the
/// names to add. The folders get theirs at the end, since writing into one changes its time.
fn prepare_inputs<'a>(
    changes: impl IntoIterator<Item = &'a Put>,
    inputs: &Path,
) -> Result<(StagedDirectories, Vec<String>)> {
    let changes: Vec<_> = changes.into_iter().collect();
    let mut directories = StagedDirectories(Vec::new());
    let mut names = Vec::new();
    for change in &changes {
        if crate::cancelled() {
            return Err(Error::new("cancelled", "Archive operation cancelled"));
        }
        let entry = change.entry()?;
        let target = inputs.join(&change.path);
        if fs::symlink_metadata(&target).is_ok() {
            return Err(Error::new(
                "conflict",
                "Input names collide on the staging filesystem",
            ));
        }
        if entry.directory {
            fs::create_dir_all(&target)?;
            directories.0.push(target);
        } else {
            fs::create_dir_all(folder(&target))?;
            if let Some(link) = &entry.link {
                std::os::unix::fs::symlink(link, &target)?;
            } else {
                fs::copy(&change.source, &target)?;
            }
            // The copy must hold what was staged.
            change.entry()?;
            // Opening a link would reach its target, whose metadata is not the archive's
            // business.
            if entry.link.is_none() {
                engine::apply_metadata(&fs::File::open(&target)?, &entry)?;
            }
        }
        names.push(change.path.clone());
        // Finder metadata goes where Finder puts it. Only macOS has it, and a link's would
        // belong to its target.
        let attributes = if entry.link.is_none() {
            finder::attributes(&change.source)
        } else {
            Vec::new()
        };
        if !attributes.is_empty() {
            let companion = listing::companion(&change.path, listing::Style::Mirrored);
            let output = inputs.join(&companion);
            // An input with that name, as from a copied archive, wins.
            if fs::symlink_metadata(&output).is_err() {
                fs::create_dir_all(folder(&output))?;
                finder::pack(&attributes, &output)?;
                names.push(companion);
            }
        }
    }
    for change in changes.into_iter().rev() {
        let entry = change.entry()?;
        if entry.directory {
            engine::apply_metadata(&fs::File::open(inputs.join(&entry.path))?, &entry)?;
        }
    }
    Ok((directories, names))
}

fn add_staged(
    archive: &Path,
    format: Format,
    inputs: &Path,
    names: &[String],
    settings: &Options,
    password: Option<&str>,
) -> Result<()> {
    // zstd takes its one input by its full path: it would read a file named `-` as its
    // standard input.
    if format == Format::Zstd {
        let input = inputs.join(&names[0]);
        return run(
            compressor(format, settings.level, archive, Some(&input)),
            password,
        );
    }
    let list = tempfile::NamedTempFile::new_in(inputs.parent().expect("staging parent"))?;
    // 7zz and rar trim each line of a list and drop one pair of quotes around it, so every
    // name goes in quotes and keeps its own leading and trailing spaces and quotes.
    let lines: String = names.iter().map(|name| format!("\"{name}\"\n")).collect();
    fs::write(list.path(), lines)?;
    let mut command = base_command(format, "a");
    options(&mut command, format, settings, password)?;
    // Staged links are stored as links.
    command.arg(if format == Format::Rar { "-ol" } else { "-snl" });
    if format != Format::Rar {
        command.arg(match format {
            Format::Zip => "-tzip",
            Format::SevenZip => "-t7z",
            Format::Gzip => "-tgzip",
            Format::Bzip2 => "-tbzip2",
            Format::Xz => "-txz",
            _ => "-ttar",
        });
        command.arg("-scsUTF-8");
    }
    command.current_dir(inputs);
    let listed = format!("@{}", list.path().display());
    if format.compressed_tar() {
        // The tar goes to its compressor as a stream, so it never takes space of its own.
        command.args(["-an", "-so"]).arg(listed);
        let pipeline = vec![command, compressor(format, settings.level, archive, None)];
        let (limit, hour) = (16 * 1024 * 1024, Duration::from_secs(3600));
        process::run(pipeline, "", &mut std::io::sink(), limit, hour, false)?;
        return Ok(());
    }
    command.arg(archive).arg(listed);
    run(command, password)
}

/// Whether `path` is a `._name` file beside a `name`. On exFAT and FAT volumes macOS keeps
/// the attributes of a file, which every file it writes has, in such a file.
fn attribute_file(path: &Path) -> bool {
    let name = path.file_name().and_then(|name| name.to_str());
    name.and_then(|name| name.strip_prefix("._"))
        .filter(|name| !name.is_empty())
        .is_some_and(|name| fs::symlink_metadata(path.with_file_name(name)).is_ok())
}

/// A private folder for staged inputs, and the `inputs` folder made in it. It sits under
/// `beside`, unless macOS keeps each file's attributes there in a `._name` file beside the
/// file, as on exFAT and FAT volumes. An archiver that is given a folder would add those
/// files, and among the copies for Save As they could not be told from the `._name` members
/// an archive holds, and could take their place. Inputs then go to the temporary folder.
fn input_staging(beside: &Path) -> Result<(tempfile::TempDir, PathBuf)> {
    let temporary = std::env::temp_dir();
    for parent in [beside, temporary.as_path()] {
        let staging = private_directory(parent)?;
        let probe = staging.path().join("probe");
        fs::write(&probe, "probe")?;
        // On macOS an attribute of its own shows where the volume keeps them, whether or not
        // macOS adds one. A volume that takes none has no such files. Elsewhere only a file
        // server could keep attributes in files, and setting one would make it write such a file.
        if cfg!(target_os = "macos") {
            let flags = rustix::fs::XattrFlags::empty();
            let _ = rustix::fs::setxattr(&probe, "user.zippity.probe", b"1", flags);
        }
        let shadowed = match fs::symlink_metadata(staging.path().join("._probe")) {
            Ok(_) => true,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => false,
            Err(err) => return Err(err.into()),
        };
        if !shadowed {
            fs::remove_file(&probe)?;
            let inputs = staging.path().join("inputs");
            fs::create_dir(&inputs)?;
            return Ok((staging, inputs));
        }
    }
    Err(Error::new(
        "unsupported",
        "This volume and the temporary folder both keep file attributes in separate files, so nothing can be staged",
    ))
}

fn store_implicit_directories(
    index: &engine::Index,
    archive: &Path,
    temporary: &Path,
    settings: &Options,
    password: Option<&str>,
) -> Result<()> {
    if !index.entries.iter().any(|e| e.implicit_directory) {
        return Ok(());
    }
    let (_staging, inputs) = input_staging(temporary)?;
    let mut names = Vec::new();
    for entry in index.entries.iter().filter(|e| e.implicit_directory) {
        fs::create_dir_all(inputs.join(&entry.path))?;
        names.push(entry.path.clone());
    }
    add_staged(
        archive,
        index.source.format,
        &inputs,
        &names,
        settings,
        password,
    )
}

/// Checks a new archive's format, settings, and destination before anything is staged,
/// and returns the destination's folder.
fn preflight(
    destination: &Path,
    format: Format,
    settings: &Options,
    password: Option<&str>,
) -> Result<PathBuf> {
    let writable = matches!(
        format,
        Format::Zip | Format::SevenZip | Format::Rar | Format::Tar
    ) || matches!(format.compression(), Some("gzip" | "bzip2" | "xz" | "zstd"));
    if !writable {
        return Err(Error::new(
            "unsupported",
            "Creation supports ZIP, 7z, RAR, tar, and gz, bz2, xz, or zst compression",
        ));
    }
    process::password_input(password)?;
    // options() validates as it builds; this command is discarded.
    options(&mut Command::new("7zz"), format, settings, password)?;
    if format.compression() == Some("zstd") && !available("zstd") {
        return Err(Error::new(
            "dependency",
            "zstd is required to write zst files",
        ));
    }
    if fs::symlink_metadata(destination).is_ok() {
        return Err(Error::new("exists", "Archive destination already exists"));
    }
    Ok(folder(destination).canonicalize()?)
}

pub fn create(
    sources: &[PathBuf],
    destination: &Path,
    format: Format,
    settings: &Options,
    password: Option<&str>,
    staged: Option<&Path>,
) -> Result<PathBuf> {
    let parent = preflight(destination, format, settings, password)?;
    for input in sources {
        // A link is stored as a link, so it is no input folder.
        if fs::symlink_metadata(input)?.file_type().is_symlink() {
            continue;
        }
        let input = input.canonicalize()?;
        if input.is_dir() && parent.starts_with(&input) {
            return Err(Error::new(
                "conflict",
                "Archive output cannot be inside an input directory",
            ));
        }
    }
    let changes = stage(sources, "", staged.is_none())?;
    if changes.is_empty() {
        return Err(Error::new("request", "Select at least one archive input"));
    }
    if format.single_file() {
        let alone = matches!(changes.as_slice(), [only]
            if fs::symlink_metadata(&only.source).is_ok_and(|meta| meta.is_file()));
        if !alone {
            return Err(Error::new(
                "request",
                "A gz, bz2, xz, or zst file holds one file; choose a tar format for more",
            ));
        }
    }
    if let Some(size) = settings.volume_bytes {
        let total: u128 = changes
            .iter()
            // A link is stored as itself, not as its target.
            .map(|change| {
                fs::symlink_metadata(&change.source)
                    .map(|meta| u128::from(meta.len()) + 8192)
                    .unwrap_or(u128::MAX)
            })
            .sum();
        if total / u128::from(size.max(1)) > 9000 {
            return Err(Error::new(
                "limit",
                "The requested volume size would produce too many parts",
            ));
        }
    }
    let temporary = private_directory(&parent)?;
    let (_staging, _directories, inputs, mut names);
    if let Some(copies) = staged {
        // Save As already has private, verified copies, including Finder companions.
        inputs = copies.to_owned();
        names = changes.iter().map(|change| change.path.clone()).collect();
    } else {
        (_staging, inputs) = input_staging(temporary.path())?;
        (_directories, names) = prepare_inputs(&changes, &inputs)?;
    }
    // A single compressed file has no room for the Finder metadata of its one member.
    if format.single_file() {
        names.truncate(1);
    }
    let output = temporary.path().join("output");
    fs::create_dir(&output)?;
    let extension = extension(format);
    let mut filename = format!("archive.{extension}");
    // Volumes take their directory's name, so backup.7z.parts holds backup.7z.001.
    if settings.volume_bytes.is_some()
        && let Some(name) = destination.file_name().and_then(|name| name.to_str())
    {
        let name = name.strip_suffix(".parts").unwrap_or(name);
        filename = if name.ends_with(&format!(".{extension}")) {
            name.to_owned()
        } else {
            format!("{name}.{extension}")
        };
    }
    let archive = output.join(filename);
    add_staged(&archive, format, &inputs, &names, settings, password)?;
    let first = if settings.volume_bytes.is_some() {
        let mut paths: Vec<_> = fs::read_dir(&output)?
            .map(|e| e.map(|e| e.path()))
            .collect::<std::io::Result<_>>()?;
        paths.retain(|path| !attribute_file(path));
        paths.sort();
        paths
            .into_iter()
            .next()
            .ok_or_else(|| Error::new("archive", "No archive volumes were produced"))?
    } else {
        archive.clone()
    };
    let index = engine::list(&first, password)?;
    engine::verify(&first, &index.source.revision, password)?;
    let mut inputs = changes.iter().map(Put::entry).collect::<Result<Vec<_>>>()?;
    // A single compressed file lists its member under a name of its own, so the size
    // decides. gzip stores it in 32 bits. bzip2 and zstd listings give none, so their
    // decompressed bytes are counted. A compressed file that holds a tar lists the tar's
    // members instead.
    let same = if format.single_file() {
        let size = inputs[0].size;
        let bits = if format == Format::Gzip {
            u64::from(u32::MAX)
        } else {
            u64::MAX
        };
        index.source.format.compressed_tar()
            || match index.entries.as_slice() {
                [entry] if entry.directory => false,
                [entry] if entry.unknown_size => {
                    let count = engine::run(
                        &index.source,
                        &[""],
                        None,
                        &mut std::io::sink(),
                        size,
                        false,
                    );
                    count.is_ok_and(|count| count == size)
                }
                [entry] => entry.size == size & bits,
                _ => false,
            }
    } else {
        // A link that leaves the selection is stored, and listed as hidden like any such link.
        let hidden = listing::contain_links(&mut inputs);
        // Finder metadata among the inputs, as Save As stages it, is left out of listings too.
        listing::split_mac_metadata(&mut inputs);
        let expected: BTreeMap<_, _> = inputs
            .iter()
            .map(|entry| {
                let encrypted = password.is_some() && encrypts(format, entry.size);
                (entry.path.clone(), shape(entry, encrypted))
            })
            .collect();
        let actual: BTreeMap<_, _> = index
            .entries
            .iter()
            .map(|entry| (entry.path.clone(), shape(entry, entry.encrypted)))
            .collect();
        actual == expected && index.hidden == hidden
    };
    if !same {
        return Err(Error::new(
            "archive",
            "Created archive does not match the selected inputs",
        ));
    }
    for volume in &index.source.volumes {
        fs::File::open(&volume.path)?.sync_all()?;
    }
    for change in &changes {
        change.entry()?;
    }
    if crate::cancelled() {
        return Err(Error::new("cancelled", "Archive creation cancelled"));
    }
    if settings.volume_bytes.is_some() {
        let first_name = first.file_name().expect("volume name");
        publish_new(&output, destination)?;
        Ok(destination.join(first_name))
    } else {
        fs::File::open(&archive)?.sync_all()?;
        publish_new(&archive, destination)?;
        Ok(destination.to_owned())
    }
}

/// Writes every member of `archive` into a new archive at `destination`, as `create` does
/// for local inputs. Members are first copied out, verified and with their metadata, into
/// private staging, so the new format, compression, and password apply to all of them.
pub fn convert(
    archive: &Path,
    revision: &str,
    password: Option<&str>,
    destination: &Path,
    format: Format,
    settings: &Options,
    new_password: Option<&str>,
) -> Result<PathBuf> {
    let parent = preflight(destination, format, settings, new_password)?;
    let index = engine::list(archive, password)?;
    index.source.expect(revision)?;
    // The copy would lack the members the listing hides.
    if index.hidden > 0 {
        return Err(Error::new(
            "unsupported",
            "Archives with hidden members, such as links, cannot be saved as a new archive",
        ));
    }
    if index.entries.is_empty() {
        return Err(Error::new("empty", "The archive has no members to save"));
    }
    let (_staging, copies) = input_staging(&parent)?;
    // Dropped before `staging`, so read-only folders cannot keep it from being removed.
    let mut staged = StagedDirectories(Vec::new());
    let (mut files, mut directories) = (Vec::new(), Vec::new());
    for entry in &index.entries {
        let target = engine::Target {
            member: entry.path.clone(),
            destination: copies.join(&entry.path),
        };
        if entry.directory {
            fs::create_dir_all(&target.destination)?;
            staged.0.push(target.destination.clone());
            directories.push(target);
        } else {
            fs::create_dir_all(target.destination.parent().expect("staged member parent"))?;
            files.push(target);
        }
    }
    // Finder metadata is copied as it is stored, and stays out of listings again.
    for entry in index.metadata.iter().filter(|entry| !entry.directory) {
        let destination = copies.join(&entry.path);
        fs::create_dir_all(destination.parent().expect("staged member parent"))?;
        files.push(engine::Target {
            member: entry.path.clone(),
            destination,
        });
    }
    let flags = engine::Flags {
        overwrite: false,
        preserve_metadata: true,
        keep_damaged: false,
        finder: false,
    };
    index.source.unchanged()?;
    let report = engine::copy_many(
        &index,
        revision,
        password,
        &files,
        &directories,
        flags,
        Some(copies.as_path()),
    )?;
    if !report.skipped.is_empty() {
        return Err(Error::new(
            "unsupported",
            "Cannot save a copy that would omit symbolic links",
        ));
    }
    if !report.undecodable.is_empty() {
        return Err(crate::error::undecodable(report.undecodable));
    }
    if !report.damaged.is_empty() || !report.lost.is_empty() {
        return Err(Error::new(
            "damaged",
            "Archive members failed decoding or verification",
        ));
    }
    // The copies are read again below, so members stored without owner read access, as with
    // mode 000, get it here and in the new archive.
    // Permissions on a link would apply to its target.
    let copied = index
        .entries
        .iter()
        .chain(index.metadata.iter().filter(|e| !e.directory));
    for entry in copied.filter(|entry| entry.link.is_none()) {
        let needed = if entry.directory { 0o500 } else { 0o400 };
        if let Some(mode) = entry.mode.filter(|mode| mode & needed != needed) {
            let path = copies.join(&entry.path);
            fs::set_permissions(path, fs::Permissions::from_mode(mode & 0o777 | needed))?;
        }
    }
    let sources = fs::read_dir(&copies)?
        .map(|entry| entry.map(|entry| entry.path()))
        .collect::<std::io::Result<Vec<_>>>()?;
    create(
        &sources,
        destination,
        format,
        settings,
        new_password,
        Some(&copies),
    )
}

/// Splits consecutive renames into passes. The backends apply all the renames of one command
/// at once, each to the names from before it, so a chain such as `b` to `c` then `a` to `b`
/// takes one pass. A rename of something that an earlier one moved needs a pass of its own,
/// unless it only moves the same member on. Each pass has to fit in one command, so its names,
/// with those of their Finder metadata, stay below `room` bytes; no room keeps every rename
/// on its own.
fn rename_passes<'a>(
    renames: impl Iterator<Item = (&'a str, &'a str)>,
    room: usize,
) -> Vec<Vec<(&'a str, &'a str)>> {
    /// Whether `paths` holds `path`, a folder above it, or a member below it.
    fn overlaps(paths: &BTreeSet<&str>, path: &str) -> bool {
        let below = format!("{path}/");
        let mut above = std::iter::successors(Some(path), |path| {
            path.rsplit_once('/').map(|(folder, _)| folder)
        });
        above.any(|path| paths.contains(path))
            || paths
                .range(below.as_str()..)
                .next()
                .is_some_and(|next| next.starts_with(&below))
    }
    let folder = |path: &'a str| path.rsplit_once('/').map(|(folder, _)| folder);
    let mut passes: Vec<Vec<(&str, &str)>> = Vec::new();
    let (mut from_all, mut to_all, mut bytes) = (BTreeSet::new(), BTreeSet::new(), 0);
    let mut placed: BTreeMap<&str, usize> = BTreeMap::new();
    for (from, to) in renames.filter(|(from, to)| from != to) {
        // A member's metadata takes up to three more names.
        bytes += 4 * (from.len() + to.len() + 40);
        let mut new = passes.is_empty() || bytes > room;
        if let Some(pass) = passes.last_mut()
            && !new
            && let Some(&at) = placed.get(from)
            // A folder that only the skipped name implies would be missing from the result.
            && folder(from) == folder(pass[at].0)
        {
            to_all.remove(from);
            if !overlaps(&to_all, to) {
                pass[at].1 = to;
                placed.remove(from);
                placed.insert(to, at);
                to_all.insert(to);
                continue;
            }
            to_all.insert(from);
        }
        new |= overlaps(&from_all, from) || overlaps(&to_all, from) || overlaps(&to_all, to);
        if new {
            passes.push(Vec::new());
            (from_all, to_all, placed) = Default::default();
            bytes = 4 * (from.len() + to.len() + 40);
        }
        let pass = passes.last_mut().expect("a pass");
        placed.insert(to, pass.len());
        pass.push((from, to));
        from_all.insert(from);
        to_all.insert(to);
    }
    // A member that came back to its own name needs no rename.
    for pass in &mut passes {
        pass.retain(|(from, to)| from != to);
    }
    passes
}

/// The stored Finder metadata entries in `index`, each with the member it describes. Folders
/// that only paths imply are left out, since a backend can neither rename nor delete them by
/// name.
fn descriptions(index: &engine::Index) -> Vec<(String, listing::Style, &Entry)> {
    index
        .metadata
        .iter()
        .filter(|entry| !entry.implicit_directory)
        .filter_map(|entry| {
            let (member, style) = listing::described(&entry.path, entry.directory)?;
            Some((member, style, entry))
        })
        .collect()
}

/// rar reads `*`, `?`, and brackets in names as wildcards, which could reach other members.
/// 7zz runs with `-spd`, which keeps names literal.
fn rar_literal<'a>(format: Format, mut names: impl Iterator<Item = &'a str>) -> Result<()> {
    if format == Format::Rar && names.any(|name| name.contains(['*', '?', '[', ']'])) {
        return Err(Error::new(
            "unsupported",
            "RAR edits with wildcard-like names are unsupported",
        ));
    }
    Ok(())
}

/// Gives each member that `working` stores under the first name of a pair the second.
fn rename(
    working: &Path,
    format: Format,
    pairs: &[(String, String)],
    password: Option<&str>,
) -> Result<()> {
    let names = pairs
        .iter()
        .flat_map(|(old, new)| [old.as_str(), new.as_str()]);
    rar_literal(format, names)?;
    let lengths = pairs.iter().map(|(old, new)| old.len() + new.len());
    for range in process::argument_groups(lengths) {
        let mut command = base_command(format, "rn");
        command.arg("--").arg(working);
        for (old, new) in &pairs[range] {
            command
                .arg(crate::names::argument(old))
                .arg(crate::names::argument(new));
        }
        run(command, password)?;
    }
    Ok(())
}

/// The members among `names` that are stored with a leading `./`, as tar often writes
/// them, each with its plain name. 7zz finds such a member to rename it or to extract it,
/// but neither to delete it nor to replace it.
fn dotted<'a>(names: impl Iterator<Item = &'a str>) -> Vec<(String, String)> {
    names
        .filter(|name| name.starts_with("./"))
        .map(|name| (name.to_owned(), name.trim_start_matches("./").to_owned()))
        .collect()
}

/// Deletes the members that `working` stores as `names`.
fn delete(working: &Path, format: Format, names: &[&str], password: Option<&str>) -> Result<()> {
    rar_literal(format, names.iter().copied())?;
    rename(working, format, &dotted(names.iter().copied()), password)?;
    let names: Vec<&str> = names
        .iter()
        .map(|name| name.trim_start_matches("./"))
        .collect();
    for range in process::argument_groups(names.iter().map(|name| name.len())) {
        let names = &names[range];
        let mut command = base_command(format, "d");
        if format == Format::Rar {
            command.arg("--").arg(working).args(names);
        } else {
            let named = |name: &&str| crate::names::argument(&format!("-i!{name}"));
            command.args(names.iter().map(named)).arg("--").arg(working);
        }
        run(command, password)?;
    }
    Ok(())
}

pub fn apply(
    archive: &Path,
    revision: &str,
    password: Option<&str>,
    changes: &[Change],
) -> Result<engine::Index> {
    let lock_source = crate::source::Source::open(archive)?;
    let lock = fs::File::open(&lock_source.archive)?;
    rustix::fs::flock(&lock, rustix::fs::FlockOperation::NonBlockingLockExclusive)
        .map_err(|_| Error::new("busy", "Another archive edit is in progress"))?;
    let index = engine::list(archive, password)?;
    index.source.expect(revision)?;
    // A compressed tar is edited as the tar it holds and compressed again at the end.
    let packed = index.source.format.compressed_tar();
    let format = if packed {
        Format::Tar
    } else {
        index.source.format
    };
    let editable = matches!(
        format,
        Format::Zip | Format::SevenZip | Format::Rar | Format::Tar
    ) && (!packed
        || matches!(
            index.source.format.compression(),
            Some("gzip" | "bzip2" | "xz" | "zstd")
        ));
    if index.source.volumes.len() != 1 || !editable {
        return Err(Error::new(
            "unsupported",
            "Only single-volume ZIP, 7z, RAR, and tar archives can be edited",
        ));
    }
    // A save would carry members the plan cannot see.
    if index.hidden > 0 {
        return Err(Error::new(
            "unsupported",
            "Archives with hidden members, such as links, cannot be edited",
        ));
    }
    if changes.is_empty() {
        return Ok(index);
    }
    let expected = plan(&index, changes)?;
    // A listing that succeeded without a password already proves the headers are plain.
    let encrypted_headers = password.is_some()
        && match engine::list(&index.source.archive, None) {
            Ok(_) => false,
            Err(err) if err.kind == "password" => true,
            Err(err) => return Err(err),
        };
    let names = changes.iter().flat_map(|change| match change {
        Change::Delete { path } | Change::Put(Put { path, .. }) => vec![path.as_str()],
        Change::Rename { from, to } => vec![from.as_str(), to.as_str()],
    });
    rar_literal(format, names)?;
    engine::verify(&index.source.archive, revision, password)?;
    let parent = index
        .source
        .archive
        .parent()
        .expect("absolute archive parent");
    let temporary = private_directory(parent)?;
    let working = temporary
        .path()
        .join(format!("archive.{}", extension(format)));
    if packed {
        // Nothing else bounds the tar, so it may not outgrow the free space beside it.
        let space = rustix::fs::statvfs(temporary.path()).map_err(std::io::Error::from)?;
        let unpacker = index
            .source
            .format
            .decompressor(&index.source.archive, false)
            .expect("compressed tar");
        process::run(
            vec![unpacker],
            "",
            &mut fs::File::create(&working)?,
            space.f_bavail.saturating_mul(space.f_frsize),
            Duration::from_secs(3600),
            false,
        )?;
    } else {
        fs::copy(&index.source.archive, &working)?;
    }
    let encrypted = encrypted_headers || index.entries.iter().any(|e| e.encrypted);
    if encrypted && password.is_none() {
        return Err(Error::new(
            "password",
            "Saving this archive requires its password",
        ));
    }
    let settings = Options {
        level: 5,
        encrypt_headers: encrypted_headers,
        ..Options::default()
    };
    let write_password = if encrypted { password } else { None };
    let mut finder_seen = !index.metadata.is_empty();
    let respelled = index
        .entries
        .iter()
        .any(|entry| entry.original_path != entry.path);
    let settle = || -> Result<engine::Index> {
        let current = engine::list(&working, password)?;
        store_implicit_directories(
            &current,
            &working,
            temporary.path(),
            &settings,
            write_password,
        )?;
        Ok(current)
    };
    fn original<'a>(current: &'a engine::Index, path: &str) -> Result<&'a str> {
        listing::find(&current.entries, path)
            .map(|entry| entry.original_path.as_str())
            .ok_or_else(|| Error::new("missing", "Edited archive member is missing"))
    }
    // Consecutive changes of one kind share a backend pass.
    for batch in changes.chunk_by(|a, b| std::mem::discriminant(a) == std::mem::discriminant(b)) {
        if let Change::Put(_) = batch[0] {
            let inputs: BTreeMap<_, _> = batch
                .iter()
                .map(|change| {
                    let Change::Put(put) = change else {
                        unreachable!()
                    };
                    (put.path.as_str(), put)
                })
                .collect();
            if finder_seen || respelled {
                let current = engine::list(&working, password)?;
                // A replaced member's Finder metadata goes with its old data.
                let styles = [listing::Style::Mirrored, listing::Style::Beside];
                let stale: Vec<&str> = inputs
                    .keys()
                    // `__MACOSX/a` with its `__MACOSX/._a` would name the metadata of `a`.
                    .filter(|path| !path.starts_with("__MACOSX/"))
                    .flat_map(|path| styles.map(|style| listing::companion(path, style)))
                    .filter_map(|path| listing::find(&current.metadata, &path))
                    .filter(|entry| !entry.directory)
                    .map(|entry| entry.original_path.as_str())
                    .collect();
                delete(&working, format, &stale, password)?;
                // 7zz would add a member beside one stored under another spelling of its
                // name: with a leading `./`, or in the bytes of an older encoding. Such a
                // file goes first, and such a folder first gets its plain name, which works
                // for the `./` alone.
                let (folders, files): (Vec<&Entry>, Vec<&Entry>) = inputs
                    .keys()
                    .filter_map(|path| listing::find(&current.entries, path))
                    .filter(|entry| entry.original_path != entry.path)
                    .partition(|entry| entry.directory);
                let files: Vec<&str> = files
                    .iter()
                    .map(|entry| entry.original_path.as_str())
                    .collect();
                delete(&working, format, &files, password)?;
                let folders = folders.iter().map(|entry| entry.original_path.as_str());
                rename(&working, format, &dotted(folders), password)?;
            }
            let (_staging, staged) = input_staging(temporary.path())?;
            let (_directories, names) = prepare_inputs(inputs.into_values(), &staged)?;
            finder_seen |= names.iter().any(|name| name.starts_with("__MACOSX/"));
            add_staged(&working, format, &staged, &names, &settings, write_password)?;
            for change in batch {
                if let Change::Put(put) = change {
                    put.entry()?;
                }
            }
            continue;
        }
        if let Change::Rename { .. } = batch[0] {
            let renames = || {
                batch.iter().map(|change| match change {
                    Change::Rename { from, to } => (from.as_str(), to.as_str()),
                    _ => unreachable!(),
                })
            };
            // A folder can bring the metadata of everything inside it, which may take more
            // than one command. Then the renames go one by one.
            let current = engine::list(&working, password)?;
            let longest = renames().map(|(_, to)| to.len()).max().unwrap_or(0);
            let metadata: usize = current
                .metadata
                .iter()
                .map(|entry| 2 * entry.original_path.len() + longest + 40)
                .sum();
            let folders = renames().any(|(from, _)| {
                listing::find(&current.entries, from).is_none_or(|entry| entry.directory)
            });
            let room = if folders && metadata > 64 * 1024 {
                0
            } else {
                192 * 1024
            };
            for moves in rename_passes(renames(), room) {
                let current = settle()?;
                let described = descriptions(&current);
                let mut pairs = Vec::new();
                for (from, to) in moves {
                    pairs.push((original(&current, from)?.to_owned(), to.to_owned()));
                    // Finder metadata moves with its member. Entries inside a folder that
                    // moves, such as `._name` files beside the members of a renamed folder,
                    // move with it.
                    let moving: Vec<_> = described
                        .iter()
                        .filter(|(member, _, entry)| {
                            under(member, from) && !under(&entry.path, from)
                        })
                        .collect();
                    let folders: BTreeSet<&str> = moving
                        .iter()
                        .filter(|(_, _, entry)| entry.directory)
                        .map(|(_, _, entry)| entry.path.as_str())
                        .collect();
                    for (member, style, entry) in moving {
                        let mut above = std::iter::successors(
                            entry.path.rsplit_once('/').map(|(folder, _)| folder),
                            |path| path.rsplit_once('/').map(|(folder, _)| folder),
                        );
                        if above.any(|folder| folders.contains(folder)) {
                            continue;
                        }
                        let moved = format!("{to}{}", &member[from.len()..]);
                        let companion = listing::companion(&moved, *style);
                        pairs.push((entry.original_path.clone(), companion));
                    }
                }
                rename(&working, format, &pairs, password)?;
            }
            continue;
        }
        let current = settle()?;
        let described = descriptions(&current);
        let mut names = Vec::new();
        for change in batch {
            let Change::Delete { path } = change else {
                unreachable!()
            };
            names.push(original(&current, path)?);
            // A member's Finder metadata, and that of the members inside it, goes with it.
            names.extend(
                described
                    .iter()
                    .filter(|(member, _, _)| under(member, path))
                    .map(|(_, _, entry)| entry.original_path.as_str()),
            );
        }
        delete(&working, format, &names, password)?;
    }
    let working = if packed {
        let level = settings.level;
        let name = format!("archive.{}", extension(index.source.format));
        let compressed = temporary.path().join(name);
        let command = compressor(index.source.format, level, &compressed, Some(&working));
        run(command, None)?;
        compressed
    } else {
        working
    };
    let checked = engine::list(&working, password)?;
    engine::verify(&working, &checked.source.revision, password)?;
    let actual: BTreeMap<_, _> = checked
        .entries
        .iter()
        .map(|e| (e.path.clone(), shape(e, e.encrypted)))
        .collect();
    let expected: BTreeMap<_, _> = expected
        .iter()
        .map(|e| {
            let added =
                e.input.is_some() && encrypted && encrypts(index.source.format, e.entry.size);
            (
                e.entry.path.clone(),
                shape(&e.entry, e.entry.encrypted || added),
            )
        })
        .collect();
    if actual != expected || checked.hidden > 0 {
        return Err(Error::new(
            "archive",
            "Saved archive does not match the pending changes",
        ));
    }
    if encrypted_headers && engine::list(&working, None).is_ok() {
        return Err(Error::new(
            "archive",
            "Refusing to remove archive header encryption",
        ));
    }
    let mode = fs::metadata(&index.source.archive)?.mode() & 0o777;
    fs::set_permissions(&working, fs::Permissions::from_mode(mode))?;
    let saved = fs::File::open(&working)?;
    finder::keep(&index.source.archive, &saved);
    saved.sync_all()?;
    index.source.unchanged()?;
    crate::commit()?;
    fs::rename(&working, &index.source.archive)?;
    engine::list(&index.source.archive, password)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn deletes_and_renames_reach_only_their_subtree() {
        let entry = |path: &str| Entry {
            path: path.into(),
            original_path: path.into(),
            directory: path == "a",
            ..Entry::default()
        };
        let index = engine::Index {
            source: crate::source::Source {
                archive: PathBuf::new(),
                revision: String::new(),
                volumes: Vec::new(),
                format: Format::Zip,
                multipart: false,
            },
            entries: ["a", "a-b", "a.b", "a/b", "a0"].map(entry).into(),
            metadata: Vec::new(),
            hidden: 0,
            preview_limit: 0,
        };
        let paths = |change| {
            plan(&index, &[change])
                .unwrap()
                .into_iter()
                .map(|planned| planned.entry.path)
                .collect::<Vec<_>>()
        };
        let delete = Change::Delete { path: "a".into() };
        assert_eq!(paths(delete), ["a-b", "a.b", "a0"]);
        let rename = Change::Rename {
            from: "a".into(),
            to: "c".into(),
        };
        assert_eq!(paths(rename), ["a-b", "a.b", "a0", "c", "c/b"]);
    }

    #[test]
    fn renames_share_a_pass_unless_one_builds_on_another() {
        let passes = |renames: &[(&'static str, &'static str)]| -> Vec<Vec<_>> {
            rename_passes(renames.iter().copied(), 192 * 1024)
        };
        // A chain and unrelated names take one pass, and so does a swap through a free name.
        let chain = [
            ("3", "4"),
            ("2", "3"),
            ("1", "2"),
            ("d/x", "e/x"),
            ("5", "5"),
        ];
        assert_eq!(passes(&chain), [chain[..4].to_vec()]);
        let swap = [("a", "t"), ("b", "a"), ("t", "b")];
        assert_eq!(passes(&swap), [[("a", "b"), ("b", "a")]]);
        assert_eq!(
            rename_passes(swap.into_iter(), 0),
            swap.map(|one| vec![one])
        );
        assert_eq!(
            passes(&[("a", "t"), ("t", "a"), ("b", "c")]),
            [[("b", "c")]]
        );
        // The folder that a skipped name implies would be lost, so that takes two.
        let through = [("a", "new/t"), ("new/t", "b")];
        assert_eq!(passes(&through), [[through[0]], [through[1]]]);
        // So does a rename inside or above something already moved.
        for (first, second) in [
            (("a", "b"), ("b/x", "c")),
            (("x", "a/x"), ("a", "b")),
            (("a/x", "b"), ("a", "c")),
            (("a", "b"), ("c", "b/c")),
        ] {
            assert_eq!(passes(&[first, second]), [[first], [second]]);
        }
        let names: Vec<_> = (0..9000).map(|i| format!("folder/{i:05}")).collect();
        let long = rename_passes(names.windows(2).rev().map(|w| (&*w[0], &*w[1])), 192 * 1024);
        assert_eq!(long.iter().map(Vec::len).sum::<usize>(), 8999);
        assert!(long.len() < 15, "{}", long.len());
    }

    #[test]
    fn rar_names_stay_literal() {
        let names = ["__MACOSX/dir/._a*b.txt", "dir/._[x]"];
        for name in names {
            assert!(rar_literal(Format::Rar, [name].into_iter()).is_err());
            assert!(rar_literal(Format::Zip, [name].into_iter()).is_ok());
        }
        assert!(rar_literal(Format::Rar, ["__MACOSX/dir/._a.txt"].into_iter()).is_ok());
    }

    #[test]
    fn folders_leave_out_finder_metadata() {
        let root = tempfile::tempdir().unwrap();
        let folder = root.path().join("folder");
        for directory in ["sub", "._assets"] {
            fs::create_dir_all(folder.join(directory)).unwrap();
        }
        for name in [
            "kept.txt",
            ".DS_Store",
            "._kept.txt",
            "sub/._x",
            "sub/.hidden",
            "._assets/kept.txt",
        ] {
            fs::write(folder.join(name), "x").unwrap();
        }
        fs::write(root.path().join(".DS_Store"), "x").unwrap();
        let sources = [folder, root.path().join(".DS_Store")];
        let mut paths: Vec<_> = stage(&sources, "", true)
            .unwrap()
            .into_iter()
            .map(|change| change.path)
            .collect();
        paths.sort();
        let kept = [
            ".DS_Store",
            "folder",
            "folder/._assets",
            "folder/._assets/kept.txt",
            "folder/kept.txt",
            "folder/sub",
            "folder/sub/.hidden",
        ];
        assert_eq!(paths, kept);
    }
}
