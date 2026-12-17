use std::{
    fs::File,
    io::{self, Read, Write},
    pin::Pin,
    task::{Context, Poll},
};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, BufReader, ReadBuf, unix::AsyncFd};
use tokio::sync::mpsc;

pub struct Terminal(libc::termios);

impl Terminal {
    pub fn enter() -> io::Result<Self> {
        // stdin is verified to be a TTY before installing this guard.
        let mut saved = std::mem::MaybeUninit::uninit();
        if unsafe { libc::tcgetattr(0, saved.as_mut_ptr()) } < 0 {
            return Err(io::Error::last_os_error());
        }
        let saved = unsafe { saved.assume_init() };
        let mut raw = saved;
        unsafe { libc::cfmakeraw(&mut raw) };
        raw.c_oflag = saved.c_oflag;
        let guard = Self(saved);
        if unsafe { libc::tcsetattr(0, libc::TCSANOW, &raw) } < 0 {
            return Err(io::Error::last_os_error());
        }
        write!(io::stdout(), "\x1b[?1049h\x1b[?25l\x1b[?2004h")?;
        io::stdout().flush()?;
        Ok(guard)
    }
}
impl Drop for Terminal {
    fn drop(&mut self) {
        while unsafe { libc::tcsetattr(0, libc::TCSANOW, &self.0) } < 0
            && io::Error::last_os_error().kind() == io::ErrorKind::Interrupted
        {}
        #[cfg(target_os = "macos")]
        if self.0.c_lflag & libc::PENDIN == 0 {
            // Darwin marks queued input for canonical reprocessing on this
            // transition. Asking for its length settles PENDIN without reading
            // or flushing any bytes intended for the caller.
            let mut available: libc::c_int = 0;
            unsafe {
                libc::ioctl(0, libc::FIONREAD, &mut available);
            }
        }
        let _ = writeln!(
            io::stdout(),
            "\r\x1b[K\x1b[?2004l\x1b[?7h\x1b[?25h\x1b[?1049l"
        );
    }
}

pub enum Key {
    Text(String),
    Enter,
    Left,
    Right,
    Back,
    Delete,
    Home,
    End,
    Palette,
    Escape,
    Up,
    Down,
    PageUp,
    PageDown,
    Bottom,
    Tab,
    Thinking,
    Queue,
    Interrupt,
    Eof,
    Invalid,
}

// A blocking tokio stdin read can outlive the raw-mode guard and consume the
// first keystroke intended for the shell. Poll the terminal descriptor directly.
pub struct TtyReader {
    fd: AsyncFd<File>,
}
impl TtyReader {
    pub fn open() -> io::Result<Self> {
        // dup shares file status flags with stdout when both inherited the
        // same PTY description. Open the terminal independently for polling.
        let mut name = [0 as libc::c_char; 1024];
        let err = unsafe { libc::ttyname_r(0, name.as_mut_ptr(), name.len()) };
        if err != 0 {
            return Err(io::Error::from_raw_os_error(err));
        }
        use std::os::unix::ffi::OsStrExt;
        let path = std::ffi::OsStr::from_bytes(
            unsafe { std::ffi::CStr::from_ptr(name.as_ptr()) }.to_bytes(),
        );
        use std::os::unix::fs::OpenOptionsExt;
        let file = std::fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NONBLOCK | libc::O_NOCTTY)
            .open(path)?;
        Ok(Self {
            fd: AsyncFd::new(file)?,
        })
    }
}
impl AsyncRead for TtyReader {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        loop {
            let mut ready = std::task::ready!(self.fd.poll_read_ready(cx))?;
            match ready.try_io(|fd| fd.get_ref().read(buf.initialize_unfilled())) {
                Ok(n) => {
                    buf.advance(n?);
                    return Poll::Ready(Ok(()));
                }
                Err(_) => continue,
            }
        }
    }
}
pub async fn read_keys(input: TtyReader, tx: mpsc::Sender<Key>) -> io::Result<()> {
    let mut r = BufReader::new(input);
    while !r.fill_buf().await?.is_empty() {
        let byte = r.read_u8().await?;
        let key = match byte {
            13 => Key::Enter,
            10 => Key::Text("\n".into()),
            8 | 127 => Key::Back,
            1 => Key::Home,
            5 => Key::End,
            3 => Key::Interrupt,
            4 => Key::Eof,
            16 => Key::Palette,
            9 => Key::Tab,
            2 => Key::Bottom,
            20 => Key::Thinking,
            17 => Key::Queue,
            27 => {
                if !matches!(tokio::time::timeout(std::time::Duration::from_millis(50),r.fill_buf()).await,Ok(Ok(bytes)) if bytes.first()==Some(&b'['))
                {
                    if tx.send(Key::Escape).await.is_err() {
                        break;
                    }
                    continue;
                }
                r.consume(1);
                let mut seq = Vec::new();
                loop {
                    let b = r.read_u8().await?;
                    if seq.len() < 32 {
                        seq.push(b);
                    }
                    if (0x40..=0x7e).contains(&b) {
                        break;
                    }
                }
                match seq.as_slice() {
                    b"A" => Key::Up,
                    b"B" => Key::Down,
                    b"5~" => Key::PageUp,
                    b"6~" => Key::PageDown,
                    b"D" => Key::Left,
                    b"C" => Key::Right,
                    b"H" => Key::Home,
                    b"F" => Key::End,
                    b"3~" => Key::Delete,
                    b"13;2u" | b"27;2;13~" => Key::Text("\n".into()),
                    b"200~" => {
                        const END: &[u8] = b"\x1b[201~";
                        let mut data = Vec::new();
                        let mut matched = 0;
                        let mut oversized = false;
                        loop {
                            let b = r.read_u8().await?;
                            if data.len() < 128 * 1024 + END.len() {
                                data.push(b)
                            } else {
                                oversized = true;
                            }
                            matched = if b == END[matched] {
                                matched + 1
                            } else {
                                usize::from(b == END[0])
                            };
                            if matched == END.len() {
                                break;
                            }
                        }
                        if oversized {
                            Key::Invalid
                        } else {
                            data.truncate(data.len() - END.len());
                            match String::from_utf8(data) {
                                Ok(s) => Key::Text(s.replace("\r\n", "\n").replace('\r', "\n")),
                                Err(_) => Key::Invalid,
                            }
                        }
                    }
                    _ => continue,
                }
            }
            32..=126 => Key::Text(char::from(byte).to_string()),
            0xc2..=0xf4 => {
                let len = if byte < 0xe0 {
                    2
                } else if byte < 0xf0 {
                    3
                } else {
                    4
                };
                let mut bytes = vec![byte; len];
                r.read_exact(&mut bytes[1..]).await?;
                String::from_utf8(bytes)
                    .map(Key::Text)
                    .unwrap_or(Key::Invalid)
            }
            _ => continue,
        };
        if tx.send(key).await.is_err() {
            break;
        }
    }
    Ok(())
}
