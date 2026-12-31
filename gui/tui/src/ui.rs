//! Drawing: `App` to the lines of one frame (mockups T-Status, T-Problem).
//! Colour is never the only signal: every state also has its sign and words.

use nice_dns_core::level::{self, Level, NodeState, Tint};
use nice_dns_core::model::{Moment, Status, View};
use nice_dns_core::runner::Stream;
use nice_dns_core::words;
use ratatui::backend::TestBackend;
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::Paragraph;
use ratatui::{Frame, Terminal};

use crate::app::{fix_key, App, Item, Page, Row, Run, Screen, MIN};

/// The columns of a row's value.
const VALUE: usize = 22;

pub fn draw(f: &mut Frame<'_>, app: &App) {
    let a = f.area();
    f.render_widget(Paragraph::new(lines(app, a.width, a.height)), a);
}

/// One frame as text, a line per row of the terminal.
pub fn text(app: &App, width: u16, height: u16) -> Vec<String> {
    let mut t = Terminal::new(TestBackend::new(width, height)).expect("a test backend never fails");
    t.draw(|f| draw(f, app)).expect("a test backend never fails");
    let b = t.backend().buffer();
    (0..height).map(|y| (0..width).map(|x| b[(x, y)].symbol()).collect::<String>().trim_end().to_string()).collect()
}

/// `s` in lines of at most `width` characters, broken at spaces; a longer
/// word is broken where it must be.
fn wrap(s: &str, width: usize) -> Vec<String> {
    let width = width.max(1);
    let mut out: Vec<String> = Vec::new();
    let mut line = String::new();
    let mut len = 0;
    for word in s.split_whitespace() {
        let mut word: Vec<char> = word.chars().collect();
        if len > 0 && len + 1 + word.len() > width {
            out.push(std::mem::take(&mut line));
            len = 0;
        }
        while word.len() > width {
            out.push(word.drain(..width).collect());
        }
        if len > 0 {
            line.push(' ');
            len += 1;
        }
        len += word.len();
        line.extend(word);
    }
    if !line.is_empty() {
        out.push(line);
    }
    out
}

/// The keys that work everywhere but in a question.
const HELP: [(&str, &str); 8] = [
    ("↑ ↓", "move (also k and j)"),
    ("enter", "open or run the selected row"),
    ("esc", "go back"),
    ("r", "run checks now"),
    ("s", "settings"),
    ("l", "output of the last action"),
    ("?", "this list"),
    ("q", "quit"),
];

struct Pen {
    color: bool,
    width: usize,
}

impl Pen {
    fn tint(&self, t: Tint) -> Style {
        let c = match t {
            Tint::Ok => Color::Green,
            Tint::Attention => Color::Yellow,
            Tint::Down => Color::Red,
            Tint::Neutral => return Style::new(),
        };
        if self.color {
            Style::new().fg(c)
        } else {
            Style::new()
        }
    }

    fn key(&self) -> Style {
        let s = Style::new().add_modifier(Modifier::BOLD);
        if self.color {
            s.fg(Color::Cyan)
        } else {
            s
        }
    }

    fn rule(&self) -> Line<'static> {
        Line::styled("─".repeat(self.width), Style::new().add_modifier(Modifier::DIM))
    }

    /// `s` under a two-column margin, wrapped.
    fn para(&self, s: &str) -> Vec<Line<'static>> {
        self.para_in(s, 2)
    }

    fn para_in(&self, s: &str, margin: usize) -> Vec<Line<'static>> {
        wrap(s, self.width.saturating_sub(margin)).into_iter().map(|l| Line::raw(format!("{}{l}", " ".repeat(margin)))).collect()
    }

    fn headline(&self, t: Tint, s: &str) -> Line<'static> {
        Line::styled(format!("{} {s}", sign(t)), self.tint(t).add_modifier(Modifier::BOLD))
    }

    fn headline_plain(&self, s: &str) -> Line<'static> {
        Line::styled(s.to_string(), Style::new().add_modifier(Modifier::BOLD))
    }

    /// The keys at the bottom: a key, then what it does.
    fn keys(&self, keys: &[(String, &str)]) -> Line<'static> {
        let mut spans = Vec::new();
        for (i, (k, what)) in keys.iter().enumerate() {
            if i > 0 {
                spans.push(Span::raw("   "));
            }
            spans.push(Span::styled(k.clone(), self.key()));
            spans.push(Span::raw(format!(" {what}")));
        }
        Line::from(spans)
    }

    fn row(&self, r: &Row, selected: bool) -> Line<'static> {
        let name_w = self.width.saturating_sub(VALUE + 6);
        let pad = |s: &str, w: usize| {
            let n = s.chars().count();
            if n > w {
                s.chars().take(w.saturating_sub(1)).chain(['…']).collect::<String>()
            } else {
                format!("{s}{}", " ".repeat(w - n))
            }
        };
        let base = if selected { Style::new().add_modifier(Modifier::REVERSED) } else { Style::new() };
        let tint = self.tint(r.tint);
        Line::from(vec![
            Span::styled(if selected { " › " } else { "   " }, base),
            Span::styled(r.sign.map_or(" ", sign), base.patch(self.tint(r.sign.unwrap_or(Tint::Neutral)))),
            Span::styled(format!(" {} ", pad(&r.name, name_w)), base),
            Span::styled(pad(&r.value, VALUE), base.patch(tint)),
        ])
    }
}

fn sign(t: Tint) -> &'static str {
    match t {
        Tint::Ok => "✓",
        Tint::Attention => "!",
        Tint::Down => "✕",
        Tint::Neutral => "○",
    }
}

fn path(pen: &Pen, s: &Status, level: Level) -> Vec<Line<'static>> {
    let (nodes, footer) = level::path(s, level);
    let mut spans = vec![Span::raw("  ")];
    for (i, n) in nodes.iter().enumerate() {
        let state = match n.state {
            // The start of the path is no service, so it has no check of its own.
            NodeState::Neutral if i == 0 && !level.old_results() => NodeState::Ok,
            st => st,
        };
        if i > 0 {
            let broken = n.dashed_in || [&nodes[i - 1], n].iter().any(|n| n.state == NodeState::Down);
            spans.push(Span::raw(if broken { " ╌╌ " } else { " ── " }));
        }
        let mark = if state == NodeState::Ok { "●" } else { sign(state.tint()) };
        spans.push(Span::styled(format!("{mark} {}", n.label), pen.tint(state.tint())));
    }
    let mut out = vec![Line::from(spans)];
    out.extend(pen.para(&footer));
    out
}

/// The headline, the path and the card or the last repair.
fn status_top(pen: &Pen, app: &App, s: &Status, level: Level) -> Vec<Line<'static>> {
    let card = app.problem();
    let hero = level::hero(s, level, app.now);
    let mut out = vec![pen.headline(hero.tint, &hero.title)];
    // With DNS down the hero's second line is the card's first.
    let sub = match (level, s.controller.last_pass) {
        (Level::Down, Some(Moment::At(e))) => format!("Checked {}.", level::ago(e, app.now)),
        (Level::Down, _) => String::new(),
        _ => hero.subtitle,
    };
    out.extend(pen.para(&sub));
    out.push(Line::raw(""));
    let mut way = path(pen, s, level);
    let Some(p) = card else {
        out.append(&mut way);
        if let Some(l) = level::last_repair_link(&level::repairs(s, app.now)) {
            out.extend(pen.para(&l));
        }
        return out;
    };
    // The route line says nothing the card does not.
    way.truncate(1);
    out.append(&mut way);
    out.push(Line::raw(""));
    if p.title != hero.title {
        out.push(Line::styled(p.title.clone(), Style::new().add_modifier(Modifier::BOLD)));
    }
    out.extend(pen.para(&p.meaning));
    if let Some(r) = &p.repair {
        out.extend(pen.para(&format!("◐ {}", r.line(app.now))));
    }
    if let Some((k, _, what)) = p.fix.and_then(fix_key) {
        let lead = match (&p.repair, p.fix) {
            (Some(_), _) => "If it does not come back",
            (None, Some("health-run")) => "For a fresh result",
            (None, _) => "To fix it",
        };
        out.push(Line::from(vec![
            Span::raw(format!("  {lead}, press ")),
            Span::styled(k.to_string(), pen.key()),
            Span::raw(format!(" {what}.")),
        ]));
    }
    out
}

/// What is said when there is no installed stack to show.
fn plain_top(pen: &Pen, page: &Page) -> Vec<Line<'static>> {
    let (tint, title, body): (Tint, &str, Vec<String>) = match page {
        Page::Loading => (Tint::Neutral, "Reading the status", vec![]),
        Page::NoCommand(p) => (
            Tint::Down,
            "The nice-dns command was not found",
            vec![format!("Looked for {p}."), "Install nice-dns first: https://github.com/sureserverman/nice-dns".into()],
        ),
        Page::Read(View::NotInstalled { hint, unreadable }) => {
            let mut b = vec!["This computer does not use nice-dns.".to_string()];
            b.extend(hint.iter().map(|h| format!("To install it, run: {h}")));
            b.extend(unreadable.iter().map(|u| format!("Could not read {}: {}", u.group, u.reason)));
            (Tint::Neutral, "nice-dns is not installed", b)
        }
        Page::Read(View::Error(m)) => {
            (Tint::Down, "The status could not be read", vec![format!("{m}."), "To see more, quit and run: nice-dns status".into()])
        }
        Page::Read(View::Installed(_) | View::Unreadable(_)) => (Tint::Neutral, "", vec![]),
    };
    let mut out = vec![pen.headline(tint, title)];
    for b in body {
        out.push(Line::raw(""));
        out.extend(pen.para(&b));
    }
    out
}

/// The list in `height` lines, scrolled so that the selected row and what is
/// written under it are in sight; and how many lines are below.
fn list(pen: &Pen, app: &App, height: usize) -> (Vec<Line<'static>>, usize) {
    let mut out = Vec::new();
    let (mut row, mut chosen) = (0, 0..1);
    for it in app.items() {
        match it {
            Item::Heading(h) => out.push(Line::styled(h, Style::new().add_modifier(Modifier::BOLD))),
            Item::Blank => out.push(Line::raw("")),
            Item::Detail(d) => {
                let l = pen.para_in(&d, 7);
                if row == app.cursor + 1 && chosen.end == out.len() {
                    chosen.end += l.len();
                }
                out.extend(l);
            }
            Item::Row(r) => {
                if row == app.cursor {
                    chosen = out.len()..out.len() + 1;
                }
                out.push(pen.row(&r, row == app.cursor));
                row += 1;
            }
        }
    }
    // The first row brings the heading over it into sight.
    let start = if app.cursor == 0 { 0 } else { chosen.end.saturating_sub(height).min(chosen.start) };
    let below = out.len().saturating_sub(start + height);
    (out.into_iter().skip(start).take(height).collect(), below)
}

/// The running action: its steps, or its last lines when it names none; what
/// it asks; and, once it ended, its result (mockup T-Running).
fn running(pen: &Pen, app: &App, r: &Run) -> Vec<Line<'static>> {
    let bold = Style::new().add_modifier(Modifier::BOLD);
    let mut out = Vec::new();
    let place = |r: &Run| r.steps.get(r.step.wrapping_sub(1)).map(|t| (r.step, r.steps.len(), t.clone()));
    let ok = r.end.as_ref().map(|(e, _)| words::succeeded(r.id, e));
    match &r.end {
        None => {
            out.push(Line::styled(format!("◐ {}", words::running_title(r.id)), bold));
            let step = place(r).map(|(n, of, _)| format!("Step {n} of {of}. ")).unwrap_or_default();
            out.extend(pen.para(&format!("{step}Running for {}.", words::elapsed_text(r.took(app.now)))));
        }
        Some((e, _)) => {
            let lines: Vec<String> = r.lines.iter().map(|l| l.1.clone()).collect();
            let took = words::elapsed_text(r.took(app.now));
            if ok == Some(true) {
                out.push(pen.headline(Tint::Ok, &words::result_title(r.id, r.last(Stream::Stdout))));
            } else {
                out.push(pen.headline(Tint::Down, &words::failed_title(r.id, e)));
                if let Some((n, of, t)) = place(r) {
                    out.extend(pen.para(&format!("It stopped in step {n} of {of}: {t}.")));
                }
            }
            out.extend(pen.para(&format!("{}, after {took}.", words::outcome(r.id, e, &lines))));
        }
    }
    out.push(Line::raw(""));
    for (i, t) in r.steps.iter().enumerate() {
        let here = i + 1 == r.step && r.rollback.is_none();
        let (sign, style) = match (i + 1).cmp(&r.step) {
            _ if ok == Some(true) => ("✓", pen.tint(Tint::Ok)),
            std::cmp::Ordering::Less => ("✓", pen.tint(Tint::Ok)),
            std::cmp::Ordering::Equal if ok == Some(false) || r.rollback.is_some() => ("✕", pen.tint(Tint::Down)),
            std::cmp::Ordering::Equal => ("◐", Style::new()),
            std::cmp::Ordering::Greater => ("○", Style::new()),
        };
        out.push(Line::from(vec![
            Span::raw("  "),
            Span::styled(sign, style),
            Span::styled(format!(" {t}"), if here && ok.is_none() { bold } else { Style::new() }),
        ]));
        if here && ok.is_none() && i == 1 {
            out.push(Line::raw("    DNS stops briefly during this step."));
        }
    }
    if let Some(t) = &r.rollback {
        out.push(Line::styled(
            format!("  {} {t}", if r.end.is_none() { "◐" } else { "·" }),
            if r.end.is_none() { bold } else { Style::new() },
        ));
    }
    if !r.steps.is_empty() {
        out.push(Line::raw(""));
    }
    if ok == Some(false) {
        // Its answer, and what it complained about.
        for l in [r.last(Stream::Stdout), r.last(Stream::Stderr)].into_iter().flatten() {
            out.extend(pen.para(l));
        }
    } else if ok.is_none() && r.steps.is_empty() {
        for (_, l) in &r.lines[r.lines.len().saturating_sub(6)..] {
            out.extend(pen.para(l));
        }
        out.push(Line::raw(""));
    }
    if let Some(p) = &r.prompt {
        out.push(Line::styled(format!("  {p}"), pen.key()));
        out.extend(pen.para("What you type goes to it and is not shown. Press enter to send it."));
    } else if ok.is_none() {
        if !r.steps.is_empty() && r.id != "install" {
            out.extend(pen.para("If a step fails, your current setup comes back."));
        }
        out.extend(pen.para("You can disconnect. It goes on to its end."));
    }
    out
}

/// The end of the output, or what is `scroll` lines above it.
fn log(pen: &Pen, app: &App, r: &Run, height: usize) -> Vec<Line<'static>> {
    let all: Vec<Line<'static>> = r.lines.iter().flat_map(|(_, l)| if l.is_empty() { vec![Line::raw("")] } else { pen.para(l) }).collect();
    let end = all.len().saturating_sub(app.scroll).max(height.min(all.len()));
    let start = end.saturating_sub(height);
    all.into_iter().skip(start).take(end - start).collect()
}

fn lines(app: &App, width: u16, height: u16) -> Vec<Line<'static>> {
    let (w, h) = (usize::from(width), usize::from(height));
    let pen = Pen { color: app.color, width: w };
    if width < MIN.0 || height < MIN.1 {
        let m = format!("nice-dns needs a terminal of at least {}x{}. This one is {width}x{height}.", MIN.0, MIN.1);
        return wrap(&m, w).into_iter().map(Line::raw).collect();
    }
    let update = app.status().is_some_and(|s| level::update_row(s, app.now).button == "update");
    let mut head = vec![Span::styled("nice-dns", Style::new().add_modifier(Modifier::BOLD))];
    if update {
        let note = "A different version is available: s";
        head.push(Span::raw(" ".repeat(w - "nice-dns".len() - note.chars().count())));
        head.push(Span::styled(note, pen.key()));
    }
    let mut out = vec![Line::from(head), pen.rule(), Line::raw("")];
    let mut keys: Vec<(String, &str)> = Vec::new();
    let mut key = |k: &str, what: &'static str| keys.push((k.into(), what));
    let modal = app.ask.is_some() || app.told_text().is_some();
    if let Some(q) = &app.ask {
        out.push(pen.headline_plain(&q.title));
        out.push(Line::raw(""));
        out.extend(pen.para(&q.body));
        out.push(Line::raw(""));
        match &q.typed {
            Some(t) => {
                out.push(Line::from(vec![Span::raw("  Type uninstall to go ahead: "), Span::styled(format!("{t}_"), pen.key())]));
                key("enter", "uninstall");
                key("esc", "cancel");
            }
            None => {
                key("y", "yes");
                key("n", "not now");
            }
        }
    } else if let Some((title, body)) = app.told_text() {
        out.push(pen.headline_plain(title));
        for b in body {
            out.push(Line::raw(""));
            out.extend(pen.para(&b));
        }
        key("esc", "back");
    } else {
        match (app.screen, app.status(), app.level()) {
            (Screen::Help, ..) => {
                out.push(pen.headline_plain("Keys"));
                out.push(Line::raw(""));
                for (k, what) in HELP {
                    out.push(Line::from(vec![Span::raw("  "), Span::styled(format!("{k:<8}"), pen.key()), Span::raw(what)]));
                }
                if let Some((k, _, what)) = app.problem().and_then(|p| p.fix).and_then(fix_key).filter(|f| f.0 != 'r') {
                    out.push(Line::from(vec![
                        Span::raw("  "),
                        Span::styled(format!("{k:<8}"), pen.key()),
                        Span::raw(what.trim_start_matches("to ")),
                    ]));
                }
                key("esc", "back");
            }
            (Screen::Running, ..) if app.run.is_some() => {
                if let Some(r) = &app.run {
                    out.extend(running(&pen, app, r));
                    if r.end.is_none() && r.prompt.is_some() {
                        key("enter", "answer");
                        key("ctrl-c", "stop");
                    } else {
                        key("l", if r.end.is_none() { "show output" } else { "whole output" });
                        key(if r.end.is_none() { "q" } else { "esc" }, if r.end.is_none() { "stop" } else { "back" });
                    }
                }
            }
            (Screen::Log, ..) => {
                out.push(pen.headline_plain("Output of the last action"));
                out.push(Line::raw(""));
                match &app.run {
                    Some(r) => {
                        out.extend(log(&pen, app, r, h - 2 - out.len()));
                        key("↑↓", "scroll");
                    }
                    None => out.extend(pen.para("Nothing has run yet. What an action prints appears here.")),
                }
                key("esc", "back");
            }
            (Screen::Checks, Some(s), _) => {
                out.push(pen.headline_plain(&level::checks_title(s)));
                out.extend(pen.para(&level::checks_subtitle(s, app.now)));
                key("↑↓", "move");
                key("enter", "choose");
                key("r", "run checks");
                key("esc", "back");
            }
            (Screen::Settings, Some(_), _) => {
                out.push(pen.headline_plain("Settings"));
                key("↑↓", "move");
                key("enter", "choose");
                key("esc", "back");
            }
            (_, Some(s), Some(level)) => {
                out.extend(status_top(&pen, app, s, level));
                let fix = app.problem().and_then(|p| p.fix).and_then(fix_key).filter(|f| f.0 != 'r');
                match fix {
                    Some((k, what, _)) => key(&k.to_string(), what),
                    None => key("↑↓", "move"),
                }
                key("enter", "open");
                key("r", "run checks");
                key("s", "settings");
                // The card's key takes its place; `?` still lists it.
                if fix.is_none() {
                    key("l", "log");
                }
                key("?", "keys");
            }
            _ => {
                out.extend(plain_top(&pen, &app.page));
                if !app.items().is_empty() {
                    key("enter", "install");
                }
            }
        }
        if !app.running() {
            key("q", "quit");
        }
    }
    out.push(Line::raw(""));
    out.truncate(h - 2);
    let room = h - 2 - out.len();
    let (rows, below) = if modal { (Vec::new(), 0) } else { list(&pen, app, room) };
    out.extend(rows);
    out.resize(h - 2, Line::raw(""));
    out.push(if below > 0 {
        let more = format!(" ↓ {below} more ");
        let n = w - more.chars().count() - 4;
        Line::raw(format!("{}{more}────", "─".repeat(n)))
    } else {
        pen.rule()
    });
    out.push(pen.keys(&keys));
    out
}
