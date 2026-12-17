//!
//!

use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};

use texo_proto::paths;

pub struct Live {
    pub id: String,
    pub socket: PathBuf,
}

pub fn live_sessions() -> Vec<Live> {
    let dir = paths::run_dir();
    let Ok(entries) = std::fs::read_dir(&dir) else {
        return Vec::new();
    };

    let mut live = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        let Some(id) = name
            .strip_prefix("s-")
            .and_then(|s| s.strip_suffix(".sock"))
        else {
            continue;
        };
        let socket = entry.path();
        if is_listening(&socket) {
            live.push(Live {
                id: id.to_string(),
                socket,
            });
        } else {
            let _ = std::fs::remove_file(&socket);
        }
    }
    live.sort_by(|a, b| a.id.cmp(&b.id));
    live
}

///
fn is_listening(socket: &Path) -> bool {
    UnixStream::connect(socket).is_ok()
}

#[cfg(test)]
mod tests {
    use std::os::unix::net::{UnixDatagram, UnixListener};

    use super::*;

    #[test]
    fn a_socket_with_a_listener_reads_as_live() {
        let dir = tempdir("live");
        let path = dir.join("s-aaaaaa.sock");
        let _listener = UnixListener::bind(&path).unwrap();
        assert!(is_listening(&path));
    }

    #[test]
    fn a_leftover_socket_file_with_nobody_listening_reads_as_dead() {
        let dir = tempdir("dead");
        let path = dir.join("s-bbbbbb.sock");
        {
            let _sock = UnixDatagram::bind(&path).unwrap();
        } // Drop the socket but leave the file in place.
        assert!(path.exists(), "前提：文件应该还在");
        assert!(!is_listening(&path));
    }

    #[test]
    fn a_missing_file_reads_as_dead() {
        assert!(!is_listening(Path::new("/tmp/texo-does-not-exist-9x8y7z.sock")));
    }

    fn tempdir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("texo-test-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }
}
