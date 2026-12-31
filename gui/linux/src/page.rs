//! What the window shows, as data: `describe` turns what `nice-dns status --tsv`
//! said into a page description with no GTK in it, so the tests check it with
//! no display. `window.rs` builds the widgets from it.

use std::path::PathBuf;
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

use nice_dns_core::actions;
use nice_dns_core::level::{self, CheckRow, Hero, Level, Node, NodeId, Repair, Severity};
use nice_dns_core::model::{self, Status, View};
use nice_dns_core::problem::{self, Problem};
use nice_dns_core::words::{self, selector, Selector, PIHOLE, PROXY};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Page {
    /// The rows were read (with or without `unreadable` groups).
    Installed(Box<Body>),
    /// `install installed no`; Install is offered only when the kept source
    /// exists, since `nice-dns install` runs from it. `unreadable`: the files
    /// `status` could not read (exit 2), one line each.
    NotInstalled { hint: Option<String>, can_install: bool, unreadable: Vec<String> },
    /// The command is missing, failed, or said something the contract does not.
    Error(String),
}

/// What the page and Settings draw. Each action id has one place there; the
/// problem card's button is a shortcut to one of them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Body {
    /// One function decides it (`problem::shown_level`); the headline, the
    /// path and the dimming all read it.
    pub level: Level,
    /// The headline. Its `action` is not drawn: see `run_checks`.
    pub header: Hero,
    /// The headline has the Run checks button, the one place of `health-run`.
    /// It gives way to a card with a button of its own.
    pub run_checks: bool,
    pub card: Option<Card>,
    /// One line per `<group> unreadable <reason>` row.
    pub unreadable: Vec<String>,
    /// The five nodes of the lookup path, the sentence that reads them out
    /// and the line under them.
    pub path: Vec<Node>,
    pub path_sentence: String,
    pub path_footer: String,
    /// Every check, failing ones first; those of a step open under it.
    pub checks: Vec<Check>,
    /// The step the problem is about: it opens by itself.
    pub problem_step: Option<NodeId>,
    pub bridges: BridgesRow,
    pub auto_checks: AutoRow,
    pub admin: AdminRow,
    /// The newest repair: "Last repair 1 h ago" and what it was.
    pub last_repair: (String, String),
    pub repairs: Vec<Repair>,
    /// The banner says so, the one place of `update`.
    pub different_version: bool,
    pub setup: Setup,
    /// The window's accessible description; not drawn.
    pub subtitle: String,
}

/// One check, under its step of the lookup path or, with none, in the last
/// group.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Check {
    pub step: Option<NodeId>,
    /// At the end of the row: "Not running", "Failing", "Not checked",
    /// "Passing" or a value ("1.9 s").
    pub state: String,
    pub row: CheckRow,
}

/// The problem card: `problem::problem`, and the words of its button.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Card {
    /// DNS does not work, as against what needs attention while it does.
    pub down: bool,
    /// `None` when the headline already says it.
    pub title: Option<String>,
    pub meaning: String,
    /// The repair under way, with the time since it started.
    pub repair: Option<String>,
    pub fix: Option<Fix>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Fix {
    /// A row of `gui/share/actions.tsv`.
    pub id: &'static str,
    pub button: &'static str,
    /// Beside the button: when to press it.
    pub lead: &'static str,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BridgesRow {
    pub on: bool,
    pub subtitle: &'static str,
    /// "Bridges last refreshed {ago}".
    pub tooltip: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AdminRow {
    pub subtitle: String,
    pub url: Option<String>,
    pub password_path: Option<String>,
}

/// "Check and repair automatically": on when the schedule is loaded.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AutoRow {
    pub on: bool,
    pub subtitle: &'static str,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Setup {
    pub proxy: Selector,
    pub pihole: Selector,
    /// Under the two selectors.
    pub stack_note: &'static str,
    pub version: VersionRow,
    /// The row of `update-check`: title and subtitle.
    pub updates: (String, String),
    /// `helper installed no`: the only time the helper is mentioned.
    pub helper_missing: bool,
    pub maintenance: Vec<Maint>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VersionRow {
    pub title: String,
    pub subtitle: String,
    /// What "Copy build details" puts on the clipboard.
    pub details: String,
}

/// A row of Maintenance: one button, one action.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Maint {
    pub id: &'static str,
    pub title: &'static str,
    pub subtitle: &'static str,
    pub button: &'static str,
    pub destructive: bool,
}

const STACK_NOTE: &str =
    "Changing either one rebuilds the stack: a few minutes, with a short DNS gap. The running stack stays if anything fails.";

/// The bridges switch's two actions: on, off.
pub const BRIDGES_ACTIONS: [&str; 2] = ["bridges-on", "bridges-off"];
/// The automatic-checks switch's two actions: on, off.
pub const AUTO_ACTIONS: [&str; 2] = ["health-start", "health-stop"];
/// What the not-installed page's button runs.
pub const INSTALL_ACTION: &str = "install";

fn or_unknown(v: &Option<String>) -> String {
    v.clone().unwrap_or_else(|| "unknown".into())
}

/// The page for what `status` said. `now` is the epoch the times are said
/// against; `can_install` whether the kept source exists.
pub fn describe(view: &View, now: u64, can_install: bool) -> Page {
    match view {
        View::Installed(s) | View::Unreadable(s) => Page::Installed(Box::new(body(s, now))),
        View::NotInstalled { hint, unreadable } => Page::NotInstalled {
            hint: hint.clone(),
            can_install,
            unreadable: unreadable.iter().map(|u| format!("{}: {}", u.group, u.reason)).collect(),
        },
        View::Error(msg) => Page::Error(format!("nice-dns status did not answer as expected: {msg}")),
    }
}

/// What "Copy build details" copies: one `key: value` line each.
fn build_details(s: &Status) -> String {
    let i = &s.install;
    [
        ("generation", &i.generation),
        ("source commit", &i.source_commit),
        ("branch", &i.branch),
        ("proxy", &i.variant),
        ("pihole", &i.pihole),
        ("platform", &i.platform),
        ("lock", &i.lock),
        ("helper", &s.helper.version),
    ]
    .iter()
    .map(|(k, v)| format!("{k}: {}\n", or_unknown(v)))
    .collect()
}

fn version_row(s: &Status) -> VersionRow {
    let i = &s.install;
    let title = match i.generation.as_deref().and_then(level::installed_on) {
        Some(d) => format!("Installed {d}"),
        None => "Installed".into(),
    };
    // A commit is a hex string; `unknown` (an install from a tree with no
    // .git) is not drawn as one.
    let commit = i.source_commit.as_deref().filter(|c| c.len() >= 7 && c.bytes().all(|b| b.is_ascii_hexdigit())).map(level::short);
    let subtitle = match (i.branch.as_deref(), commit) {
        (Some(b), Some(c)) => format!("Branch {b} at {c}"),
        (Some(b), None) => format!("Branch {b}"),
        (None, Some(c)) => format!("Commit {c}"),
        (None, None) => "Branch unknown".into(),
    };
    VersionRow { title, subtitle, details: build_details(s) }
}

/// What the last check said, but not that it found a different version: only
/// the banner on the page does.
fn updates(s: &Status, different: bool, now: u64) -> (String, String) {
    let u = level::update_row(s, now);
    if !different {
        return (u.title.into(), u.subtitle);
    }
    let mut said: Vec<String> = s.update.checked_at.map(|t| format!("Last checked {}.", level::ago(t, now))).into_iter().collect();
    if s.update.auto.as_deref() != Some("stopped") {
        said.push("nice-dns checks twice a day.".into());
    }
    ("Updates".into(), said.join(" "))
}

/// The card's button for the fixing action `id`. While a repair runs it is
/// what to do when that does not help.
fn fix(id: &'static str, repairing: bool) -> Fix {
    let (button, lead, after) = match id {
        "restart" => ("Restart everything", "To fix it, restart everything.", "If it does not come back, restart everything."),
        "reinstall" => ("Reinstall\u{2026}", "To fix it, reinstall nice-dns.", "If it does not come back, reinstall nice-dns."),
        "health-run" => ("Run checks", "For a fresh result, run the checks.", "For a fresh result, run the checks."),
        "health-start" => ("Turn on", "To fix it, turn the checks on.", "To fix it, turn the checks on."),
        "open-admin" => ("Open Pi-hole admin", "To fix it, look at Pi-hole's blocklists.", "To fix it, look at Pi-hole's blocklists."),
        _ => (actions::lookup(id).map_or(id, |a| a.label), "", ""),
    };
    Fix { id, button, lead: if repairing { after } else { lead } }
}

fn card(p: Problem, headline: &str, now: u64) -> Card {
    Card {
        down: p.down,
        title: (p.title != headline).then_some(p.title),
        meaning: p.meaning,
        repair: p.repair.as_ref().map(|r| r.line(now)),
        fix: p.fix.map(|id| fix(id, p.repair.is_some())),
    }
}

fn checks(s: &Status) -> Vec<Check> {
    let mut out: Vec<Check> = level::groups(s)
        .into_iter()
        .flat_map(|g| g.rows)
        .map(|row| Check {
            step: level::known(&row.id).and_then(|d| d.node),
            state: match (row.failing, row.severity) {
                // A container that runs but fails its own test says so.
                (true, _) if row.id.starts_with("container:") && !row.reason.starts_with("unhealthy:") => "Not running".into(),
                (true, _) => "Failing".into(),
                (false, Severity::Healthy) if row.value.is_empty() || row.value == row.reason => "Passing".into(),
                (false, Severity::Healthy) => row.value.clone(),
                (false, _) => "Not checked".into(),
            },
            row,
        })
        .collect();
    // Each group has its failing rows first; a step takes rows of two groups.
    out.sort_by_key(|c| match (c.row.failing, c.row.severity) {
        (true, _) => 0,
        (false, Severity::Healthy) => 2,
        (false, _) => 1,
    });
    out
}

/// The step that is open after a status read: a new problem opens its own,
/// a problem that is gone closes it, and else the person's choice stays.
pub fn open_step(open: Option<NodeId>, old_problem: Option<NodeId>, problem: Option<NodeId>) -> Option<NodeId> {
    match problem {
        _ if problem == old_problem => open,
        Some(p) => Some(p),
        None if open == old_problem => None,
        None => open,
    }
}

/// A step's button, read out: "Tor, working. 7 bridges".
pub fn step_name(n: &Node) -> String {
    format!("{}, {}. {}", n.label, n.state.words(), n.caption)
}

fn last_repair(repairs: &[Repair]) -> (String, String) {
    match repairs.first() {
        Some(r) if r.when.is_empty() => ("Last repair".into(), r.text.clone()),
        Some(r) => (format!("Last repair {}", r.when), r.text.clone()),
        None => ("No repairs yet".into(), "nice-dns has not had to repair anything.".into()),
    }
}

fn body(s: &Status, now: u64) -> Body {
    let i = &s.install;
    let problem = problem::problem(s, now);
    let lvl = problem::shown_level(level::level(s), problem.as_ref());
    let mut header = level::hero(s, lvl, now);
    if lvl == Level::Down && problem.is_some() {
        // The card says what broke; its title is not said twice.
        header.subtitle = match s.controller.last_pass {
            Some(model::Moment::At(e)) => format!("Checked {}.", level::ago(e, now)),
            _ => String::new(),
        };
    }
    let repairs = level::repairs(s, now);
    let (path, path_footer) = level::path(s, lvl);

    let mut sub = vec![header.title.clone()];
    if let Some(v) = &i.variant {
        sub.push(v.clone());
    }
    if let Some(p) = &i.pihole {
        sub.push(format!("{p} Pi-hole"));
    }
    if let Some(b) = &i.branch {
        sub.push(format!("branch {b}"));
    }

    let on = s.bridges.mode.as_deref() != Some("off");
    let auto = s.controller.schedule.as_deref() == Some("loaded");
    let maint = |id, title, subtitle, button, destructive| Maint { id, title, subtitle, button, destructive };
    let different_version = level::update_row(s, now).button == "update";
    let problem_step = problem.as_ref().and_then(|p| p.step);
    let card = problem.map(|p| card(p, &header.title, now));
    Body {
        level: lvl,
        run_checks: card.as_ref().is_none_or(|c| c.fix.is_none()),
        header,
        card,
        unreadable: s.unreadable.iter().map(|u| format!("{}: {}", u.group, u.reason)).collect(),
        path_sentence: level::path_sentence(&path),
        path,
        path_footer,
        checks: checks(s),
        problem_step,
        bridges: BridgesRow { on, subtitle: level::bridges_subtitle(on), tooltip: level::bridges_tooltip(s, now) },
        auto_checks: AutoRow {
            on: auto,
            subtitle: match (auto, s.controller.mode.as_deref()) {
                (false, _) => "Off. Nothing is checked or repaired, and no updates are looked for.",
                (true, Some("shadow")) => "Shadow mode: checks run, repairs do not.",
                (true, _) => "Also looks for updates twice a day.",
            },
        },
        admin: AdminRow {
            subtitle: level::admin_subtitle(s.admin.url.as_deref()),
            url: s.admin.url.clone(),
            password_path: s.admin.password_path.clone(),
        },
        last_repair: last_repair(&repairs),
        repairs,
        different_version,
        setup: Setup {
            proxy: selector(PROXY, &i.variant),
            pihole: selector(PIHOLE, &i.pihole),
            stack_note: STACK_NOTE,
            version: version_row(s),
            updates: updates(s, different_version, now),
            helper_missing: s.helper.installed == Some(false),
            maintenance: vec![
                maint("restart", "Restart everything", "Tor reconnects in about a minute.", "Restart", false),
                maint("reinstall", "Reinstall", "Choose the branch, proxy and Pi-hole image.", "Reinstall\u{2026}", false),
                maint("uninstall", "Uninstall nice-dns", "Gives DNS back to the system, then removes the stack and this app.", "Uninstall\u{2026}", true),
            ],
        },
        subtitle: sub.join(" \u{b7} "),
    }
}

// ------------------------------------------------------------------- reading

/// Whether `nice-dns install` has the source it runs from.
fn source_kept() -> bool {
    let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default();
    home.join(".local/share/nice-dns/source/lib/install.sh").is_file()
}

/// The epoch the times are said against. `NICE_DNS_GUI_NOW`, when set to a
/// number, replaces the clock: for proofs and screenshots of the fixtures
/// (whose times are fixed), not for users.
fn now() -> u64 {
    if let Some(n) = std::env::var("NICE_DNS_GUI_NOW").ok().and_then(|v| v.trim().parse().ok()) {
        return n;
    }
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

/// Run the status command once and describe what it said. Blocking: call it
/// off the main loop.
pub fn read_page() -> (Page, Option<Status>) {
    let argv = match words::status_argv() {
        Ok(a) => a,
        Err(nf) => {
            return (
                Page::Error(format!("The nice-dns command is not installed: looked for {}", nf.primary.display())),
                None,
            )
        }
    };
    let Some((program, args)) = argv.split_first() else {
        return (Page::Error("the status command is empty".into()), None);
    };
    match Command::new(program).args(args).output() {
        Ok(o) => {
            let mut view = model::classify(o.status.code(), &String::from_utf8_lossy(&o.stdout));
            // The command's own reason (say, a kept source older than
            // `status`) is on stderr: show its first line with the error.
            if let View::Error(msg) = &view {
                let stderr = String::from_utf8_lossy(&o.stderr);
                if let Some(l) = stderr.lines().map(str::trim).find(|l| !l.is_empty()) {
                    view = View::Error(format!("{msg}: {l}"));
                }
            }
            let status = match &view {
                View::Installed(s) | View::Unreadable(s) => Some(s.clone()),
                _ => None,
            };
            (describe(&view, now(), source_kept()), status)
        }
        Err(e) => (Page::Error(format!("cannot run {program}: {e}")), None),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use nice_dns_core::level::{ago, NodeState};
    use nice_dns_core::words::selector_for;

    const NOW: u64 = 1_794_251_900;

    fn page(fixture: &str, code: i32) -> Page {
        describe(&model::classify(Some(code), fixture), NOW, true)
    }

    fn body_of(p: Page) -> Body {
        match p {
            Page::Installed(b) => *b,
            other => panic!("not an installed page: {other:?}"),
        }
    }

    fn body_for(fixture: &str) -> Body {
        body_of(page(fixture, 0))
    }

    const INSTALLED: &str = include_str!("../../share/fixtures/status-installed.tsv");
    const STALE: &str = include_str!("../../share/fixtures/status-stale.tsv");
    const NOT_INSTALLED: &str = include_str!("../../share/fixtures/status-not-installed.tsv");
    const UPDATE: &str = include_str!("../../share/fixtures/status-update-available.tsv");
    const DOWN: &str = include_str!("../../share/fixtures/status-down.tsv");
    const REPAIRING: &str = include_str!("../../share/fixtures/status-repairing.tsv");

    /// INSTALLED with one route unhealthy and another selected.
    fn attention_copy() -> String {
        INSTALLED
            .replacen(
                "obs\troute:cloudflare-onion\thealthy\t1930\trcode NOERROR in 0 ms via tor-socat:18531 as tor.cloudflare-dns.com",
                "obs\troute:cloudflare-onion\tunhealthy\t1930\tno answer via tor-socat:18531 as tor.cloudflare-dns.com",
                1,
            )
            .replacen("route\tselected\tcloudflare-onion\t73", "route\tselected\tcloudflare-exit\t74", 1)
    }

    /// Every string the healthy page draws, for the acceptance checks.
    fn page_text(b: &Body) -> String {
        let mut t = vec![b.header.title.clone(), b.header.subtitle.clone(), b.path_footer.clone(), b.path_sentence.clone()];
        for n in &b.path {
            t.push(format!("{} {}", n.label, n.caption));
        }
        t.extend([b.last_repair.0.clone(), b.last_repair.1.clone()]);
        t.extend([b.bridges.subtitle.to_string(), b.auto_checks.subtitle.to_string(), b.admin.subtitle.clone()]);
        t.join("\n")
    }

    fn has_16_hex(s: &str) -> bool {
        s.split(|c: char| !c.is_ascii_hexdigit()).any(|w| w.len() >= 16)
    }

    #[test]
    fn window_installed_fixture_shows_the_page_with_no_card() {
        let b = body_for(INSTALLED);
        assert_eq!(b.level, Level::Ok);
        assert_eq!(b.header.title, "DNS is protected");
        assert_eq!(b.card, None);
        assert!(b.run_checks);
        assert_eq!(b.path.len(), 5);
        assert!(b.path[1..].iter().all(|n| n.state == NodeState::Ok));
        assert_eq!(b.last_repair, ("Last repair 1 h ago".into(), "Moved back to the Cloudflare onion route".into()));
        assert!(b.bridges.on);
        assert_eq!(b.setup.updates.0, "Not checked yet");
        assert!(b.auto_checks.on);
        assert_eq!(b.repairs.len(), 2);
        assert!(b.unreadable.is_empty());
        // SPEC 13: no "healthy", "generation" or 16-hex string on the page.
        let text = page_text(&b);
        for bad in ["healthy", "generation"] {
            assert!(!text.contains(bad), "{bad} on the page:\n{text}");
        }
        assert!(!has_16_hex(&text), "{text}");
        assert!(b.subtitle.starts_with("DNS is protected \u{b7} socat \u{b7} standard Pi-hole"), "{}", b.subtitle);
    }

    #[test]
    fn window_no_repair_yet_says_so() {
        let none: String = INSTALLED.lines().filter(|l| !l.starts_with("recent\t")).map(|l| format!("{l}\n")).collect();
        assert_eq!(body_for(&none).last_repair.0, "No repairs yet");
    }

    /// What cannot be fixed with a button keeps Run checks in the headline.
    #[test]
    fn window_one_unhealthy_route_with_another_selected_is_attention_with_a_card() {
        let b = body_for(&attention_copy());
        assert_eq!(b.level, Level::Attention);
        assert_eq!(b.header.title, "DNS works, on a backup route");
        let c = b.card.unwrap();
        assert_eq!((c.down, c.title.as_deref()), (false, Some("The Cloudflare onion route is not answering")));
        assert_eq!(c.meaning, "Lookups still leave through Tor, on another route.");
        assert_eq!(c.fix, None);
        assert!(b.run_checks);
    }

    #[test]
    fn window_a_card_has_the_one_fixing_button_and_names_the_repair_under_way() {
        let b = body_for(DOWN);
        assert_eq!((b.level, b.header.title.as_str()), (Level::Down, "DNS is down"));
        assert!(b.header.subtitle.starts_with("Checked "), "the card says what broke: {}", b.header.subtitle);
        assert!(!b.run_checks, "the card's button is the only one");
        let c = b.card.unwrap();
        assert_eq!((c.down, c.repair.as_deref()), (true, None));
        assert_eq!(c.fix, Some(Fix { id: "restart", button: "Restart everything", lead: "To fix it, restart everything." }));

        let s = |now| match describe(&model::classify(Some(0), REPAIRING), now, true) {
            Page::Installed(b) => b.card.unwrap(),
            other => panic!("{other:?}"),
        };
        let c = s(1_794_251_840);
        assert_eq!(c.repair.as_deref(), Some("nice-dns is restarting it now. Started 20 s ago."));
        assert_eq!(c.fix.unwrap().lead, "If it does not come back, restart everything.");
        assert_eq!(s(1_794_251_900).repair.as_deref(), Some("nice-dns is restarting it now. Started 1 min 20 s ago."));
    }

    /// The level says "down" for a container that fails its own test alone;
    /// the lookups through it are answered, so the headline does not.
    #[test]
    fn window_what_does_not_stop_dns_is_not_called_down() {
        let own_test = INSTALLED.lines().map(|l| {
            if l.starts_with("obs\tcontainer:unbound\t") { "obs\tcontainer:unbound\tunhealthy\t5\tunhealthy: no answer restarts 0\n".into() } else { format!("{l}\n") }
        });
        let b = body_for(&own_test.collect::<String>());
        assert_eq!(b.level, Level::Attention);
        assert!(!b.card.unwrap().down);
    }

    /// While an install or a restart runs, the last results say nothing.
    #[test]
    fn window_a_held_change_has_no_card_and_no_green_path() {
        for text in [DOWN, INSTALLED] {
            let b = body_for(&format!("{text}controller\theld\t{}\n", NOW - 120));
            assert_eq!((b.level, b.header.title.as_str()), (Level::Held, "nice-dns is being changed"));
            assert_eq!(b.card, None);
            assert!(b.path.iter().all(|n| n.state == NodeState::Neutral));
        }
    }

    #[test]
    fn window_a_check_says_its_state_and_the_failing_ones_come_first() {
        let b = body_for(DOWN);
        let of = |step| b.checks.iter().filter(|c| c.step == step).map(|c| (c.row.id.as_str(), c.state.as_str())).collect::<Vec<_>>();
        assert_eq!(of(Some(NodeId::Tor)), [("container:tor-socat", "Not running"), ("proxy", "Not checked")]);
        assert_eq!(of(Some(NodeId::Computer)), [("dns-owner", "Passing")]);
        assert_eq!(of(None), [("runtime", "Failing"), ("install-drift", "Passing")]);
        assert_eq!(b.problem_step, Some(NodeId::Tor));

        let b = body_for(INSTALLED);
        let one = |id: &str| b.checks.iter().find(|c| c.row.id == id).unwrap();
        assert_eq!((one("route:cloudflare-onion").state.as_str(), one("route:cloudflare-onion").row.in_use), ("1.9 s", true));
        assert_eq!(one("runtime").state, "3 running");
        assert_eq!(b.problem_step, None);
        // A name this version does not know is still listed, in the last group.
        let b = body_for(&format!("{INSTALLED}obs\tnew-thing\tunhealthy\t5\ta reason\n"));
        assert!(b.checks.iter().any(|c| c.row.id == "new-thing" && c.step.is_none() && c.state == "Failing"));
    }

    #[test]
    fn window_a_new_problem_opens_its_step_and_else_the_choice_stays() {
        let (tor, pihole) = (Some(NodeId::Tor), Some(NodeId::Pihole));
        assert_eq!(open_step(None, None, tor), tor);
        assert_eq!(open_step(pihole, None, tor), tor);
        assert_eq!(open_step(None, tor, tor), None, "closed by the person");
        assert_eq!(open_step(pihole, tor, tor), pihole, "another one opened");
        assert_eq!(open_step(tor, tor, None), None, "repaired");
        assert_eq!(open_step(pihole, tor, None), pihole);
    }

    #[test]
    fn window_every_fix_of_the_table_has_its_own_words() {
        for id in ["restart", "reinstall", "health-run", "health-start", "open-admin"] {
            assert!(!fix(id, false).lead.is_empty() && !fix(id, true).lead.is_empty(), "{id}");
        }
        let table = include_str!("../../share/checks.tsv");
        for id in table.lines().skip(1).filter_map(|l| l.split('\t').nth(8)).filter(|f| !f.is_empty()) {
            let id = actions::lookup(id).unwrap().id;
            assert!(!fix(id, false).lead.is_empty(), "{id} has no words");
        }
    }

    #[test]
    fn window_dns_owner_unhealthy_is_down_and_names_the_check() {
        let text = INSTALLED.replacen(
            "obs\tdns-owner\thealthy\t7\t/etc/resolv.conf: nameserver 127.0.0.1 only",
            "obs\tdns-owner\tunhealthy\t7\t/etc/resolv.conf: nameserver 192.0.2.53",
            1,
        );
        let b = body_for(&text);
        assert_eq!(b.level, Level::Down);
        assert_eq!(b.header.title, "This computer is not using nice-dns");
        let c = b.card.unwrap();
        assert_eq!(c.title, None, "the headline says it already");
        assert_eq!(c.fix.unwrap().id, "reinstall");
    }

    #[test]
    fn window_stale_fixture_says_so_once_in_words_and_neutralises_the_path() {
        let b = body_for(STALE);
        assert_eq!(b.level, Level::Stale);
        assert_eq!(b.header.title, "Status is out of date");
        assert!(b.path.iter().all(|n| n.state == NodeState::Neutral));
        // Nothing the window draws says "stale 942s".
        assert!(!format!("{b:?}").contains("stale 942s"));
        assert!(b.level.old_results());
    }

    #[test]
    fn window_stopped_schedule_is_fixed_by_turning_it_on() {
        let b = body_for(&STALE.replacen("controller\tschedule\tloaded", "controller\tschedule\tstopped", 1));
        assert_eq!(b.header.title, "Automatic checks are off");
        assert_eq!(b.card.unwrap().fix.map(|f| (f.id, f.button)), Some(("health-start", "Turn on")));
        assert!(!b.run_checks);
        assert!(!b.auto_checks.on);
        assert!(b.auto_checks.subtitle.starts_with("Off."));
    }

    #[test]
    fn window_only_the_banner_says_that_a_different_version_exists() {
        let b = body_for(UPDATE);
        assert!(b.different_version);
        assert_eq!(b.setup.updates, ("Updates".into(), "Last checked just now. nice-dns checks twice a day.".into()));
        assert_eq!(b.level, Level::Ok, "an available update is no status problem");
        assert!(!body_for(INSTALLED).different_version);
    }

    #[test]
    fn window_not_installed_offers_install_only_with_the_kept_source() {
        let v = model::classify(Some(1), NOT_INSTALLED);
        match describe(&v, NOW, true) {
            Page::NotInstalled { hint, can_install, unreadable } => {
                assert!(hint.unwrap().starts_with("curl "));
                assert!(can_install);
                assert!(unreadable.is_empty());
            }
            other => panic!("{other:?}"),
        }
        assert!(matches!(describe(&v, NOW, false), Page::NotInstalled { can_install: false, .. }));
    }

    #[test]
    fn window_bridges_off_turns_the_switch_off_and_says_what_the_provider_sees() {
        let off = INSTALLED.replacen("bridges\tmode\ton", "bridges\tmode\toff", 1);
        let b = body_for(&off);
        assert!(!b.bridges.on);
        assert!(b.bridges.subtitle.starts_with("Off. Your provider can see that Tor is in use."));
        assert_eq!(b.path[3].caption, "No bridges");
        assert_eq!(body_for(INSTALLED).bridges.tooltip.as_deref(), Some("Bridges have not been refreshed yet"));
    }

    #[test]
    fn window_unreadable_rows_are_listed() {
        let bad = INSTALLED.replacen("bridges\tcount\t7\n", "bridges\tunreadable\t~/x: permission denied\n", 1);
        let b = body_of(page(&bad, 2));
        assert_eq!(b.unreadable, ["bridges: ~/x: permission denied"]);
        assert_eq!(b.level, Level::Attention);
    }

    #[test]
    fn window_not_installed_with_an_unreadable_file_is_still_the_not_installed_page() {
        let both = format!("{NOT_INSTALLED}bridges\tunreadable\t~/x: permission denied\n");
        match page(&both, 2) {
            Page::NotInstalled { hint, unreadable, .. } => {
                assert!(hint.unwrap().starts_with("curl "));
                assert_eq!(unreadable, ["bridges: ~/x: permission denied"]);
            }
            other => panic!("an exit 2 with installed no shows {other:?}"),
        }
    }

    #[test]
    fn window_errors_become_one_error_page() {
        assert!(matches!(page("", 2), Page::Error(_)));
        assert!(matches!(page(INSTALLED, 5), Page::Error(_)));
    }

    #[test]
    fn window_the_admin_row_names_the_page_without_its_scheme() {
        let b = body_for(INSTALLED);
        assert_eq!(b.admin.subtitle, "Blocklists and query log at localhost:8880/admin");
        assert_eq!(b.admin.url.as_deref(), Some("http://localhost:8880/admin"));
        assert!(b.admin.password_path.unwrap().ends_with("pihole_webpassword"));
    }

    #[test]
    fn window_automatic_checks_follow_the_schedule_and_the_mode() {
        assert!(body_for(INSTALLED).auto_checks.on);
        let stopped = INSTALLED.replacen("controller\tschedule\tloaded", "controller\tschedule\tstopped", 1);
        assert!(!body_for(&stopped).auto_checks.on);
        let shadow = INSTALLED.replacen("controller\tmode\tactive", "controller\tmode\tshadow", 1);
        assert_eq!(body_for(&shadow).auto_checks.subtitle, "Shadow mode: checks run, repairs do not.");
    }

    fn selectors_of(b: &Body) -> [Selector; 2] {
        [b.setup.proxy, b.setup.pihole]
    }

    #[test]
    fn window_setup_has_the_proxy_and_pihole_selectors_set_from_status() {
        let sel = selectors_of(&body_for(INSTALLED));
        assert_eq!(sel.iter().map(|s| (s.kind, s.installed)).collect::<Vec<_>>(), [("proxy", Some(1)), ("pihole", Some(0))]);
        assert_eq!(sel[0].choices, ["haproxy", "socat"]);
        assert_eq!(sel[1].choices, ["standard", "hardened"]);
        assert_eq!((sel[0].title, sel[1].title), ("Tor proxy", "Pi-hole image"));
        assert_eq!(sel[0].subtitle, "HAProxy is the default. socat is lighter.");
        assert!(body_for(INSTALLED).setup.stack_note.starts_with("Changing either one rebuilds the stack"));
    }

    #[test]
    fn window_a_selector_the_status_cannot_fill_is_unknown() {
        let no_variant: String = INSTALLED.lines().filter(|l| !l.starts_with("install\tvariant")).map(|l| format!("{l}\n")).collect();
        let sel = selectors_of(&body_for(&no_variant));
        assert_eq!((sel[0].installed, sel[1].installed), (None, Some(0)));
        let odd = INSTALLED.replacen("install\tpihole\tstandard", "install\tpihole\tparanoid", 1);
        let sel = selectors_of(&body_for(&odd));
        assert_eq!((sel[0].installed, sel[1].installed), (Some(1), None));
    }

    #[test]
    fn window_the_four_selector_actions_are_in_no_button_list() {
        let b = body_for(INSTALLED);
        let buttons: Vec<&str> = ["health-run", "update-check"]
            .into_iter()
            .chain(b.setup.maintenance.iter().map(|m| m.id))
            .chain(["show-password-path", "open-admin", "failures"])
            .collect();
        for id in buttons {
            assert!(selector_for(id).is_none(), "{id} is a button");
        }
        for id in ["proxy-haproxy", "proxy-socat", "pihole-standard", "pihole-hardened"] {
            assert!(selector_for(id).is_some(), "{id} is not a selector action");
        }
    }

    #[test]
    fn window_setup_version_maintenance_and_helper() {
        let b = body_for(INSTALLED);
        assert_eq!(b.setup.version.title, "Installed 9 November 2026");
        assert_eq!(b.setup.version.subtitle, "Branch main", "an unknown commit is not drawn as one");
        let d = &b.setup.version.details;
        for want in ["generation: 20261109T180318Z-nogit0000000\n", "branch: main\n", "proxy: socat\n", "pihole: standard\n", "platform: linux\n", "helper: 0.1.1\n", "lock: sha256:"] {
            assert!(d.contains(want), "{want} not in:\n{d}");
        }
        let b = body_for(UPDATE);
        assert_eq!(b.setup.version.subtitle, "Branch main at 4b5432d1e0a9");
        assert_eq!(b.setup.maintenance.iter().map(|m| m.id).collect::<Vec<_>>(), ["restart", "reinstall", "uninstall"]);
        assert!(b.setup.maintenance[2].destructive && !b.setup.maintenance[0].destructive);
        assert!(!b.setup.helper_missing);
        let no_helper = INSTALLED.replacen("helper\tinstalled\tyes", "helper\tinstalled\tno", 1);
        assert!(body_for(&no_helper).setup.helper_missing);
    }

    /// The places an action can be offered, derived from what the window
    /// builds: each is (place, action id). The problem card's button is no
    /// place of its own: it is a shortcut to one of these.
    fn places() -> Vec<(String, &'static str)> {
        let mut out: Vec<(String, &'static str)> = Vec::new();
        let b = body_for(INSTALLED);
        assert!(b.run_checks);
        out.push(("the headline".into(), "health-run"));
        out.push(("the update check's row".into(), "update-check"));
        assert!(!b.different_version && body_for(UPDATE).different_version);
        out.push(("the banner".into(), "update"));
        out.extend(BRIDGES_ACTIONS.iter().map(|id| ("the bridges switch".to_string(), *id)));
        out.extend(["show-password-path", "open-admin"].map(|id| ("the Pi-hole admin row".to_string(), id)));
        out.extend(AUTO_ACTIONS.iter().map(|id| ("the automatic-checks switch".to_string(), *id)));
        out.push(("the repair history".into(), "failures"));
        for sel in selectors_of(&b) {
            out.extend(sel.actions.iter().map(|id| (format!("the {} selector", sel.kind), *id)));
        }
        out.extend(b.setup.maintenance.iter().map(|m| (format!("Maintenance: {}", m.id), m.id)));
        // The not-installed page offers Install when the source is kept.
        if matches!(describe(&model::classify(Some(1), NOT_INSTALLED), NOW, true), Page::NotInstalled { can_install: true, .. }) {
            out.push(("the not-installed page".into(), INSTALL_ACTION));
        }
        out
    }

    #[test]
    fn every_action_has_one_place() {
        let places = places();
        let mut bad = Vec::new();
        for a in actions::all() {
            let at: Vec<&str> = places.iter().filter(|(_, id)| *id == a.id).map(|(p, _)| p.as_str()).collect();
            if at.len() != 1 {
                bad.push(format!("{}: {} place(s) {:?}", a.id, at.len(), at));
            }
        }
        for (place, id) in &places {
            if actions::lookup(id).is_none() {
                bad.push(format!("{place} offers {id}, which is not in actions.tsv"));
            }
        }
        assert_eq!(actions::all().len(), 18);
        assert!(bad.is_empty(), "{}", bad.join("\n"));
    }

    #[test]
    fn window_ago_says_minutes_and_hours() {
        assert_eq!(ago(NOW - 5, NOW), "just now");
        assert_eq!(ago(NOW - 300, NOW), "5 min ago");
        assert_eq!(ago(NOW - 7200, NOW), "2 h ago");
        assert_eq!(ago(NOW + 10, NOW), "in the future");
    }

    #[test]
    fn window_the_update_row_says_when_the_check_ran_whoever_ran_it() {
        // A scheduled check writes the same `checked_at` a manual one does.
        let scheduled = INSTALLED.replacen(
            "update\tresult\tunknown\tnever-checked\n",
            &format!("update\tresult\tcurrent\nupdate\tchecked_at\t{}\n", NOW - 7200),
            1,
        );
        assert_eq!(body_for(&scheduled).setup.updates.1, "Branch main, checked 2 h ago. nice-dns checks twice a day.");
    }
}
