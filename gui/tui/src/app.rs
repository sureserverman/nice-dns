//! What the terminal UI knows and what a key does. No drawing (`ui`) and no
//! terminal calls, so the tests drive it as a person would.

use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use nice_dns_core::actions;
use nice_dns_core::level::{self, GroupKind, Level, Severity, Tint};
use nice_dns_core::model::{Status, View};
use nice_dns_core::problem::{self, Problem};
use nice_dns_core::runner::{Event, Stream};
use nice_dns_core::steps::{self, Step};
use nice_dns_core::words::{self, Selector};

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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Screen {
    Status,
    Checks,
    Settings,
    /// An action while it runs, then its result.
    Running,
    /// The output of the last action.
    Log,
    Help,
}

/// What enter does on a row.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Target {
    /// The checks, at this group.
    Checks(GroupKind),
    /// A row of `gui/share/actions.tsv`.
    Act(&'static str),
    Nothing,
}

/// A question that must be answered before an action runs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ask {
    pub id: &'static str,
    pub title: String,
    pub body: String,
    /// What was typed so far, for the one action that wants its name typed.
    pub typed: Option<String>,
}

/// The question that stops the running action; no row of the table.
const STOP: &str = "stop";

/// The steps an install names (`docs/cli-contract.md`), so that the ones to
/// come can be shown before it reaches them.
const INSTALL_STEPS: [&str; 4] =
    ["Prepare the new images", "Replace the running stack", "Wait for Tor to connect", "Confirm that DNS answers"];

/// The most lines of output kept.
const KEEP: usize = 5000;

/// The action that runs, or the last one that did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Run {
    pub id: &'static str,
    since: u64,
    /// The title of every step so far known, and which one is current.
    pub steps: Vec<String>,
    pub step: usize,
    /// The step that puts the earlier stack back, once it began.
    pub rollback: Option<String>,
    pub lines: Vec<(Stream, String)>,
    /// What the child asks on its terminal.
    pub prompt: Option<String>,
    /// How it ended, and when.
    pub end: Option<(Event, u64)>,
    /// Its result was read: esc on the output no longer goes back to it.
    left: bool,
}

impl Run {
    pub fn took(&self, now: u64) -> u64 {
        self.end.as_ref().map_or(now, |e| e.1).saturating_sub(self.since)
    }

    /// The last line it printed on `s`.
    pub fn last(&self, s: Stream) -> Option<&str> {
        self.lines.iter().rev().find(|l| l.0 == s && !l.1.trim().is_empty()).map(|l| l.1.trim())
    }

    fn enter_step(&mut self, s: Step) {
        let (Some(n), Some(of)) = (s.number, s.total) else {
            self.rollback = Some(s.title);
            return;
        };
        let (n, of) = (n as usize, (of as usize).min(20));
        if self.steps.len() != of {
            self.steps = if of == INSTALL_STEPS.len() { INSTALL_STEPS.map(String::from).to_vec() } else { vec!["…".into(); of] };
        }
        if let Some(t) = self.steps.get_mut(n - 1) {
            *t = s.title;
            self.step = n;
        }
    }
}

/// `line` as it can be drawn: what a carriage return overwrote, escape
/// sequences and control characters are left out.
fn clean(line: &str) -> String {
    let line = line.trim_end_matches('\r');
    let line = line.rsplit('\r').next().unwrap_or(line);
    let mut out = String::with_capacity(line.len());
    let mut c = line.chars().peekable();
    while let Some(ch) = c.next() {
        match ch {
            '\u{1b}' => {
                // CSI: up to its final letter. Any other sequence: two characters.
                if c.next() == Some('[') {
                    while c.next().is_some_and(|x| !('@'..='~').contains(&x)) {}
                }
            }
            '\t' => out.push(' '),
            ch if ch.is_control() => {}
            ch => out.push(ch),
        }
    }
    out
}

/// The word that must be typed to uninstall.
const TYPED: &str = "uninstall";

/// One line of a list. Only a row can be selected.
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
    pub target: Target,
}

fn row(name: &str, value: impl Into<String>, target: Target) -> Item {
    Item::Row(Row { sign: None, name: name.into(), value: value.into(), tint: Tint::Neutral, target })
}

/// What the caller has to do after a key.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Effect {
    None,
    Quit,
    /// Run this row of `gui/share/actions.tsv`; every question was answered.
    Run(&'static str),
    /// Give these bytes to the running action's terminal. Keep them nowhere.
    Type(Vec<u8>),
}

#[derive(Debug)]
pub struct App {
    pub now: u64,
    pub page: Page,
    pub screen: Screen,
    /// Which of the list's rows is selected.
    pub cursor: usize,
    /// The row selected on the status screen, while another one is open.
    home: Option<String>,
    pub ask: Option<Ask>,
    /// The action that runs nothing here and says something instead:
    /// `open-admin` or `show-password-path`.
    pub told: Option<&'static str>,
    pub run: Option<Run>,
    /// How far the output is scrolled up from its end.
    pub scroll: usize,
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
        App {
            now,
            page: Page::Loading,
            screen: Screen::Status,
            cursor: 0,
            home: None,
            ask: None,
            told: None,
            run: None,
            scroll: 0,
            color: true,
        }
    }

    pub fn set_view(&mut self, v: View) {
        let row = self.selected().map(|r| r.name);
        self.page = Page::Read(v);
        self.select(row.as_deref());
    }

    /// The selected row of the list on screen.
    fn selected(&self) -> Option<Row> {
        self.items().into_iter().filter_map(|i| if let Item::Row(r) = i { Some(r) } else { None }).nth(self.cursor)
    }

    /// Select the row `name`, by its name and not its place: a new reading adds
    /// and removes rows, and enter must not meet another one. The first row
    /// when it is gone.
    fn select(&mut self, name: Option<&str>) {
        let mut rows = self.items().into_iter().filter_map(|i| if let Item::Row(r) = i { Some(r.name) } else { None });
        self.cursor = rows.position(|r| Some(r.as_str()) == name).unwrap_or(0);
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
        match (self.screen, &self.page, self.status()) {
            (Screen::Status, _, Some(s)) => self.status_items(s),
            (Screen::Status, Page::Read(View::NotInstalled { .. }), _) => vec![row("Install nice-dns", "", Target::Act("install"))],
            (Screen::Checks, _, Some(s)) => checks_items(s),
            (Screen::Settings, _, Some(s)) => self.settings_items(s),
            _ => Vec::new(),
        }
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
                out.push(Item::Row(Row {
                    sign: Some(tint),
                    name: c.name.clone(),
                    value: value.into(),
                    tint,
                    target: Target::Checks(group_of(s, &c.id)),
                }));
                out.push(Item::Detail(c.reason.clone()));
            }
        }
        let groups = level::groups(s);
        if groups.is_empty() {
            out.push(Item::Detail(level::checks_title(s)));
        }
        for g in groups {
            let tint = severity_tint(g.worst);
            out.push(Item::Row(Row { sign: Some(tint), name: g.title.into(), value: g.summary, tint, target: Target::Checks(g.kind) }));
        }
        for u in &s.unreadable {
            out.push(Item::Detail(format!("Could not read {}: {}", u.group, u.reason)));
        }
        out.push(Item::Blank);
        out.push(Item::Heading("Controls".into()));
        let unknown = || "unknown".to_string();
        let (bridges, to) = match s.bridges.mode.as_deref() {
            Some("on") => ("on".into(), Target::Act("bridges-off")),
            Some("off") => ("off".into(), Target::Act("bridges-on")),
            _ => (unknown(), Target::Nothing),
        };
        out.push(row("Tor bridges", bridges, to));
        let (auto, to) = match s.controller.schedule.as_deref() {
            Some("loaded") => ("on".into(), Target::Act("health-stop")),
            Some("stopped") => ("off".into(), Target::Act("health-start")),
            _ => (unknown(), Target::Nothing),
        };
        out.push(row("Check and repair automatically", auto, to));
        let url = s.admin.url.as_deref().map_or_else(unknown, |u| u.split_once("://").map_or(u, |(_, r)| r).to_string());
        out.push(row("Pi-hole admin", url, Target::Act("open-admin")));
        out
    }

    fn settings_items(&self, s: &Status) -> Vec<Item> {
        let choice = |sel: Selector| {
            // The other choice than the installed one; unknown offers none.
            let (value, to) = match sel.installed {
                Some(i) => (sel.choices[i], Target::Act(sel.actions[1 - i])),
                None => ("unknown", Target::Nothing),
            };
            [row(sel.title, value, to), Item::Detail(sel.subtitle.into())]
        };
        let mut out = vec![Item::Heading("What runs".into())];
        out.extend(choice(words::selector(words::PROXY, &s.install.variant)));
        out.extend(choice(words::selector(words::PIHOLE, &s.install.pihole)));
        out.extend([Item::Blank, Item::Heading("Version".into())]);
        let u = level::update_row(s, self.now);
        let available = u.button == "update";
        if available {
            out.push(row("Install the different version", "", Target::Act("update")));
        }
        out.push(row("Check for an update", if available { "" } else { u.title }, Target::Act("update-check")));
        // DEC-023: a different version, which need not be a newer one.
        let lead = if available { "A different version is available. " } else { "" };
        let auto = if s.update.auto.as_deref() == Some("stopped") || u.subtitle.contains("twice a day") {
            ""
        } else {
            " nice-dns checks twice a day."
        };
        out.push(Item::Detail(format!("{lead}{}{auto}", u.subtitle).trim().into()));
        out.extend([Item::Blank, Item::Heading("This install".into())]);
        for id in ["restart", "reinstall", "show-password-path", "uninstall"] {
            out.push(row(actions::lookup(id).map_or(id, |a| a.label), "", Target::Act(id)));
        }
        out
    }

    fn open(&mut self, to: Screen) {
        if self.screen == Screen::Status {
            self.home = self.selected().map(|r| r.name);
        }
        self.screen = to;
        self.cursor = 0;
    }

    fn back(&mut self) {
        if self.screen == Screen::Log && self.run.as_ref().is_some_and(|r| !r.left) {
            self.screen = Screen::Running;
            return;
        }
        if let (Screen::Running, Some(r)) = (self.screen, &mut self.run) {
            r.left = true;
        }
        if self.screen != Screen::Status {
            self.screen = Screen::Status;
            let home = self.home.take();
            self.select(home.as_deref());
        }
    }

    /// An action that has not ended yet.
    pub fn running(&self) -> bool {
        self.run.as_ref().is_some_and(|r| r.end.is_none())
    }

    /// The action `id` has been started.
    pub fn started(&mut self, id: &'static str) {
        self.open(Screen::Running);
        self.scroll = 0;
        self.run = Some(Run {
            id,
            since: self.now,
            steps: Vec::new(),
            step: 0,
            rollback: None,
            lines: Vec::new(),
            prompt: None,
            end: None,
            left: false,
        });
    }

    /// What the running action said, or how it ended.
    pub fn event(&mut self, e: Event) {
        let Some(r) = &mut self.run else { return };
        match e {
            Event::Line(s, l) => {
                let l = clean(&l);
                if let Some(step) = steps::parse(&l).filter(|_| s == Stream::Stdout) {
                    r.enter_step(step);
                }
                if r.lines.len() == KEEP {
                    r.lines.remove(0);
                }
                r.lines.push((s, l));
            }
            end => {
                r.end = Some((end, self.now));
                r.prompt = None;
                self.ask.take_if(|a| a.id == STOP);
                // Its output is the answer.
                if r.id == "failures" && self.screen == Screen::Running {
                    self.screen = Screen::Log;
                }
            }
        }
    }

    pub fn set_prompt(&mut self, p: Option<String>) {
        if let Some(r) = self.run.as_mut().filter(|r| r.end.is_none()) {
            let p = p.map(|p| clean(&p));
            // A question shows itself: over the output nobody would see it.
            if p.is_some() && r.prompt.is_none() && self.screen == Screen::Log {
                self.screen = Screen::Running;
            }
            r.prompt = p;
        }
    }

    /// The action `id` was picked: ask, tell, or have it run.
    pub fn choose(&mut self, id: &'static str) -> Effect {
        let Some(a) = actions::lookup(id) else { return Effect::None };
        if a.program.is_none() {
            self.told = Some(id);
        } else if a.needs_confirm {
            self.ask = Some(self.question(id));
        } else {
            return Effect::Run(id);
        }
        Effect::None
    }

    fn question(&self, id: &'static str) -> Ask {
        let commit = self.status().and_then(|s| s.update.remote_commit.as_deref()).map(level::short);
        let (title, body): (String, String) = match id {
            "uninstall" => (
                "Uninstall nice-dns?".into(),
                "This removes the stack and what it keeps (Tor state, the Pi-hole lists, the admin password) and the nice-dns command, and gives DNS back to the system.".into(),
            ),
            "reinstall" => (
                "Reinstall nice-dns?".into(),
                "The recorded choices are kept. The new stack is prepared first; the running one is replaced only when it is ready, and comes back if anything fails.".into(),
            ),
            "update" => (
                "Install the different version?".into(),
                format!(
                    "The branch's {} is installed like a reinstall, with the recorded choices. The stack restarts.",
                    commit.map_or("current commit".into(), |c| format!("commit {c}"))
                ),
            ),
            _ => match words::selector_for(id) {
                Some((sel, i)) => (
                    format!("Switch {} to {}?", sel.subject, sel.choices[i]),
                    "The stack is rebuilt from the kept source. This takes a few minutes and DNS stops briefly. The running stack stays if anything fails.".into(),
                ),
                None => (format!("{}?", actions::lookup(id).map_or(id, |a| a.label)), String::new()),
            },
        };
        Ask { id, title, body, typed: (id == "uninstall").then(String::new) }
    }

    /// What `open-admin` and `show-password-path` say: a title and lines.
    pub fn told_text(&self) -> Option<(&'static str, Vec<String>)> {
        let admin = &self.status()?.admin;
        Some(match self.told? {
            "open-admin" => (
                "The Pi-hole admin page",
                match &admin.url {
                    Some(u) => {
                        let host = u.split_once("://").map_or(u.as_str(), |(_, r)| r).split('/').next().unwrap_or_default();
                        let port = host.rsplit_once(':').map_or("80", |(_, p)| p);
                        vec![
                            format!("On this computer, open {u} in a browser."),
                            format!("From another computer, first run there: ssh -L {port}:localhost:{port} <this computer>"),
                            "Then open the same address there. The password is under Settings.".into(),
                        ]
                    }
                    None => vec!["The status names no admin page.".into()],
                },
            ),
            _ => (
                "The Pi-hole admin password",
                match &admin.password_path {
                    Some(p) => vec!["It is in this file:".into(), p.clone()],
                    None => vec!["The status names no password file.".into()],
                },
            ),
        })
    }

    fn answer(&mut self, k: KeyCode) -> Effect {
        let Some(ask) = &mut self.ask else { return Effect::None };
        let yes = match (&mut ask.typed, k) {
            (_, KeyCode::Esc) => {
                self.ask = None;
                return Effect::None;
            }
            (Some(t), KeyCode::Char(c)) => {
                t.push(c);
                false
            }
            (Some(t), KeyCode::Backspace) => {
                t.pop();
                false
            }
            (Some(t), KeyCode::Enter) => t == TYPED,
            (None, KeyCode::Char('n')) => {
                self.ask = None;
                return Effect::None;
            }
            // Not enter: the press that opened the question must not answer it.
            (None, KeyCode::Char('y')) => true,
            _ => false,
        };
        if !yes {
            return Effect::None;
        }
        match self.ask.take() {
            // Ctrl-C on its own terminal, as a person at it would press.
            Some(a) if a.id == STOP => Effect::Type(vec![3]),
            Some(a) => Effect::Run(a.id),
            None => Effect::None,
        }
    }

    /// A key while an action runs.
    fn key_running(&mut self, k: KeyEvent) -> Effect {
        let ctrl = k.modifiers.contains(KeyModifiers::CONTROL);
        let asked = self.screen == Screen::Running && self.run.as_ref().is_some_and(|r| r.prompt.is_some());
        match k.code {
            KeyCode::Char('c') if ctrl => self.ask_stop(),
            // An answer to the child's question: every letter is its.
            KeyCode::Char('u') if asked && ctrl => return Effect::Type(vec![0x15]),
            KeyCode::Char(c) if asked && !ctrl => return Effect::Type(c.to_string().into_bytes()),
            KeyCode::Enter if asked => return Effect::Type(vec![b'\r']),
            KeyCode::Backspace if asked => return Effect::Type(vec![0x7f]),
            // What some terminals send for it.
            KeyCode::Char('h') if asked && ctrl => return Effect::Type(vec![0x7f]),
            KeyCode::Char('q') => self.ask_stop(),
            KeyCode::Char('l') if self.screen == Screen::Running => self.screen = Screen::Log,
            KeyCode::Char('l') | KeyCode::Esc | KeyCode::Left => self.screen = Screen::Running,
            _ => self.scroll_log(k.code),
        }
        Effect::None
    }

    fn ask_stop(&mut self) {
        self.ask = Some(Ask {
            id: STOP,
            title: "Stop it?".into(),
            body: "An install that is stopped puts the earlier setup back. To leave without stopping it, close this terminal or disconnect: it goes on to its end.".into(),
            typed: None,
        });
    }

    fn scroll_log(&mut self, k: KeyCode) {
        let page = 10;
        self.scroll = match k {
            KeyCode::Up | KeyCode::Char('k') => self.scroll + 1,
            KeyCode::PageUp => self.scroll + page,
            KeyCode::Down | KeyCode::Char('j') => self.scroll.saturating_sub(1),
            KeyCode::PageDown => self.scroll.saturating_sub(page),
            _ => self.scroll,
        }
        .min(self.run.as_ref().map_or(0, |r| r.lines.len()));
    }

    pub fn key(&mut self, k: KeyEvent) -> Effect {
        if self.ask.is_some() && k.modifiers.is_empty() | (k.modifiers == KeyModifiers::SHIFT) {
            return self.answer(k.code);
        }
        if self.running() {
            return self.key_running(k);
        }
        if k.modifiers.contains(KeyModifiers::CONTROL) {
            return if k.code == KeyCode::Char('c') { Effect::Quit } else { Effect::None };
        }
        if self.told.is_some() {
            if matches!(k.code, KeyCode::Esc | KeyCode::Enter | KeyCode::Char('q')) {
                self.told = None;
            }
            return Effect::None;
        }
        let installed = self.status().is_some();
        match k.code {
            KeyCode::Char('q') => return Effect::Quit,
            KeyCode::Esc | KeyCode::Left => self.back(),
            KeyCode::Enter if self.screen == Screen::Running => self.back(),
            KeyCode::Up | KeyCode::Down | KeyCode::PageUp | KeyCode::PageDown | KeyCode::Char('j' | 'k') if self.screen == Screen::Log => {
                self.scroll_log(k.code)
            }
            KeyCode::Up | KeyCode::Char('k') => self.cursor = self.cursor.saturating_sub(1),
            KeyCode::Down | KeyCode::Char('j') => self.cursor = (self.cursor + 1).min(self.rows().saturating_sub(1)),
            KeyCode::Char('l') => {
                self.scroll = 0;
                self.open(Screen::Log);
            }
            KeyCode::Char('?') => self.open(Screen::Help),
            KeyCode::Char('s') if installed => self.open(Screen::Settings),
            KeyCode::Char('r') if installed => return Effect::Run("health-run"),
            KeyCode::Char(c) if matches!(self.screen, Screen::Status | Screen::Help) => {
                // The card's own key, where it is shown.
                if let Some(id) = self.problem().and_then(|p| p.fix).filter(|id| fix_key(id).is_some_and(|f| f.0 == c)) {
                    return self.choose(id);
                }
            }
            KeyCode::Enter => return self.enter(),
            _ => {}
        }
        Effect::None
    }

    fn enter(&mut self) -> Effect {
        match self.selected().map(|r| r.target) {
            Some(Target::Act(id)) => return self.choose(id),
            Some(Target::Checks(g)) => {
                let first = self.status().map_or(0, |s| level::groups(s).iter().take_while(|x| x.kind != g).map(|x| x.rows.len()).sum());
                self.open(Screen::Checks);
                self.cursor = first;
            }
            Some(Target::Nothing) | None => {}
        }
        Effect::None
    }
}

fn group_of(s: &Status, id: &str) -> GroupKind {
    level::groups(s).iter().find(|g| g.rows.iter().any(|r| r.id == id)).map_or(GroupKind::Other, |g| g.kind)
}

/// Every check in its group, each with the controller's own words.
fn checks_items(s: &Status) -> Vec<Item> {
    let mut out = Vec::new();
    for g in level::groups(s) {
        out.push(Item::Heading(format!("{} · {}", g.title, g.summary)));
        for r in g.rows {
            let how = match (r.failing, r.severity) {
                (true, _) => "failing",
                (false, Severity::Healthy) => "passing",
                (false, _) => "unclear",
            };
            // The value of a route is its time; the others' is in the reason.
            let time = if r.id.starts_with("route:") && !r.failing { format!(", {}", r.value) } else { String::new() };
            let used = if r.in_use { ", in use" } else { "" };
            let tint = severity_tint(r.severity);
            out.push(Item::Row(Row { sign: Some(tint), name: r.name, value: format!("{how}{time}{used}"), tint, target: Target::Nothing }));
            out.push(Item::Detail(r.reason));
        }
        out.push(Item::Blank);
    }
    out.push(Item::Heading("History".into()));
    out.push(row("Show recent failures", "", Target::Act("failures")));
    out
}
