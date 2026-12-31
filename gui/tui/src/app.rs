//! What the terminal UI knows and what a key does. No drawing (`ui`) and no
//! terminal calls, so the tests drive it as a person would.

use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use nice_dns_core::level::{self, Level, Severity, Tint};
use nice_dns_core::model::{Status, View};
use nice_dns_core::problem::{self, Problem};

/// The size every screen is made for; a smaller terminal gets only a message.
pub const MIN: (u16, u16) = (80, 24);

/// What the last reading of the status gave.
#[expect(clippy::large_enum_variant, reason = "there is one at a time, in `App`")]
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Page {
    /// Nothing read yet.
    Loading,
    /// There is no `nice-dns` to ask; the path that was looked for.
    NoCommand(String),
    Read(View),
}

/// One line of a list. Only a row with a target can be selected.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Item {
    Heading(String),
    Blank,
    /// Text under the row above it.
    Detail(String),
    Row(Row),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Row {
    /// The sign at its start: how the check went. A control has none.
    pub sign: Option<Tint>,
    pub name: String,
    pub value: String,
    pub tint: Tint,
}

/// What the caller has to do after a key.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Effect {
    None,
    Quit,
}

#[derive(Debug)]
pub struct App {
    pub now: u64,
    pub page: Page,
    /// Which of the list's rows is selected.
    pub cursor: usize,
    /// `NO_COLOR` is not set. Signs and words say the same without it.
    pub color: bool,
}

/// The key that runs the action fixing a problem, its word at the bottom of
/// the screen and what the card says it does.
pub fn fix_key(id: &str) -> Option<(char, &'static str, &'static str)> {
    Some(match id {
        "restart" => ('R', "restart everything", "to restart everything"),
        "reinstall" => ('I', "reinstall", "to reinstall nice-dns"),
        "health-run" => ('r', "run checks", "to run the checks"),
        "health-start" => ('c', "turn checks on", "to turn the checks on"),
        "open-admin" => ('p', "Pi-hole admin", "to see where Pi-hole's settings are"),
        _ => return None,
    })
}

pub fn severity_tint(s: Severity) -> Tint {
    match s {
        Severity::Healthy => Tint::Ok,
        Severity::Attention => Tint::Attention,
        Severity::Down => Tint::Down,
    }
}

impl App {
    pub fn new(now: u64) -> App {
        App { now, page: Page::Loading, cursor: 0, color: true }
    }

    pub fn set_view(&mut self, v: View) {
        self.page = Page::Read(v);
        self.cursor = self.cursor.min(self.rows().saturating_sub(1));
    }

    /// The status of an installed stack, when the last reading gave one.
    pub fn status(&self) -> Option<&Status> {
        match &self.page {
            Page::Read(View::Installed(s) | View::Unreadable(s)) => Some(s),
            _ => None,
        }
    }

    pub fn problem(&self) -> Option<Problem> {
        problem::problem(self.status()?, self.now)
    }

    /// The level the headline says. A check that fails while the card says DNS
    /// works does not make it "down".
    pub fn level(&self) -> Option<Level> {
        let level = level::level(self.status()?);
        Some(match self.problem() {
            Some(p) if level == Level::Down && !p.down => Level::Attention,
            _ => level,
        })
    }

    pub fn items(&self) -> Vec<Item> {
        self.status().map(|s| self.status_items(s)).unwrap_or_default()
    }

    /// How many rows of the list can be selected.
    fn rows(&self) -> usize {
        self.items().iter().filter(|i| matches!(i, Item::Row(_))).count()
    }

    fn status_items(&self, s: &Status) -> Vec<Item> {
        let mut out = vec![Item::Heading("Checks".into())];
        // The check the card is about, with its raw reason.
        if let Some(p) = self.problem() {
            let bad = level::attention(s);
            if let Some(c) = bad.iter().find(|c| c.headline == p.title).or(bad.first()) {
                let value = match (c.failing, c.id.starts_with("container:") && c.headline == p.title) {
                    (true, true) => "not running",
                    (true, false) => "failing",
                    (false, _) => "unclear",
                };
                let tint = severity_tint(c.severity);
                out.push(Item::Row(Row { sign: Some(tint), name: c.name.clone(), value: value.into(), tint }));
                out.push(Item::Detail(c.reason.clone()));
            }
        }
        let groups = level::groups(s);
        if groups.is_empty() {
            out.push(Item::Detail(level::checks_title(s)));
        }
        for g in groups {
            let tint = severity_tint(g.worst);
            out.push(Item::Row(Row { sign: Some(tint), name: g.title.into(), value: g.summary, tint }));
        }
        for u in &s.unreadable {
            out.push(Item::Detail(format!("Could not read {}: {}", u.group, u.reason)));
        }
        out.push(Item::Blank);
        out.push(Item::Heading("Controls".into()));
        let control = |name: &str, value: String| Item::Row(Row { sign: None, name: name.into(), value, tint: Tint::Neutral });
        let unknown = || "unknown".to_string();
        out.push(control("Tor bridges", s.bridges.mode.clone().unwrap_or_else(unknown)));
        let auto = match s.controller.schedule.as_deref() {
            Some("loaded") => "on".into(),
            Some("stopped") => "off".into(),
            _ => unknown(),
        };
        out.push(control("Check and repair automatically", auto));
        let url = s.admin.url.as_deref().map_or_else(unknown, |u| u.split_once("://").map_or(u, |(_, r)| r).to_string());
        out.push(control("Pi-hole admin", url));
        out
    }

    pub fn key(&mut self, k: KeyEvent) -> Effect {
        match k.code {
            KeyCode::Char('c') if k.modifiers.contains(KeyModifiers::CONTROL) => return Effect::Quit,
            KeyCode::Char('q') => return Effect::Quit,
            KeyCode::Up | KeyCode::Char('k') => self.cursor = self.cursor.saturating_sub(1),
            KeyCode::Down | KeyCode::Char('j') => self.cursor = (self.cursor + 1).min(self.rows().saturating_sub(1)),
            _ => {}
        }
        Effect::None
    }
}
