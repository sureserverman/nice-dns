//! nice-dns-tui: nice-dns in a terminal, for a machine with no desktop
//! (DEC-036). It reads `nice-dns status --tsv` and nothing else (DEC-026).

use std::process::{ExitCode, Stdio};
use std::sync::mpsc::{self, Receiver, Sender};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use std::{io, thread};

use crossterm::event::{self, Event, KeyEventKind};
use nice_dns_core::model::{self, View};
use nice_dns_core::words;
use nice_dns_tui::app::{App, Effect, Page};
use nice_dns_tui::ui;

const USAGE: &str = "Usage: nice-dns-tui [--check | --screen <columns>x<rows> | --version]";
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
    println!("{line}");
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
        println!("{l}");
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

fn run(terminal: &mut ratatui::DefaultTerminal) -> io::Result<()> {
    let (_ask, asked) = mpsc::channel();
    let (tx, pages) = mpsc::channel();
    reader(asked, tx);
    let mut a = app();
    loop {
        a.now = now();
        while let Ok(p) = pages.try_recv() {
            show(&mut a, p);
        }
        terminal.draw(|f| ui::draw(f, &a))?;
        if !event::poll(Duration::from_millis(250))? {
            continue;
        }
        if let Event::Key(k) = event::read()? {
            if k.kind == KeyEventKind::Release {
                continue;
            }
            match a.key(k) {
                Effect::Quit => return Ok(()),
                // Task 1.3 runs it.
                Effect::Run(_) | Effect::None => {}
            }
        }
    }
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let usage = || {
        eprintln!("{USAGE}");
        2
    };
    ExitCode::from(match args[..] {
        ["--version"] => {
            println!("nice-dns-tui {}", env!("CARGO_PKG_VERSION"));
            0
        }
        ["--check"] => check(),
        ["--screen", size] => screen(size).unwrap_or_else(usage),
        [] => {
            let done = ratatui::try_init().and_then(|mut t| {
                let r = run(&mut t);
                ratatui::restore();
                r
            });
            match done {
                Ok(()) => 0,
                Err(e) => {
                    eprintln!("nice-dns-tui: {e}");
                    1
                }
            }
        }
        _ => usage(),
    })
}
