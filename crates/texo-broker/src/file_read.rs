//!
//!

use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail};
use texo_proto::broker::MAX_FILE_CHUNK;
use texo_proto::paths;

pub struct Chunk {
    pub data: Vec<u8>,
    pub size: u64,
}

///
pub fn read(path: &Path, offset: u64, len: Option<u32>) -> Result<Chunk> {
    let metadata = std::fs::metadata(path).with_context(|| format!("Cannot open {}", path.display()))?;
    if !metadata.is_file() {
        bail!("{} is not a file", path.display());
    }
    let size = metadata.len();
    if offset > size {
        bail!("{} has only {size} bytes; cannot read offset {offset}", path.display());
    }
    let want = u64::from(len.unwrap_or(MAX_FILE_CHUNK).min(MAX_FILE_CHUNK));
    let take = want.min(size - offset) as usize;
    let mut data = vec![0u8; take];
    if take > 0 {
        let mut file = File::open(path).with_context(|| format!("Cannot open {}", path.display()))?;
        file.seek(SeekFrom::Start(offset))
            .with_context(|| format!("Cannot read offset {offset} in {}", path.display()))?;
        file.read_exact(&mut data)
            .with_context(|| format!("{} was truncated during reading", path.display()))?;
    }
    Ok(Chunk { data, size })
}

///
pub fn attachment(session: &str, name: &str) -> Result<PathBuf> {
    if session.is_empty() || session.contains('/') || session.contains('\0') || session == "." || session == ".." {
        bail!("Invalid session ID: {session}");
    }
    if name.is_empty() || name.contains('/') || name.contains('\0') || name == "." || name == ".." {
        bail!("Invalid attachment name: {name}");
    }
    Ok(paths::root()
        .join("agents")
        .join(session)
        .join("attachments")
        .join(name))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("texo-file-read-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn reads_from_the_requested_offset_and_reports_whole_size() {
        let dir = temp("offset");
        let path = dir.join("blob");
        std::fs::write(&path, b"0123456789").unwrap();

        let first = read(&path, 0, Some(4)).unwrap();
        assert_eq!(first.data, b"0123");
        assert_eq!(first.size, 10, "size 是整份文件的长度，不是这一片的");

        let second = read(&path, 4, Some(4)).unwrap();
        assert_eq!(second.data, b"4567");
        assert_eq!(second.size, 10);

        let tail = read(&path, 8, Some(4)).unwrap();
        assert_eq!(tail.data, b"89");
        assert_eq!(tail.size, 10);

        let end = read(&path, 10, None).unwrap();
        assert!(end.data.is_empty());
        assert_eq!(end.size, 10);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_client_cannot_ask_for_more_than_one_chunk() {
        let dir = temp("cap");
        let path = dir.join("big");
        std::fs::write(&path, vec![7u8; MAX_FILE_CHUNK as usize + 1024]).unwrap();
        let chunk = read(&path, 0, Some(u32::MAX)).unwrap();
        assert_eq!(chunk.data.len(), MAX_FILE_CHUNK as usize);
        assert_eq!(chunk.size, MAX_FILE_CHUNK as u64 + 1024);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn directories_and_missing_files_are_refused() {
        let dir = temp("refuse");
        assert!(read(&dir, 0, None).is_err(), "目录不是文件");
        assert!(read(&dir.join("nope"), 0, None).is_err(), "不存在的文件要报错，不能当空文件");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn attachment_names_cannot_escape_the_session() {
        assert!(attachment("s", "../secret").is_err());
        assert!(attachment("s", "").is_err());
        assert!(attachment("s", ".").is_err());
        assert!(attachment("", "a").is_err());
        assert!(attachment("s", "shot.png").is_ok());
    }
}
