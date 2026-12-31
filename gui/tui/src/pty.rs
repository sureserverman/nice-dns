//! An action on a terminal of its own (ARCH-03): sudo asks its question there,
//! so it can be drawn and answered, while stdout and stderr stay pipes and the
//! contract's "last line on stdout" still holds. The one module that touches
//! terminal devices and signals.

use std::fs::{File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::process::CommandExt;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::thread;
use std::time::{Duration, Instant};

use nice_dns_core::runner::{self, Event, Stream};

/// How long the terminal's last words may take after the child ended.
const DRAIN: Duration = Duration::from_millis(300);

/// Ctrl-D.
const END_OF_INPUT: u8 = 4;

/// Our side of the child's terminal. The owner keeps it until the child has
/// ended: the end of this program hangs the child up.
pub struct Pty {
    master: File,
    /// The line on the terminal that has no end yet: a question.
    open_line: Arc<Mutex<String>>,
}

fn lock(m: &Mutex<String>) -> MutexGuard<'_, String> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Pty {
    /// What the child asks on its terminal and waits for, if it does.
    pub fn prompt(&self) -> Option<String> {
        Some(lock(&self.open_line).clone()).filter(|l| !l.trim().is_empty())
    }

    /// The end of input as the answer to every question: there is nobody to
    /// give one. sudo then fails at once, and the action by its own rules.
    pub fn decline(&self) -> io::Result<()> {
        self.write(&[END_OF_INPUT])
    }

    /// Give the child what was typed. Nothing keeps it.
    pub fn write(&self, typed: &[u8]) -> io::Result<()> {
        if typed.iter().any(|b| matches!(*b, b'\r' | END_OF_INPUT)) {
            // Answered: the question goes before the child says anything new.
            lock(&self.open_line).clear();
        }
        (&self.master).write_all(typed)
    }
}

fn check(rc: libc::c_int) -> io::Result<libc::c_int> {
    if rc < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(rc)
    }
}

/// A new pseudo-terminal: our side and the child's, 80 columns wide, with the
/// echo off so that nothing typed ever comes back.
fn open() -> io::Result<(File, File)> {
    // SAFETY: no pointers; the result is checked.
    let fd = check(unsafe { libc::posix_openpt(libc::O_RDWR | libc::O_NOCTTY | libc::O_CLOEXEC) })?;
    // SAFETY: posix_openpt just gave this descriptor and nothing else owns it.
    let master = File::from(unsafe { OwnedFd::from_raw_fd(fd) });
    let mut name = [0u8; 64];
    // SAFETY: `fd` is open for all three calls, and ptsname_r writes at most
    // the length it is given into a buffer of that length.
    unsafe {
        check(libc::grantpt(fd))?;
        check(libc::unlockpt(fd))?;
        match libc::ptsname_r(fd, name.as_mut_ptr().cast(), name.len()) {
            0 => {}
            e => return Err(io::Error::from_raw_os_error(e)),
        }
    }
    let end = name.iter().position(|b| *b == 0).unwrap_or(name.len());
    let path = std::str::from_utf8(&name[..end]).map_err(io::Error::other)?;
    let side = OpenOptions::new().read(true).write(true).custom_flags(libc::O_NOCTTY).open(path)?;
    let size = libc::winsize { ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0 };
    // SAFETY: `side` is open; termios is plain data that tcgetattr fills before
    // it is read, and both structures outlive the calls.
    unsafe {
        check(libc::ioctl(side.as_raw_fd(), libc::TIOCSWINSZ, &size))?;
        let mut t: libc::termios = std::mem::zeroed();
        check(libc::tcgetattr(side.as_raw_fd(), &mut t))?;
        t.c_lflag &= !(libc::ECHO | libc::ECHOE | libc::ECHOK | libc::ECHONL);
        check(libc::tcsetattr(side.as_raw_fd(), libc::TCSANOW, &t))?;
    }
    Ok((master, side))
}

/// Start `argv` as [`runner::spawn`] does, in a session of its own with a new
/// terminal. What it writes to that terminal comes as lines of stderr; the
/// line without an end is [`Pty::prompt`].
pub fn spawn<S: AsRef<str>>(argv: &[S]) -> io::Result<(Receiver<Event>, Pty)> {
    let (program, args) = argv.split_first().ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "empty command"))?;
    let (master, side) = open()?;
    let mut cmd = Command::new(program.as_ref());
    cmd.args(args.iter().map(AsRef::as_ref)).stdin(Stdio::from(side));
    // SAFETY: the closure runs between fork and exec and calls only setsid,
    // ioctl and signal, which are async-signal-safe; it allocates nothing.
    unsafe {
        cmd.pre_exec(|| {
            check(libc::setsid())?;
            // Descriptor 0 is the child's side of the terminal by now.
            check(libc::ioctl(0, libc::TIOCSCTTY, 0))?;
            // We ignore the hangup; the child must not inherit that.
            if libc::signal(libc::SIGHUP, libc::SIG_DFL) == libc::SIG_ERR {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let from_child = runner::spawn_command(cmd)?;

    let (tx, rx) = mpsc::channel();
    let open_line = Arc::new(Mutex::new(String::new()));
    let ended = Arc::new(AtomicBool::new(false));
    let reader = {
        let (mut m, line, ended, tx) = (master.try_clone()?, Arc::clone(&open_line), Arc::clone(&ended), tx.clone());
        thread::spawn(move || {
            let mut buf = [0u8; 1024];
            // Bytes of the open line; a character may come in two reads.
            let mut open: Vec<u8> = Vec::new();
            // An error is the usual end: nobody holds the other side any more.
            while let Ok(n @ 1..) = m.read(&mut buf) {
                // An answer was given: what was asked is over.
                if lock(&line).is_empty() {
                    open.clear();
                }
                for b in &buf[..n] {
                    match b {
                        b'\n' => {
                            let l = String::from_utf8_lossy(&std::mem::take(&mut open)).into_owned();
                            if !l.trim().is_empty() && !ended.load(Ordering::SeqCst) {
                                let _ = tx.send(Event::Line(Stream::Stderr, l));
                            }
                        }
                        b'\r' => {}
                        b => open.push(*b),
                    }
                }
                *lock(&line) = String::from_utf8_lossy(&open).into_owned();
            }
        })
    };
    let line = Arc::clone(&open_line);
    thread::spawn(move || {
        for e in from_child {
            if !matches!(e, Event::Line(..)) {
                // The end comes last, after what the terminal still holds.
                let t = Instant::now();
                while !reader.is_finished() && t.elapsed() < DRAIN {
                    thread::sleep(Duration::from_millis(5));
                }
                ended.store(true, Ordering::SeqCst);
                lock(&line).clear();
            }
            if tx.send(e).is_err() {
                break;
            }
        }
    });
    Ok((rx, Pty { master, open_line }))
}

/// Wait for a key on this program's own terminal, at most `wait`. An error
/// when the terminal is gone: crossterm's own wait never returns then.
pub fn wait_key(wait: Duration) -> io::Result<()> {
    // SAFETY: isatty takes any number and only looks.
    let fd = if unsafe { libc::isatty(0) } == 1 { 0 } else { 1 };
    let mut p = libc::pollfd { fd, events: libc::POLLIN, revents: 0 };
    let ms = libc::c_int::try_from(wait.as_millis()).unwrap_or(libc::c_int::MAX);
    // SAFETY: one live pollfd, and the count says one.
    if let Err(e) = check(unsafe { libc::poll(&mut p, 1, ms) }) {
        // A signal, such as a changed size: the caller looks again.
        return if e.kind() == io::ErrorKind::Interrupted { Ok(()) } else { Err(e) };
    }
    if p.revents & (libc::POLLHUP | libc::POLLERR | libc::POLLNVAL) != 0 {
        return Err(io::Error::new(io::ErrorKind::BrokenPipe, "the terminal is gone"));
    }
    Ok(())
}

/// Let go of a terminal that is gone: what is still written to it goes
/// nowhere. A write that fails there ends in a panic, in `eprintln!` and so in
/// ratatui's own clean-up, and that takes the running action along.
pub fn leave_terminal() -> io::Result<()> {
    let null = OpenOptions::new().read(true).write(true).open("/dev/null")?;
    for fd in 0..=2 {
        // SAFETY: `null` is open, and nothing here owns 0, 1 or 2.
        check(unsafe { libc::dup2(null.as_raw_fd(), fd) })?;
    }
    Ok(())
}

/// SIGTERM or SIGINT came.
static END: AtomicBool = AtomicBool::new(false);

extern "C" fn note_end(_: libc::c_int) {
    END.store(true, Ordering::SeqCst);
}

fn on_end(how: libc::sighandler_t) {
    for s in [libc::SIGTERM, libc::SIGINT] {
        // SAFETY: `how` is SIG_DFL or `note_end`, which only stores a flag.
        unsafe { libc::signal(s, how) };
    }
}

/// While it lives, SIGTERM and SIGINT are noted for [`EndSignals::came`], so
/// that the terminal can be given back first.
pub struct EndSignals(());

impl EndSignals {
    pub fn watch() -> EndSignals {
        on_end(note_end as extern "C" fn(libc::c_int) as libc::sighandler_t);
        EndSignals(())
    }

    pub fn came(&self) -> bool {
        END.load(Ordering::SeqCst)
    }
}

impl Drop for EndSignals {
    fn drop(&mut self) {
        on_end(libc::SIG_DFL);
    }
}

/// One line of our stdin as the answer to a question, not shown when stdin is
/// a terminal. `None` when nobody answers.
pub fn read_answer() -> Option<String> {
    // SAFETY: termios is plain data that tcgetattr fills before it is read.
    let old = unsafe {
        let mut t: libc::termios = std::mem::zeroed();
        (libc::tcgetattr(0, &mut t) == 0).then_some(t)
    };
    if let Some(mut t) = old {
        t.c_lflag &= !libc::ECHO;
        // SAFETY: `t` outlives the call.
        unsafe { libc::tcsetattr(0, libc::TCSAFLUSH, &t) };
    }
    let mut answer = String::new();
    let got = io::stdin().read_line(&mut answer);
    if let Some(t) = old {
        // SAFETY: `t` is what tcgetattr gave and outlives the call.
        unsafe { libc::tcsetattr(0, libc::TCSANOW, &t) };
    }
    matches!(got, Ok(1..)).then(|| answer.trim_end_matches(['\r', '\n']).to_string())
}

/// While it lives, a closed terminal does not end this program.
pub struct IgnoreHangup(libc::sighandler_t);

impl IgnoreHangup {
    pub fn new() -> IgnoreHangup {
        // SAFETY: SIG_IGN is a valid disposition and installs no handler.
        IgnoreHangup(unsafe { libc::signal(libc::SIGHUP, libc::SIG_IGN) })
    }
}

impl Default for IgnoreHangup {
    fn default() -> Self {
        Self::new()
    }
}

impl Drop for IgnoreHangup {
    fn drop(&mut self) {
        // SAFETY: gives back the disposition `signal` returned.
        unsafe { libc::signal(libc::SIGHUP, self.0) };
    }
}
