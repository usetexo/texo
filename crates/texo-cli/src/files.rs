//!
//!
//!
//!
//!

use std::path::PathBuf;

use anyhow::Result;
use serde::Serialize;

pub const MAX_READ: usize = 2 * 1024 * 1024;

const MAX_ENTRIES: usize = 2000;

#[derive(Serialize)]
pub struct Entry {
    pub name: String,
    pub dir: bool,
    pub size: u64,
    pub modified: i64,
    pub link: bool,
}

#[derive(Serialize)]
pub struct Listing {
    pub path: String,
    pub parent: Option<String>,
    pub entries: Vec<Entry>,
    pub truncated: bool,
}

fn home() -> PathBuf {
    std::env::var("HOME").map(PathBuf::from).unwrap_or_else(|_| PathBuf::from("/"))
}

fn resolve(path: &str) -> PathBuf {
    if path.trim().is_empty() {
        return home();
    }
    let p = PathBuf::from(path);
    if p.is_absolute() { p } else { home().join(p) }
}

pub fn list(path: &str) -> Result<Listing> {
    let target = resolve(path);
    let real = std::fs::canonicalize(&target).unwrap_or(target);
    let mut entries = Vec::new();
    let mut truncated = false;
    for (i, item) in std::fs::read_dir(&real)?.enumerate() {
        if i >= MAX_ENTRIES {
            truncated = true;
            break;
        }
        let Ok(item) = item else { continue };
        let name = item.file_name().to_string_lossy().into_owned();
        let Ok(meta) = item.path().symlink_metadata() else { continue };
        let link = meta.file_type().is_symlink();
        let dir = if link {
            item.path().metadata().map(|m| m.is_dir()).unwrap_or(false)
        } else {
            meta.is_dir()
        };
        let modified = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| d.as_secs() as i64)
            .unwrap_or(0);
        entries.push(Entry { name, dir, size: meta.len(), modified, link });
    }
    entries.sort_by(|a, b| b.dir.cmp(&a.dir).then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase())));
    Ok(Listing {
        path: real.display().to_string(),
        parent: real.parent().map(|p| p.display().to_string()),
        entries,
        truncated,
    })
}

///
pub fn read(path: &str) -> Result<(String, bool, u64)> {
    let real = resolve(path);
    let meta = real.metadata()?;
    let size = meta.len();
    let mut bytes = Vec::new();
    {
        use std::io::Read as _;
        let mut f = std::fs::File::open(&real)?;
        f.by_ref().take(MAX_READ as u64).read_to_end(&mut bytes)?;
    }
    let truncated = size as usize > bytes.len();
    if bytes.contains(&0) {
        return Ok(("(binary file; contents hidden)".to_string(), truncated, size));
    }
    Ok((String::from_utf8_lossy(&bytes).into_owned(), truncated, size))
}

///
///
pub const MAX_BYTES: u64 = 3 * 1024 * 1024;

pub fn read_bytes(path: &str) -> Result<Vec<u8>> {
    let real = resolve(path);
    let meta = std::fs::metadata(&real)?;
    anyhow::ensure!(meta.is_file(), "Not a regular file");
    anyhow::ensure!(meta.len() <= MAX_BYTES, "File exceeds 3 MB; open it on that machine");
    let mut bytes = Vec::new();
    {
        use std::io::Read as _;
        std::fs::File::open(&real)?.take(MAX_BYTES + 1).read_to_end(&mut bytes)?;
    }
    anyhow::ensure!(bytes.len() as u64 <= MAX_BYTES, "File exceeds 3 MB; open it on that machine");
    Ok(bytes)
}

/// Bounded ranges let clients read Mac-sized previews without exceeding stdio frames.
pub fn read_bytes_range(path: &str, offset: u64) -> Result<Vec<u8>> {
    use std::io::{Read, Seek, SeekFrom};
    let real = resolve(path);
    anyhow::ensure!(std::fs::metadata(&real)?.is_file(), "Not a regular file");
    let mut file = std::fs::File::open(&real)?;
    let meta = file.metadata()?;
    anyhow::ensure!(meta.is_file(), "Not a regular file");
    anyhow::ensure!(meta.len() <= 16 * 1024 * 1024, "File exceeds 16 MB; open it on the execution machine");
    anyhow::ensure!(offset <= meta.len(), "File changed; reopen it");
    file.seek(SeekFrom::Start(offset))?;
    let mut bytes = Vec::new();
    file.by_ref().take(512 * 1024).read_to_end(&mut bytes)?;
    let modified = |meta: &std::fs::Metadata| -> u64 {
        meta.modified().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| d.as_nanos().min(u64::MAX as u128) as u64).unwrap_or(0)
    };
    let after = file.metadata()?;
    anyhow::ensure!(after.len() == meta.len() && modified(&after) == modified(&meta), "File changed; reopen it");
    let mut response = Vec::with_capacity(24 + bytes.len());
    response.extend_from_slice(&offset.to_be_bytes());
    response.extend_from_slice(&meta.len().to_be_bytes());
    response.extend_from_slice(&modified(&meta).to_be_bytes());
    response.extend_from_slice(&bytes);
    Ok(response)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("texo-files-test-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn chunked_previews_cover_large_files_without_exceeding_the_wire_limit() {
        let dir = tmp("ranges");
        let path = dir.join("image.bin");
        let bytes: Vec<u8> = (0..3 * 1024 * 1024 + 29).map(|n| (n % 251) as u8).collect();
        std::fs::write(&path, &bytes).unwrap();
        let mut rebuilt = Vec::new();
        let mut revision = None;
        loop {
            let response = read_bytes_range(path.to_str().unwrap(), rebuilt.len() as u64).unwrap();
            assert!(response.len() <= 24 + 512 * 1024);
            assert_eq!(u64::from_be_bytes(response[..8].try_into().unwrap()), rebuilt.len() as u64);
            let size = u64::from_be_bytes(response[8..16].try_into().unwrap());
            assert_eq!(size, bytes.len() as u64);
            let current = response[8..24].to_vec();
            if let Some(previous) = &revision { assert_eq!(&current, previous); }
            revision = Some(current);
            rebuilt.extend_from_slice(&response[24..]);
            if rebuilt.len() as u64 == size { break; }
        }
        assert_eq!(rebuilt, bytes);
        assert!(read_bytes_range(path.to_str().unwrap(), bytes.len() as u64 + 1).is_err());
        assert!(read_bytes_range(dir.to_str().unwrap(), 0).is_err());
        std::fs::OpenOptions::new().write(true).open(&path).unwrap().set_len(16 * 1024 * 1024 + 1).unwrap();
        assert!(read_bytes_range(path.to_str().unwrap(), 0).is_err());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn bytes_come_back_whole_and_directories_are_refused() {
        let dir = tmp("readbytes");
        let png = [0x89u8, b'P', b'N', b'G', 0, 1, 2];
        std::fs::write(dir.join("a.png"), png).unwrap();
        assert_eq!(read_bytes(dir.join("a.png").to_str().unwrap()).unwrap(), png);
        assert!(read_bytes(dir.to_str().unwrap()).is_err());
        assert!(read_bytes(dir.join("missing.png").to_str().unwrap()).is_err());
        assert!((MAX_BYTES as usize) + 1024 < texo_proto::stdio::MAX_PAYLOAD);
        std::fs::write(dir.join("big.bin"), vec![0u8; MAX_BYTES as usize + 1]).unwrap();
        assert!(read_bytes(dir.join("big.bin").to_str().unwrap()).is_err());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn directories_come_before_files_and_then_by_name() {
        let dir = tmp("directoriescome");
        std::fs::create_dir(dir.join("zsub")).unwrap();
        std::fs::write(dir.join("a.txt"), "x").unwrap();
        std::fs::write(dir.join("B.txt"), "x").unwrap();
        let listing = list(dir.to_str().unwrap()).unwrap();
        let names: Vec<&str> = listing.entries.iter().map(|e| e.name.as_str()).collect();
        assert_eq!(names, vec!["zsub", "a.txt", "B.txt"]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_path_that_comes_back_is_the_real_one() {
        let dir = tmp("thepath");
        std::fs::create_dir(dir.join("sub")).unwrap();
        let weird = format!("{}/sub/..", dir.display());
        let listing = list(&weird).unwrap();
        assert!(!listing.path.contains(".."), "回来的路径里不该还有 ..：{}", listing.path);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_broken_symlink_still_shows_up() {
        let dir = tmp("abroken");
        #[cfg(unix)]
        std::os::unix::fs::symlink(dir.join("nope"), dir.join("dangling")).unwrap();
        let listing = list(dir.to_str().unwrap()).unwrap();
        let one = listing.entries.iter().find(|e| e.name == "dangling").expect("断链也要列出来");
        assert!(one.link);
        assert!(!one.dir);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn an_empty_path_means_that_machines_home() {
        let listing = list("").unwrap();
        assert_eq!(listing.path, std::fs::canonicalize(home()).unwrap_or(home()).display().to_string());
    }

    #[test]
    fn a_binary_file_says_so_instead_of_printing_garbage() {
        let dir = tmp("abinary");
        let f = dir.join("blob.bin");
        std::fs::write(&f, [0u8, 1, 2, 3, 0, 255]).unwrap();
        let (text, _, size) = read(f.to_str().unwrap()).unwrap();
        assert!(text.contains("binary"));
        assert_eq!(size, 6);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_huge_file_is_truncated_and_says_so() {
        let dir = tmp("ahuge");
        let f = dir.join("big.txt");
        std::fs::write(&f, "a".repeat(MAX_READ + 100)).unwrap();
        let (text, truncated, size) = read(f.to_str().unwrap()).unwrap();
        assert!(truncated);
        assert_eq!(text.len(), MAX_READ);
        assert_eq!(size as usize, MAX_READ + 100);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_missing_path_is_an_error_not_an_empty_listing() {
        assert!(list("/definitely/not/here/at/all").is_err());
        assert!(read("/definitely/not/here/at/all").is_err());
    }
}
