//! The screens at 80x24, drawn by the built program from the shared status
//! fixtures (`--screen <columns>x<rows>`).

use std::path::PathBuf;
use std::process::{Command, Output};

use nice_dns_core::{model, problem};
use nice_dns_tui::{app::App, ui};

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
        "↑↓ move enter open r run checks s settings l log q quit",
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
