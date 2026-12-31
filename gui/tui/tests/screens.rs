//! The screens at 80x24, drawn by the built program from the shared status
//! fixtures (`--screen <columns>x<rows>`).

use std::path::PathBuf;
use std::process::{Command, Output};

use nice_dns_core::{model, problem};
use std::collections::BTreeMap;

use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use nice_dns_core::actions;
use nice_dns_tui::app::{App, Effect, Item, Screen};
use nice_dns_tui::ui;

fn share() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../share")
}

fn fixture(name: &str) -> String {
    std::fs::read_to_string(share().join("fixtures").join(name)).unwrap()
}

/// The program with `status` answered by fixture `name` and exit `code`.
fn tui(args: &[&str], name: &str, code: i32) -> Output {
    let f = share().join("fixtures");
    Command::new(env!("CARGO_BIN_EXE_nice-dns-tui"))
        .args(args)
        .env("NICE_DNS_GUI_STATUS_CMD", format!("sh {} {} {code}", f.join("fake-status.sh").display(), f.join(name).display()))
        .env("NO_COLOR", "1")
        .output()
        .unwrap()
}

fn frame(size: &str, name: &str, code: i32) -> Vec<String> {
    let out = tui(&["--screen", size], name, code);
    assert!(out.status.success(), "{name}: {out:?}");
    String::from_utf8(out.stdout).unwrap().lines().map(str::to_string).collect()
}

/// The words of a frame, however its lines were wrapped.
fn words(lines: &[String]) -> String {
    lines.join(" ").split_whitespace().collect::<Vec<_>>().join(" ")
}

fn now() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs()
}

/// Every status fixture with the exit `status` gives beside it and the
/// headline its screen must show.
const FIXTURES: [(&str, i32, &str); 6] = [
    ("status-installed.tsv", 0, "DNS is protected"),
    ("status-update-available.tsv", 0, "DNS is protected"),
    ("status-down.tsv", 0, "DNS is down"),
    ("status-repairing.tsv", 0, "DNS is down"),
    ("status-stale.tsv", 0, "Status is out of date"),
    ("status-not-installed.tsv", 1, "nice-dns is not installed"),
];

#[test]
fn every_fixture_has_a_headline() {
    let listed: Vec<&str> = FIXTURES.iter().map(|f| f.0).collect();
    for e in std::fs::read_dir(share().join("fixtures")).unwrap() {
        let n = e.unwrap().file_name().into_string().unwrap();
        assert!(!n.starts_with("status-") || listed.contains(&n.as_str()), "{n} is drawn by no test");
    }
    for (name, code, headline) in FIXTURES {
        let f = frame("80x24", name, code);
        assert_eq!(f.len(), 24, "{name}");
        assert!(f.iter().all(|l| l.chars().count() <= 80), "{name}: {f:#?}");
        assert!(words(&f).contains(headline), "{name}: {f:#?}");
        assert!(words(&f).contains("q quit"), "{name}: {f:#?}");
    }
}

#[test]
fn a_broken_status_shows_the_whole_card_and_the_fixing_key() {
    for (name, key) in [
        ("status-down.tsv", ", press R to restart everything"),
        ("status-repairing.tsv", ", press R to restart everything"),
        ("status-stale.tsv", ", press r to run the checks"),
    ] {
        let s = model::parse(&fixture(name)).unwrap();
        let p = problem::problem(&s, now()).unwrap();
        let w = words(&frame("80x24", name, 0));
        assert!(w.contains(&p.title), "{name}: {w}");
        assert!(w.contains(&p.meaning), "{name}: {w}");
        assert!(w.contains(key), "{name}: {w}");
    }
}

#[test]
fn a_healthy_status_shows_the_path_the_checks_the_controls_and_the_last_repair() {
    let f = frame("80x24", "status-installed.tsv", 0);
    let w = words(&f);
    for part in [
        "● This computer ── ● Pi-hole ── ● Unbound ── ● Tor ── ● Cloudflare",
        "on the Cloudflare onion route. 3 backup routes are ready.",
        "Last repair",
        "This computer 5 passing",
        "Services 6 passing",
        "Routes through Tor 4 passing",
        "Tor bridges on",
        "Check and repair automatically on",
        "Pi-hole admin localhost:8880/admin",
        "↑↓ move enter open r run checks s settings l log ? keys q quit",
    ] {
        assert!(w.contains(part), "{part}: {f:#?}");
    }
    assert!(!w.contains("different version"), "{f:#?}");
    let w = words(&frame("80x24", "status-update-available.tsv", 0));
    assert!(w.contains("A different version is available"), "{w}");
}

/// `text` with the `change` of a problems.tsv row, as core's own test reads it.
fn changed(text: &str, change: &str) -> String {
    let mut lines: Vec<String> = text.lines().map(str::to_string).collect();
    for c in change.split(" ;; ").filter(|c| !c.is_empty()) {
        let new = c.replace('|', "\t");
        let key: Vec<&str> = new.split('\t').take(2).collect();
        match lines.iter().position(|l| l.split('\t').take(2).eq(key.iter().copied())) {
            Some(i) => lines[i] = new,
            None => lines.push(new),
        }
    }
    lines.join("\n") + "\n"
}

/// Every card of the shared table fits an 80x24 screen, each word of it, and
/// the headline over it never says the opposite.
#[test]
fn every_card_fits() {
    let table = fixture("problems.tsv");
    let mut cards = 0;
    for line in table.lines().skip(1) {
        let f: Vec<&str> = line.split('\t').collect();
        let [status, change, now, title, meaning, repair, fix, _] = f[..] else { panic!("{line}") };
        let s = model::parse(&changed(&fixture(status), change)).unwrap();
        if title.is_empty() {
            continue;
        }
        cards += 1;
        let mut app = App::new(now.parse().unwrap());
        app.set_view(model::View::Installed(s));
        let w = words(&ui::text(&app, 80, 24));
        for part in [title, meaning, repair] {
            assert!(w.contains(part), "{title}: '{part}' is not in {w}");
        }
        assert_eq!(w.contains(", press "), !fix.is_empty(), "{title}: {w}");
        let works = meaning.contains("DNS works") || meaning.contains("Lookups still leave through Tor");
        assert!(!(works && w.contains("DNS is down")), "{title}: {w}");
    }
    assert!(cards >= 30, "only {cards} cards");
}

#[test]
fn a_small_terminal_gets_only_the_size_message() {
    for size in ["60x20", "79x24", "80x23", "20x5"] {
        let f = frame(size, "status-down.tsv", 0);
        let w = words(&f);
        assert!(w.contains("80x24"), "{size}: {f:#?}");
        assert!(!w.contains("DNS is down") && !w.contains("quit all"), "{size}: {f:#?}");
    }
}

#[test]
fn a_larger_terminal_shows_more_and_keeps_the_keys_at_the_bottom() {
    let f = frame("120x40", "status-down.tsv", 0);
    assert_eq!(f.len(), 40);
    assert!(f[39].contains("quit"), "{f:#?}");
    assert!(words(&f).contains("Tor bridges on"), "{f:#?}");
}

#[test]
fn an_unreadable_status_says_so() {
    let out = tui(&["--screen", "80x24"], "status-installed.tsv", 7);
    let text = String::from_utf8_lossy(&out.stdout).into_owned();
    assert!(text.contains("The status could not be read") && text.contains("status exited 7"), "{text}");
}

#[test]
fn check_says_one_line_and_the_exit_code() {
    let one = |o: &Output| String::from_utf8(o.stdout.clone()).unwrap();
    let o = tui(&["--check"], "status-installed.tsv", 0);
    assert_eq!((o.status.code(), one(&o).lines().count()), (Some(0), 1));
    let o = tui(&["--check"], "status-not-installed.tsv", 1);
    assert_eq!((o.status.code(), one(&o).lines().count()), (Some(1), 1));
    let o = tui(&["--check"], "status-installed.tsv", 7);
    assert_eq!(o.status.code(), Some(2));
    // No command anywhere: the line names the path that was looked for.
    let o = Command::new(env!("CARGO_BIN_EXE_nice-dns-tui"))
        .arg("--check")
        .env_remove("NICE_DNS_GUI_STATUS_CMD")
        .env("HOME", "/nonexistent-home")
        .env("PATH", "/nonexistent-bin")
        .env_remove("XDG_STATE_HOME")
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(1));
    assert!(one(&o).contains("/nonexistent-home/.local/bin/nice-dns"), "{o:?}");
    assert_eq!(one(&o).lines().count(), 1);
}

#[test]
fn version_and_usage() {
    let run = |a: &[&str]| Command::new(env!("CARGO_BIN_EXE_nice-dns-tui")).args(a).output().unwrap();
    assert_eq!(String::from_utf8_lossy(&run(&["--version"]).stdout).trim(), concat!("nice-dns-tui ", env!("CARGO_PKG_VERSION")));
    for bad in [&["--nope"][..], &["--screen"], &["--screen", "80"], &["--screen", "0x24"]] {
        assert_eq!(run(bad).status.code(), Some(2), "{bad:?}");
    }
}

// ------------------------------------------------- checks, settings, questions

fn press(app: &mut App, k: KeyCode) -> Effect {
    app.key(KeyEvent::new(k, KeyModifiers::NONE))
}

fn typed(app: &mut App, s: &str) -> Effect {
    s.chars().fold(Effect::None, |_, c| press(app, KeyCode::Char(c)))
}

fn app_with(fixture_name: &str, change: &str) -> App {
    let code = if fixture_name.contains("not-installed") { 1 } else { 0 };
    let mut app = App::new(1_794_251_868);
    app.set_view(model::classify(Some(code), &changed(&fixture(fixture_name), change)));
    app
}

fn shown(app: &App) -> String {
    words(&ui::text(app, 80, 24))
}

/// What the app does about a chosen action: it runs, it asks, or it tells.
fn chosen(app: &App, e: &Effect) -> Option<String> {
    match e {
        Effect::Run(id) => Some((*id).to_string()),
        _ => app.ask.as_ref().map(|a| a.id).or(app.told).map(str::to_string),
    }
}

/// Press enter on every row of every screen, as a person would.
fn sweep(make: &dyn Fn() -> App, found: &mut BTreeMap<String, Vec<String>>) {
    for open in [None, Some('s'), Some('x')] {
        let at = || {
            let mut a = make();
            match open {
                Some('x') => drop(press(&mut a, KeyCode::Enter)),
                Some(c) => drop(press(&mut a, KeyCode::Char(c))),
                None => {}
            }
            a
        };
        let screen = at().screen;
        let rows = at().items().iter().filter(|i| matches!(i, Item::Row(_))).count();
        for i in 0..rows {
            let mut a = at();
            for _ in 0..rows {
                press(&mut a, KeyCode::Up);
            }
            for _ in 0..i {
                press(&mut a, KeyCode::Down);
            }
            let e = press(&mut a, KeyCode::Enter);
            if let Some(id) = chosen(&a, &e) {
                found.entry(id).or_default().push(format!("{screen:?}"));
            }
        }
    }
}

#[test]
fn each_action_is_reachable_from_exactly_one_place() {
    let mut found: BTreeMap<String, Vec<String>> = BTreeMap::new();
    let cases = [
        ("status-installed.tsv", ""),
        ("status-installed.tsv", "install|variant|haproxy ;; install|pihole|hardened ;; bridges|mode|off ;; controller|schedule|stopped"),
        ("status-update-available.tsv", ""),
        ("status-not-installed.tsv", ""),
    ];
    for (f, c) in cases {
        sweep(&|| app_with(f, c), &mut found);
    }
    // The one action that is a key at the bottom of the screen, not a row.
    let mut a = app_with("status-installed.tsv", "");
    assert_eq!(press(&mut a, KeyCode::Char('r')), Effect::Run("health-run"));
    found.entry("health-run".into()).or_default().push("Key".into());
    for a in actions::all() {
        let mut places = found.remove(a.id).unwrap_or_default();
        places.dedup();
        assert_eq!(places.len(), 1, "{} is at {places:?}", a.id);
    }
    assert!(found.is_empty(), "no rows of actions.tsv: {found:?}");
}

#[test]
fn an_action_that_needs_confirm_asks_before_it_runs() {
    let mut asked = 0;
    for a in actions::all().iter().filter(|a| a.program.is_some()) {
        let mut app = app_with("status-installed.tsv", "");
        let e = app.choose(a.id);
        if !a.needs_confirm {
            assert_eq!(e, Effect::Run(a.id));
            continue;
        }
        asked += 1;
        assert_eq!(e, Effect::None, "{}", a.id);
        // Enter alone, pressed once too often, starts nothing.
        assert_eq!(press(&mut app, KeyCode::Enter), Effect::None, "{}", a.id);
        assert!(app.ask.is_some(), "{}", a.id);
        assert_eq!(press(&mut app, KeyCode::Esc), Effect::None);
        assert!(app.ask.is_none(), "{}: esc leaves the question", a.id);
        app.choose(a.id);
        let yes = if a.id == "uninstall" {
            typed(&mut app, "uninstall");
            press(&mut app, KeyCode::Enter)
        } else {
            press(&mut app, KeyCode::Char('y'))
        };
        assert_eq!(yes, Effect::Run(a.id));
        assert!(app.ask.is_none());
    }
    assert!(asked >= 7, "{asked}");
}

#[test]
fn uninstall_needs_the_typed_word() {
    let mut app = app_with("status-installed.tsv", "");
    app.choose("uninstall");
    assert!(shown(&app).contains("Type uninstall to go ahead"), "{}", shown(&app));
    for wrong in ["y", "q", "uninstal", "uninstalll", "Uninstall"] {
        app.choose("uninstall");
        assert_eq!(typed(&mut app, wrong), Effect::None, "{wrong}");
        assert_eq!(press(&mut app, KeyCode::Enter), Effect::None, "{wrong}");
        assert!(app.ask.is_some(), "{wrong}");
        press(&mut app, KeyCode::Esc);
    }
    app.choose("uninstall");
    typed(&mut app, "uninstallx");
    press(&mut app, KeyCode::Backspace);
    assert_eq!(press(&mut app, KeyCode::Enter), Effect::Run("uninstall"));
}

#[test]
fn the_checks_are_grouped_as_in_the_table_with_their_raw_reasons() {
    for name in ["status-installed.tsv", "status-down.tsv"] {
        let mut app = app_with(name, "");
        press(&mut app, KeyCode::Enter);
        if app.screen != Screen::Checks {
            panic!("enter on the first row opens {:?}", app.screen);
        }
        let all = words(&ui::text(&app, 80, 120));
        for t in ["This computer", "Services", "Routes through Tor"] {
            assert!(all.contains(t), "{t}: {all}");
        }
        for o in &app.status().unwrap().obs {
            assert!(all.contains(&words(std::slice::from_ref(&o.reason))), "{}: {all}", o.name);
        }
        // Every row can be brought into sight at 80x24.
        let rows = app.items().iter().filter(|i| matches!(i, Item::Row(_))).count();
        for _ in 0..rows {
            assert!(shown(&app).contains('›'), "{}", shown(&app));
            press(&mut app, KeyCode::Down);
        }
        press(&mut app, KeyCode::Esc);
        assert_eq!(app.screen, Screen::Status);
    }
}

#[test]
fn enter_on_a_group_opens_the_checks_at_that_group() {
    let mut app = app_with("status-installed.tsv", "");
    press(&mut app, KeyCode::Down);
    press(&mut app, KeyCode::Down);
    press(&mut app, KeyCode::Enter);
    let f = ui::text(&app, 80, 24);
    assert!(f.iter().any(|l| l.starts_with(" › ") && l.contains("Cloudflare onion")), "{f:#?}");
}

#[test]
fn the_settings_say_what_runs_and_the_update_check_has_no_switch() {
    let mut app = app_with("status-installed.tsv", "");
    press(&mut app, KeyCode::Char('s'));
    let w = words(&ui::text(&app, 80, 40));
    for part in [
        "Tor proxy socat",
        "Pi-hole image standard",
        "Check for an update",
        "twice a day",
        "Restart the stack",
        "Reinstall the stack",
        "Uninstall nice-dns",
    ] {
        assert!(w.contains(part), "{part}: {w}");
    }
    let mut app = app_with("status-update-available.tsv", "");
    press(&mut app, KeyCode::Char('s'));
    let w = words(&ui::text(&app, 80, 40));
    assert!(w.contains("A different version is available") && !w.contains("newer"), "{w}");
    // A choice the status cannot name is not offered a guess.
    let mut app = app_with("status-installed.tsv", "install|variant|other");
    press(&mut app, KeyCode::Char('s'));
    assert!(words(&ui::text(&app, 80, 40)).contains("Tor proxy unknown"));
    assert_eq!(press(&mut app, KeyCode::Enter), Effect::None);
    assert!(app.ask.is_none());
}

#[test]
fn the_card_s_key_starts_the_fix_and_only_with_a_card() {
    let mut app = app_with("status-down.tsv", "");
    assert_eq!(press(&mut app, KeyCode::Char('R')), Effect::Run("restart"));
    let mut app = app_with("status-installed.tsv", "");
    assert_eq!(press(&mut app, KeyCode::Char('R')), Effect::None);
    let mut app = app_with("status-stale.tsv", "controller|schedule|stopped");
    assert_eq!(press(&mut app, KeyCode::Char('c')), Effect::Run("health-start"));
}

#[test]
fn the_admin_page_and_the_password_are_told_not_opened() {
    let mut app = app_with("status-installed.tsv", "");
    assert_eq!(app.choose("open-admin"), Effect::None);
    let w = shown(&app);
    assert!(w.contains("http://localhost:8880/admin") && w.contains("ssh -L 8880:localhost:8880"), "{w}");
    press(&mut app, KeyCode::Esc);
    app.choose("show-password-path");
    let w = shown(&app).replace(' ', "");
    assert!(w.contains("secrets/pihole/pihole_webpassword"), "{w}");
    press(&mut app, KeyCode::Esc);
    assert!(app.told.is_none());
}

#[test]
fn a_question_mark_lists_the_keys() {
    let mut app = app_with("status-down.tsv", "");
    press(&mut app, KeyCode::Char('?'));
    let w = shown(&app);
    for k in ["enter", "esc", "run checks", "settings", "output of the last action", "restart everything", "quit"] {
        assert!(w.contains(k), "{k}: {w}");
    }
    press(&mut app, KeyCode::Esc);
    assert_eq!(app.screen, Screen::Status);
}

/// No screen, question or notice cuts a word off at 80x24.
#[test]
fn questions_fit() {
    for a in actions::all() {
        let mut app = app_with("status-update-available.tsv", "");
        app.choose(a.id);
        if let Some(q) = &app.ask {
            let w = shown(&app);
            assert!(w.contains(&q.title) && w.contains(&words(std::slice::from_ref(&q.body))), "{}: {w}", a.id);
        }
    }
}

/// A new reading may add or remove rows above the selected one. The selection
/// stays on its row, or goes to the first one when its row is gone.
#[test]
fn a_new_reading_does_not_move_the_selection_to_another_row() {
    let view = |name: &str| model::classify(Some(0), &fixture(name));
    let to = |a: &mut App, row: &str| {
        for _ in 0..40 {
            if ui::text(a, 80, 60).iter().any(|l| l.starts_with(" › ") && l.contains(row)) {
                return;
            }
            press(a, KeyCode::Down);
        }
        panic!("no row {row}");
    };
    let selected = |a: &App, row: &str| ui::text(a, 80, 60).iter().any(|l| l.starts_with(" › ") && l.contains(row));
    let mut app = app_with("status-installed.tsv", "");
    for row in ["Tor bridges", "Check and repair automatically"] {
        to(&mut app, row);
        for f in ["status-down.tsv", "status-installed.tsv"] {
            app.set_view(view(f));
            assert!(selected(&app, row), "{row} after {f}: {:#?}", ui::text(&app, 80, 60));
        }
        // The same while another screen is open.
        press(&mut app, KeyCode::Char('?'));
        app.set_view(view("status-down.tsv"));
        press(&mut app, KeyCode::Esc);
        assert!(selected(&app, row), "{row} after another screen");
        app.set_view(view("status-installed.tsv"));
        for _ in 0..40 {
            press(&mut app, KeyCode::Up);
        }
    }
    press(&mut app, KeyCode::Char('s'));
    to(&mut app, "Reinstall the stack");
    app.set_view(view("status-update-available.tsv"));
    assert!(selected(&app, "Reinstall the stack"));
    for _ in 0..40 {
        press(&mut app, KeyCode::Up);
    }
    to(&mut app, "Install the different version");
    app.set_view(view("status-installed.tsv"));
    assert!(selected(&app, "Tor proxy"), "its row is gone: {:#?}", ui::text(&app, 80, 60));
}

#[test]
fn the_card_s_key_works_only_where_it_is_shown() {
    for (open, works) in [(None, true), (Some('?'), true), (Some('s'), false), (Some('l'), false)] {
        let mut app = app_with("status-down.tsv", "");
        if let Some(c) = open {
            press(&mut app, KeyCode::Char(c));
        }
        let want = if works { Effect::Run("restart") } else { Effect::None };
        assert_eq!(press(&mut app, KeyCode::Char('R')), want, "{open:?}");
    }
}
