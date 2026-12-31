//! An action on its own terminal: the password prompt, the closed outer
//! terminal, the step list and the result, against the fake installer in
//! `gui/share/fixtures/fakebin`.

use std::fs::File;
use std::io::{Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::Receiver;
use std::time::{Duration, Instant};

use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use nice_dns_core::model;
use nice_dns_core::runner::{Event, Exit, Stream};
use nice_dns_tui::app::{App, Effect};
use nice_dns_tui::{pty, ui};

const WORD: &str = "zqxjwvkpf";

fn share() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../share/fixtures").canonicalize().unwrap()
}

/// A scratch directory whose `bin/nice-dns` is the fake installer.
struct Scratch(PathBuf);

impl Scratch {
    fn new(tag: &str) -> Scratch {
        let d = std::env::temp_dir().join(format!("nice-dns-tui-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(d.join("bin")).unwrap();
        std::os::unix::fs::symlink(share().join("fakebin/fake-install"), d.join("bin/nice-dns")).unwrap();
        Scratch(d)
    }

    fn at(&self, f: &str) -> String {
        self.0.join(f).display().to_string()
    }

    fn read(&self, f: &str) -> String {
        std::fs::read_to_string(self.0.join(f)).unwrap_or_default()
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn argv(s: &Scratch, env: &[(&str, &str)]) -> Vec<String> {
    let mut v = vec!["env".to_string()];
    v.extend(env.iter().map(|(k, x)| format!("{k}={x}")));
    v.push(s.at("bin/nice-dns"));
    v
}

fn app() -> App {
    let mut a = App::new(1_794_251_868);
    a.set_view(model::classify(Some(0), &std::fs::read_to_string(share().join("status-installed.tsv")).unwrap()));
    a
}

fn press(a: &mut App, k: KeyCode) -> Effect {
    a.key(KeyEvent::new(k, KeyModifiers::NONE))
}

fn until(what: &str, mut f: impl FnMut() -> bool) {
    let t = Instant::now();
    while !f() {
        assert!(t.elapsed() < Duration::from_secs(20), "no {what} within 20 s");
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// Feed the app what came since the last call, as the main loop does.
fn feed(a: &mut App, rx: &Receiver<Event>, tty: &pty::Pty, seen: &mut Vec<Event>) {
    while let Ok(e) = rx.try_recv() {
        seen.push(e.clone());
        a.event(e);
    }
    a.set_prompt(tty.prompt());
}

#[test]
fn a_password_reaches_the_child_and_no_frame_and_no_output() {
    // The second time the child leaves the echo as it found it: what is typed
    // still comes back from nowhere.
    for echo in [false, true] {
        let s = Scratch::new(if echo { "echo" } else { "ask" });
        let word_file = s.at("word");
        let mut env = vec![("NICE_DNS_FAKE_ASK", "1"), ("NICE_DNS_FAKE_WORD", word_file.as_str())];
        if echo {
            env.push(("NICE_DNS_FAKE_ECHO", "1"));
        }
        let (rx, tty) = pty::spawn(&argv(&s, &env)).unwrap();
        let mut a = app();
        a.started("reinstall");
        let (mut seen, mut frames) = (Vec::new(), Vec::new());
        until("prompt", || {
            feed(&mut a, &rx, &tty, &mut seen);
            frames.push(ui::text(&a, 80, 24).join("\n"));
            frames.last().unwrap().contains("[sudo] password for user:")
        });
        for c in WORD.chars() {
            // `q`, `l` and the like are letters of a password here, not keys.
            let Effect::Type(b) = press(&mut a, KeyCode::Char(c)) else { panic!("{c} did not go to the child") };
            tty.write(&b).unwrap();
            std::thread::sleep(Duration::from_millis(5));
            feed(&mut a, &rx, &tty, &mut seen);
            frames.push(ui::text(&a, 80, 24).join("\n"));
        }
        let Effect::Type(b) = press(&mut a, KeyCode::Enter) else { panic!("enter did not go to the child") };
        tty.write(&b).unwrap();
        until("end", || {
            feed(&mut a, &rx, &tty, &mut seen);
            frames.push(ui::text(&a, 80, 24).join("\n"));
            matches!(seen.last(), Some(Event::Exit(_)))
        });
        assert_eq!(s.read("word"), WORD, "echo {echo}");
        assert_eq!(seen.last(), Some(&Event::Exit(Exit::Code(0))));
        press(&mut a, KeyCode::Char('l'));
        frames.push(ui::text(&a, 80, 100).join("\n"));
        // Not the word, and not a part of it.
        let part = &WORD[..3];
        assert!(frames.iter().all(|f| !f.contains(part)), "echo {echo}: a frame shows what was typed");
        assert!(seen.iter().all(|e| !format!("{e:?}").contains(part)), "echo {echo}: the output holds what was typed");
        assert!(!format!("{a:?}").contains(part), "echo {echo}: the app keeps what was typed");
    }
}

#[test]
fn the_exit_code_and_the_last_stdout_line_are_the_child_s() {
    let s = Scratch::new("fail");
    let (rx, _tty) = pty::spawn(&argv(&s, &[("NICE_DNS_FAKE_FAIL", "3")])).unwrap();
    let mut a = app();
    a.started("reinstall");
    let seen: Vec<Event> = rx.iter().collect();
    seen.iter().cloned().for_each(|e| a.event(e));
    assert_eq!(seen.last(), Some(&Event::Exit(Exit::Code(5))));
    let out: Vec<&str> = seen.iter().filter_map(|e| if let Event::Line(Stream::Stdout, l) = e { Some(l.as_str()) } else { None }).collect();
    assert_eq!(out.last(), Some(&"Rolled back to the previous deployment."));
    assert!(seen.contains(&Event::Line(Stream::Stderr, "fake-install: step 3 went wrong".into())), "{seen:?}");
    let f = ui::text(&a, 80, 24).join("\n");
    for part in [
        "Reinstall did not finish",
        "step 3 of 4: Wait for Tor to connect",
        "exit 5",
        "Rolled back to the previous deployment.",
        "l whole output",
    ] {
        assert!(f.contains(part), "{part}: {f}");
    }
    press(&mut a, KeyCode::Char('l'));
    let f = ui::text(&a, 80, 24).join("\n");
    assert!(f.contains("fake-install: step 3 went wrong"), "{f}");
}

#[test]
fn the_step_list_follows_the_installer() {
    let mut a = app();
    a.started("proxy-haproxy");
    let titles = ["Prepare the new images", "Replace the running stack", "Wait for Tor to connect", "Confirm that DNS answers"];
    let text = std::fs::read_to_string(share().join("install-steps.txt")).unwrap();
    let mut at = 0;
    for line in text.lines() {
        a.event(Event::Line(Stream::Stdout, line.into()));
        let f = ui::text(&a, 80, 24).join("\n");
        if line.starts_with("▸ Step rollback") {
            assert!(f.contains("◐ Put the earlier stack back"), "{f}");
            break;
        }
        at += usize::from(line.starts_with("▸ Step "));
        assert!(f.contains("Switching the Tor proxy to haproxy") && f.contains(&format!("Step {at} of 4.")), "{line}: {f}");
        for (i, t) in titles.iter().enumerate() {
            let sign = match i + 1 {
                n if n < at => "✓",
                n if n == at => "◐",
                _ => "○",
            };
            assert!(f.contains(&format!("{sign} {t}")), "{line}: {sign} {t}: {f}");
        }
    }
    assert_eq!(at, 4);
}

#[test]
fn leaving_during_an_action_asks_first() {
    for k in [KeyEvent::new(KeyCode::Char('q'), KeyModifiers::NONE), KeyEvent::new(KeyCode::Char('c'), KeyModifiers::CONTROL)] {
        let mut a = app();
        a.started("restart");
        assert_eq!(a.key(k), Effect::None);
        let f = ui::text(&a, 80, 24).join("\n");
        assert!(f.contains("Stop") && f.contains("y yes"), "{f}");
        assert_eq!(press(&mut a, KeyCode::Char('n')), Effect::None);
        assert!(ui::text(&a, 80, 24).join("\n").contains("Restarting the stack"));
        a.key(k);
        // Ctrl-C on the action's own terminal: the installer rolls back.
        assert_eq!(press(&mut a, KeyCode::Char('y')), Effect::Type(vec![3]));
        a.event(Event::Exit(Exit::Signal(2)));
        assert_eq!(press(&mut a, KeyCode::Char('q')), Effect::Quit);
    }
}

// --------------------------------------------------- the built program itself

/// The program on a terminal of its own; the test holds the other side.
fn on_a_terminal(s: &Scratch, args: &[&str], env: &[(&str, &str)]) -> (Child, File) {
    let (mut m, mut t) = (0, 0);
    let size = libc::winsize { ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0 };
    // SAFETY: both out pointers are live integers; the name and the terminal
    // settings may be null.
    let rc = unsafe { libc::openpty(&mut m, &mut t, std::ptr::null_mut(), std::ptr::null(), &size) };
    assert_eq!(rc, 0);
    // SAFETY: openpty just gave both, and nothing else owns them.
    let (master, side) = unsafe { (OwnedFd::from_raw_fd(m), OwnedFd::from_raw_fd(t)) };
    for fd in [&master, &side] {
        // SAFETY: a plain fcntl on a descriptor this test owns.
        unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC) };
    }
    let mut c = Command::new(env!("CARGO_BIN_EXE_nice-dns-tui"));
    c.args(args)
        .env("PATH", format!("{}:/usr/bin:/bin", s.at("bin")))
        .env("TERM", "xterm-256color")
        .env("NICE_DNS_GUI_STATUS_CMD", format!("cat {}", share().join("status-installed.tsv").display()))
        .envs(env.iter().copied())
        .stdin(side.try_clone().unwrap())
        .stdout(side.try_clone().unwrap())
        .stderr(Stdio::from(side));
    // SAFETY: setsid and ioctl are async-signal-safe and touch only the child.
    unsafe {
        c.pre_exec(|| {
            if libc::setsid() < 0 || libc::ioctl(0, libc::TIOCSCTTY, 0) < 0 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        })
    };
    (c.spawn().unwrap(), File::from(master))
}

/// What the program drew until `needle` came by.
fn drawn_until(m: &mut File, needle: &str) -> String {
    let mut all = Vec::new();
    let mut buf = [0u8; 4096];
    let t = Instant::now();
    loop {
        let n = m.read(&mut buf).unwrap();
        all.extend_from_slice(&buf[..n]);
        let s = String::from_utf8_lossy(&all).into_owned();
        if s.contains(needle) {
            return s;
        }
        assert!(t.elapsed() < Duration::from_secs(20), "no '{needle}' in {s:?}");
    }
}

#[test]
fn an_action_outlives_the_outer_terminal() {
    let s = Scratch::new("hup");
    let end = s.at("end");
    let (mut ui, mut m) = on_a_terminal(&s, &[], &[("NICE_DNS_FAKE_SLEEP", "2"), ("NICE_DNS_FAKE_END", &end)]);
    drawn_until(&mut m, "protected");
    // Settings, then the row that restarts the stack.
    for k in [&b"s"[..], b"j", b"j", b"j", b"\r"] {
        m.write_all(k).unwrap();
        std::thread::sleep(Duration::from_millis(50));
    }
    drawn_until(&mut m, "Tor");
    std::thread::sleep(Duration::from_millis(700));
    assert_eq!(s.read("end"), "", "it ended before the terminal was closed");
    drop(m);
    until("end mark", || s.read("end") == "done\n");
    // By itself: a program that crashed can leave the action alone for as long
    // as its crash is being written down.
    let mut end = None;
    until("end of the program", || {
        end = ui.try_wait().unwrap();
        end.is_some()
    });
    assert_eq!(end.unwrap().code(), Some(0));
}

#[test]
fn with_nothing_running_a_closed_terminal_ends_the_program() {
    let s = Scratch::new("idle");
    let (mut ui, mut m) = on_a_terminal(&s, &[], &[]);
    drawn_until(&mut m, "protected");
    drop(m);
    until("end of the program", || ui.try_wait().unwrap().is_some());
}

#[test]
fn run_action_is_the_hook_for_proofs() {
    let run = |id: &str, env: &[(&str, &str)], input: &str| {
        let s = Scratch::new(&format!("hook-{id}-{}", env.len()));
        let word = s.at("word");
        let mut c = Command::new(env!("CARGO_BIN_EXE_nice-dns-tui"))
            .args(["--run-action", id, "--exit"])
            .env("PATH", format!("{}:/usr/bin:/bin", s.at("bin")))
            .env("NICE_DNS_FAKE_WORD", &word)
            .envs(env.iter().copied())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        c.stdin.take().unwrap().write_all(input.as_bytes()).unwrap();
        let o = c.wait_with_output().unwrap();
        (o.status.code(), String::from_utf8_lossy(&o.stdout).into_owned(), String::from_utf8_lossy(&o.stderr).into_owned(), s.read("word"))
    };
    let (code, out, err, _) = run("restart", &[], "");
    assert_eq!((code, out.lines().last()), (Some(0), Some("fake-install: DNS is answering.")), "{err}");
    assert_eq!(run("restart", &[("NICE_DNS_FAKE_FAIL", "2")], "").0, Some(5));
    // A question is answered from its own stdin.
    let (code, out, err, word) = run("restart", &[("NICE_DNS_FAKE_ASK", "1"), ("X", "1")], &format!("{WORD}\n"));
    assert_eq!((code, word.as_str()), (Some(0), WORD));
    assert!(err.contains("[sudo] password for user:") && !format!("{out}{err}").contains(&WORD[..3]), "{out}{err}");
    // With nobody to answer it ends, it does not hang.
    assert_ne!(run("restart", &[("NICE_DNS_FAKE_ASK", "1"), ("X", "1"), ("Y", "1")], "").0, Some(0));
    assert_eq!(run("no-such-action", &[], "").0, Some(2));
    assert_eq!(run("open-admin", &[], "").0, Some(2));
}

#[test]
fn run_action_goes_on_when_nobody_reads_its_output() {
    let s = Scratch::new("unread");
    let end = s.at("end");
    let mut c = Command::new(env!("CARGO_BIN_EXE_nice-dns-tui"))
        .args(["--run-action", "restart", "--exit"])
        .env("PATH", format!("{}:/usr/bin:/bin", s.at("bin")))
        .env("NICE_DNS_FAKE_SLEEP", "1")
        .env("NICE_DNS_FAKE_END", &end)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    drop((c.stdout.take(), c.stderr.take()));
    assert_eq!(c.wait().unwrap().code(), Some(0));
    assert_eq!(s.read("end"), "done\n");
}

/// Nobody can answer a question on a terminal that is gone: the action gets
/// the end of input and ends by its own rules, it does not wait for ever.
#[test]
fn a_question_after_the_terminal_closed_does_not_hang() {
    for sleep_first in ["0", "1"] {
        let s = Scratch::new(&format!("noask-{sleep_first}"));
        let env = [("NICE_DNS_FAKE_ASK", "1"), ("NICE_DNS_FAKE_BEFORE", sleep_first), ("NICE_DNS_FAKE_WORD", &s.at("word"))];
        let (mut ui, mut m) = on_a_terminal(&s, &[], &env);
        drawn_until(&mut m, "protected");
        for k in [&b"s"[..], b"j", b"j", b"j", b"\r"] {
            m.write_all(k).unwrap();
            std::thread::sleep(Duration::from_millis(50));
        }
        drawn_until(&mut m, if sleep_first == "0" { "[sudo]" } else { "Restarting" });
        drop(m);
        let mut end = None;
        until("end of the program", || {
            end = ui.try_wait().unwrap();
            end.is_some()
        });
        assert_eq!(end.unwrap().code(), Some(0), "asked {sleep_first} s after the start");
    }
}

#[test]
fn a_question_comes_into_sight_over_the_output() {
    let mut a = app();
    a.started("restart");
    press(&mut a, KeyCode::Char('l'));
    a.set_prompt(Some("[sudo] password for user: ".into()));
    assert!(ui::text(&a, 80, 24).join("\n").contains("[sudo] password for user:"));
    assert_eq!(press(&mut a, KeyCode::Char('q')), Effect::Type(b"q".to_vec()));
    // The Backspace of some terminals.
    assert_eq!(a.key(KeyEvent::new(KeyCode::Char('h'), KeyModifiers::CONTROL)), Effect::Type(vec![0x7f]));
}

/// Each way out gives the terminal back: the earlier screen, the cursor, and
/// echo and line editing as they were.
#[test]
fn every_way_out_restores_the_terminal() {
    for way in ["q", "ctrl-c", "SIGTERM", "SIGINT", "panic"] {
        let s = Scratch::new(&format!("out-{way}"));
        let env: &[(&str, &str)] = if way == "panic" { &[("NICE_DNS_TUI_PANIC", "1")] } else { &[] };
        let (mut ui, mut m) = on_a_terminal(&s, &[], env);
        let settings = |m: &File| {
            // SAFETY: termios is plain data that tcgetattr fills before it is
            // read; on Linux the other side answers for the terminal.
            unsafe {
                let mut t: libc::termios = std::mem::zeroed();
                assert_eq!(libc::tcgetattr(m.as_raw_fd(), &mut t), 0);
                t.c_lflag & (libc::ECHO | libc::ICANON | libc::ISIG)
            }
        };
        // As a new terminal has them; the program may have changed them by now.
        let before = libc::ECHO | libc::ICANON | libc::ISIG;
        let mut all = drawn_until(&mut m, "protected").into_bytes();
        if way != "panic" {
            assert_eq!(settings(&m) & libc::ECHO, 0, "{way}: the screen is not up");
        }
        match way {
            "q" => m.write_all(b"q").unwrap(),
            "ctrl-c" => m.write_all(&[3]).unwrap(),
            "SIGTERM" | "SIGINT" => {
                let sig = if way == "SIGTERM" { libc::SIGTERM } else { libc::SIGINT };
                // SAFETY: a plain kill of this test's own child, not yet waited for.
                assert_eq!(unsafe { libc::kill(ui.id() as libc::pid_t, sig) }, 0);
            }
            _ => {}
        }
        until(&format!("end after {way}"), || ui.try_wait().unwrap().is_some());
        // To the end: with nobody on the other side a read is an error.
        let _ = m.read_to_end(&mut all);
        let out = String::from_utf8_lossy(&all);
        let last = |a: &str| out.rfind(a);
        assert!(last("\x1b[?1049l") > last("\x1b[?1049h"), "{way}: the earlier screen is not back");
        assert!(last("\x1b[?25h") > last("\x1b[?25l"), "{way}: the cursor is not back");
        assert_eq!(settings(&m), before, "{way}: echo and line editing are not back");
    }
}
