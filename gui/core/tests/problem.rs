//! The problem card against `gui/share/fixtures/problems.tsv`, the expected
//! text the Swift kit is held to as well (KitCheck). `change` alters the
//! fixture first: rows joined by ` ;; `, their fields by `|`; a row replaces
//! the one with its first two fields, or goes to the end.

use std::path::Path;

use nice_dns_core::problem::problem;
use nice_dns_core::{level, model};

fn read(name: &str) -> String {
    let p = Path::new(env!("CARGO_MANIFEST_DIR")).join("../share/fixtures").join(name);
    std::fs::read_to_string(&p).unwrap_or_else(|e| panic!("{}: {e}", p.display()))
}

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

#[test]
fn every_case_gives_the_shared_text() {
    let table = read("problems.tsv");
    let mut wrong = Vec::new();
    for (i, line) in table.lines().enumerate().skip(1) {
        let f: Vec<&str> = line.split('\t').collect();
        assert_eq!(f.len(), 8, "line {}", i + 1);
        let now: u64 = f[2].parse().unwrap();
        let s = model::parse(&changed(&read(f[0]), f[1])).unwrap();
        let got = match problem(&s, now) {
            None => [const { String::new() }; 5],
            Some(p) => [
                p.title.clone(),
                p.meaning.clone(),
                p.repair.as_ref().map(|r| r.line(now)).unwrap_or_default(),
                p.fix.unwrap_or_default().to_string(),
                p.step.map(|n| n.id().to_string()).unwrap_or_default(),
            ],
        };
        if got[..] != f[3..] {
            wrong.push(format!("line {}: {} {}\n  want {:?}\n  got  {got:?}", i + 1, f[0], f[1], &f[3..]));
        }
        // The header and the card never disagree about whether all is well.
        let fine = matches!(level::level(&s), level::Level::Ok | level::Level::Waiting) || s.install.installed == Some(false);
        assert_eq!(problem(&s, now).is_none(), fine, "line {}", i + 1);
    }
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}

#[test]
fn every_status_fixture_has_its_unchanged_case() {
    let table = read("problems.tsv");
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../share/fixtures");
    for e in std::fs::read_dir(dir).unwrap() {
        let name = e.unwrap().file_name().into_string().unwrap();
        if name.starts_with("status-") && name.ends_with(".tsv") {
            assert!(table.lines().any(|l| l.starts_with(&format!("{name}\t\t"))), "{name} is not in problems.tsv");
        }
    }
}
