use crate::{
    engine,
    error::{Error, Result},
    listing::Entry,
    source::{Source, folder},
    write::Put,
};
use std::{
    fs,
    io::{Read, Seek, SeekFrom, Write},
    path::Path,
};

/// An added file's entry. A folder has no bytes to read, and opening a link would reach the
/// file it leads to, which is no part of the archive.
fn file_entry(change: &Put) -> Result<Entry> {
    let entry = change.entry()?;
    if entry.link.is_some() {
        return Err(Error::new(
            "unsupported",
            "An added link has no contents to copy; save the archive first",
        ));
    }
    if entry.directory {
        return Err(Error::new("request", "Cannot read a directory as a file"));
    }
    Ok(entry)
}

pub fn read(change: &Put, offset: u64, length: usize) -> Result<Vec<u8>> {
    if length > 1024 * 1024 {
        return Err(Error::new("limit", "Read requests are limited to 1 MiB"));
    }
    file_entry(change)?;
    let mut file = fs::File::open(&change.source)?;
    file.seek(SeekFrom::Start(offset))?;
    let mut output = Vec::new();
    file.take(length as u64).read_to_end(&mut output)?;
    file_entry(change)?;
    Ok(output)
}

pub fn copy(
    archive: &Path,
    revision: &str,
    change: &Put,
    destination: &Path,
    overwrite: bool,
    preserve_metadata: bool,
) -> Result<u64> {
    let source = Source::open(archive)?;
    source.expect(revision)?;
    source.check_destination(destination)?;
    file_entry(change)?;
    let before = engine::destination_stamp(destination, false)?;
    if before.is_some() && !overwrite {
        return Err(Error::new("exists", "Destination exists"));
    }
    let mut temporary = tempfile::Builder::new()
        .prefix(".zippity-")
        .tempfile_in(folder(destination))?;
    let mut reader = fs::File::open(&change.source)?;
    let mut buffer = vec![0; 1024 * 1024];
    let mut size = 0;
    loop {
        if crate::cancelled() {
            return Err(Error::new("cancelled", "Copy cancelled"));
        }
        let count = reader.read(&mut buffer)?;
        if count == 0 {
            break;
        }
        temporary.write_all(&buffer[..count])?;
        size += count as u64;
        writeln!(std::io::stdout().lock(), "{{\"bytes\":{count}}}")?;
    }
    let entry = file_entry(change)?;
    engine::finish(
        temporary.as_file(),
        before.as_ref(),
        &entry,
        preserve_metadata,
    )?;
    source.unchanged()?;
    source.check_destination(destination)?;
    if engine::destination_stamp(destination, false)? != before {
        return Err(Error::new("changed", "Destination changed during copy"));
    }
    engine::publish(temporary.into_temp_path(), destination, before.is_some())?;
    Ok(size)
}
