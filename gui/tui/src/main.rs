//! nice-dns-tui: nice-dns in a terminal, for a machine with no desktop
//! (DEC-036). It reads `nice-dns status --tsv` and nothing else (DEC-026).

use std::process::{ExitCode, Stdio};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use std::{io, thread};

use crossterm::event::{self, Event as Input, KeyEventKind};
use nice_dns_core::model::{self, View};
use nice_dns_core::runner::{self, Event, Exit, Stream};
use nice_dns_core::{actions, words};
use nice_dns_tui::app::{App, Effect, Page};
use nice_dns_tui::pty::{self, EndSignals, IgnoreHangup, Pty};
use nice_dns_tui::ui;

const USAGE: &str = "Usage: nice-dns-tui [--check | --screen <columns>x<rows> | --run-action <id> --exit | --version]";
/// How often the status is read.
const EVERY: Duration = Duration::from_secs(5);

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

/// Run the status command once and wait for it.
fn read() -> Page {
    let argv = match words::status_argv() {
        Ok(a) => a,
        Err(nf) => return Page::NoCommand(nf.primary.display().to_string()),
    };
    let Some((program, args)) = argv.split_first() else {
        return Page::Read(View::Error("the status command is empty".into()));
    };
    match std::process::Command::new(program).args(args).stdin(Stdio::null()).output() {
        Err(e) => Page::Read(View::Error(format!("{program}: {e}"))),
        Ok(o) => {
            let v = model::classify(o.status.code(), &String::from_utf8_lossy(&o.stdout));
            let said = String::from_utf8_lossy(&o.stderr);
            Page::Read(match (v, said.lines().map(str::trim).find(|l| !l.is_empty())) {
                (View::Error(m), Some(l)) => View::Error(format!("{m} ({l})")),
                (v, _) => v,
            })
        }
    }
}

/// `--check`: one line and the exit code of `docs/cli-contract.md`.
fn check() -> u8 {
    let (code, line) = match read() {
        Page::NoCommand(p) => (1, format!("nice-dns command not found: looked for {p}")),
        Page::Loading => (2, "error: nothing was read".into()),
        Page::Read(View::Error(m)) => (2, format!("error: {m}")),
        Page::Read(View::NotInstalled { hint, unreadable }) => {
            let hint = hint.map(|h| format!("; install with: {h}")).unwrap_or_default();
            (if unreadable.is_empty() { 1 } else { 2 }, format!("not installed{hint}"))
        }
        Page::Read(View::Unreadable(s)) => {
            let rows: Vec<String> = s.unreadable.iter().map(|u| format!("{}: {}", u.group, u.reason)).collect();
            (2, format!("unreadable: {}", rows.join("; ")))
        }
        Page::Read(View::Installed(s)) => (0, format!("installed: {}", s.controller.verdict.as_deref().unwrap_or("no verdict yet"))),
    };
    say(io::stdout(), &line);
    code
}

fn app() -> App {
    let mut a = App::new(now());
    a.color = std::env::var_os("NO_COLOR").is_none_or(|v| v.is_empty());
    a
}

fn show(app: &mut App, page: Page) {
    match page {
        Page::Read(v) => app.set_view(v),
        p => app.page = p,
    }
}

/// `--screen <columns>x<rows>`: one frame as text.
fn screen(size: &str) -> Option<u8> {
    let (c, r) = size.split_once('x')?;
    let (c, r): (u16, u16) = (c.parse().ok().filter(|n| *n > 0)?, r.parse().ok().filter(|n| *n > 0)?);
    let mut a = app();
    show(&mut a, read());
    for l in ui::text(&a, c, r) {
        say(io::stdout(), &l);
    }
    Some(0)
}

/// Read the status off the drawing thread: at once, every `EVERY`, and when
/// asked. It ends with the receiver.
fn reader(asked: Receiver<()>, tx: Sender<Page>) {
    thread::spawn(move || {
        while tx.send(read()).is_ok() {
            if let Err(mpsc::RecvTimeoutError::Disconnected) = asked.recv_timeout(EVERY) {
                break;
            }
        }
    });
}

/// A started action: what it says, its terminal, and the hangup held off for
/// as long as it runs.
struct Live {
    events: Receiver<Event>,
    tty: Pty,
    _hangup: IgnoreHangup,
}

fn start(id: &str) -> Result<Live, String> {
    let argv = actions::argv(id, None, runner::resolve)?.ok_or_else(|| format!("'{id}' runs no command"))?;
    let hangup = IgnoreHangup::new();
    let (events, tty) = pty::spawn(&argv).map_err(|e| e.to_string())?;
    Ok(Live { events, tty, _hangup: hangup })
}

/// A line on `to`. One that nobody reads any more is no reason to stop, as the
/// panic of `println!` would.
fn say(mut to: impl io::Write, line: &str) {
    let _ = writeln!(to, "{line}");
}

/// `--run-action <id> --exit`: one action with no screen, for tests and live
/// proofs. Its output comes on the same streams, a question on stderr, and the
/// answer is a line of our stdin.
fn run_action(id: &str) -> u8 {
    let live = match start(id) {
        Ok(l) => l,
        Err(e) => {
            say(io::stderr(), &format!("nice-dns-tui: {e}"));
            return 2;
        }
    };
    loop {
        match live.events.recv_timeout(Duration::from_millis(50)) {
            Ok(Event::Line(Stream::Stdout, l)) => say(io::stdout(), &l),
            Ok(Event::Line(Stream::Stderr, l)) => say(io::stderr(), &l),
            Ok(Event::Exit(Exit::Code(c))) => return u8::try_from(c).unwrap_or(1),
            Ok(Event::Exit(Exit::Signal(s))) => return u8::try_from(128 + s).unwrap_or(1),
            Ok(Event::Failed(m)) => {
                say(io::stderr(), &format!("nice-dns-tui: {m}"));
                return 1;
            }
            Err(RecvTimeoutError::Disconnected) => return 1,
            Err(RecvTimeoutError::Timeout) => {
                if let Some(q) = live.tty.prompt() {
                    say(io::stderr(), &q);
                    let _ = match pty::read_answer() {
                        Some(a) => live.tty.write(format!("{a}\r").as_bytes()),
                        None => live.tty.decline(),
                    };
                }
            }
        }
    }
}

/// Keys and changed sizes, read off the drawing thread. It ends when the
/// terminal is gone.
fn input() -> Receiver<Input> {
    let (tx, rx) = mpsc::channel();
    thread::spawn(move || {
        while pty::wait_key(Duration::from_millis(250)).is_ok() {
            while let Ok(true) = event::poll(Duration::ZERO) {
                let Ok(e) = event::read() else { return };
                if tx.send(e).is_err() {
                    return;
                }
            }
        }
    });
    rx
}

/// The screen until it is left. `live` stays with the caller: the terminal may
/// go away while an action still runs.
fn run(terminal: &mut ratatui::DefaultTerminal, live: &mut Option<Live>, signals: &EndSignals) -> io::Result<()> {
    let (ask, asked) = mpsc::channel();
    let (tx, pages) = mpsc::channel();
    reader(asked, tx);
    let keys = input();
    let mut a = app();
    while !signals.came() {
        a.now = now();
        while let Ok(p) = pages.try_recv() {
            show(&mut a, p);
        }
        if let Some(l) = live {
            while let Ok(e) = l.events.try_recv() {
                a.event(e);
            }
            a.set_prompt(l.tty.prompt());
            if !a.running() {
                *live = None;
                let _ = ask.send(());
            }
        }
        terminal.draw(|f| ui::draw(f, &a))?;
        // How a test makes it panic with the screen up; no release has it.
        #[cfg(debug_assertions)]
        assert!(a.status().is_none() || std::env::var_os("NICE_DNS_TUI_PANIC").is_none(), "asked to panic");
        let k = match keys.recv_timeout(Duration::from_millis(if live.is_some() { 100 } else { 250 })) {
            Ok(Input::Key(k)) => k,
            Ok(_) | Err(RecvTimeoutError::Timeout) => continue,
            Err(RecvTimeoutError::Disconnected) => return Err(io::Error::other("the terminal is gone")),
        };
        if k.kind == KeyEventKind::Release {
            continue;
        }
        match a.key(k) {
            Effect::None => {}
            Effect::Quit => return Ok(()),
            Effect::Type(b) => {
                if let Some(l) = live {
                    let _ = l.tty.write(&b);
                }
            }
            Effect::Run(id) => {
                a.started(id);
                match start(id) {
                    Ok(l) => *live = Some(l),
                    Err(e) => a.event(Event::Failed(e)),
                }
            }
        }
    }
    Ok(())
}

fn run_screen() -> io::Result<()> {
    let mut live = None;
    let signals = EndSignals::watch();
    let r = ratatui::try_init().and_then(|mut t| {
        let r = run(&mut t, &mut live, &signals);
        if pty::wait_key(Duration::ZERO).is_err() {
            pty::leave_terminal()?;
        }
        r
    });
    let restored = ratatui::try_restore();
    // From here a second signal ends the program at once.
    drop(signals);
    if let Some(l) = live {
        // The screen is gone, the action is not: hold its own terminal open
        // until it ends. Its output has no reader any more.
        say(io::stderr(), "nice-dns-tui: the action goes on; this ends when it does.");
        loop {
            match l.events.recv_timeout(Duration::from_millis(250)) {
                Ok(Event::Line(..)) => {}
                Err(RecvTimeoutError::Timeout) => {
                    if l.tty.prompt().is_some() {
                        let _ = l.tty.decline();
                    }
                }
                Ok(_) | Err(RecvTimeoutError::Disconnected) => return Ok(()),
            }
        }
    }
    r.and(restored)
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let usage = || {
        say(io::stderr(), USAGE);
        2
    };
    ExitCode::from(match args[..] {
        ["--version"] => {
            say(io::stdout(), concat!("nice-dns-tui ", env!("CARGO_PKG_VERSION")));
            0
        }
        ["--check"] => check(),
        ["--screen", size] => screen(size).unwrap_or_else(usage),
        ["--run-action", id, "--exit"] => run_action(id),
        [] => match run_screen() {
            Ok(()) => 0,
            Err(e) => {
                say(io::stderr(), &format!("nice-dns-tui: {e}"));
                1
            }
        },
        _ => usage(),
    })
}
