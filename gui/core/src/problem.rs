//! The problem card (ARCH-03): what broke, what it means, the repair in
//! progress and the action that fixes it. A pure function of the status and
//! the clock. `gui/mac/Sources/NiceDNSKit/Problem.swift` says the same words;
//! `gui/share/fixtures/problems.tsv` holds both to them.

use crate::level::{self, CheckDef, Health, Level, NodeId, Severity};
use crate::model::{Obs, Stale, Status};
use crate::words::elapsed_text;

/// A repair the controller has asked for and not yet seen working.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Underway {
    /// "nice-dns is restarting it now."
    pub text: String,
    /// When it was asked for.
    pub since: u64,
}

impl Underway {
    /// The text with the time since the start.
    pub fn line(&self, now: u64) -> String {
        format!("{} Started {} ago.", self.text, elapsed_text(now.saturating_sub(self.since)))
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Problem {
    /// It stops DNS on this computer, as against what needs attention while
    /// DNS works. `level()` cannot tell: it reads each check by itself.
    pub down: bool,
    pub title: String,
    /// What no longer works and what still does.
    pub meaning: String,
    pub repair: Option<Underway>,
    /// The action (`gui/share/actions.tsv`) that fixes it.
    pub fix: Option<&'static str>,
    /// The step of the lookup path it is about.
    pub step: Option<NodeId>,
}

/// The controller calls a repair failed 600 s after its acknowledgement. An
/// older request without an end was cut off, and nobody is working on it.
const REPAIR_MAX_S: u64 = 900;

const LEGACY: &str = "route:cloudflare-legacy";

fn card(title: impl Into<String>, meaning: &str, fix: Option<&'static str>, step: Option<NodeId>) -> Problem {
    Problem { down: false, title: title.into(), meaning: meaning.into(), repair: None, fix, step }
}

fn from_table(d: &CheckDef) -> Problem {
    card(d.headline, d.meaning, d.fix, d.node)
}

/// The level the headline says. A check that fails while the card says DNS
/// works does not make it "down".
pub fn shown_level(level: Level, problem: Option<&Problem>) -> Level {
    match problem {
        Some(p) if level == Level::Down && !p.down => Level::Attention,
        _ => level,
    }
}

/// The one problem to show first, or `None` when all is well, when nothing
/// has been checked yet, when nothing is installed and while a change runs
/// (the last results are from before it).
pub fn problem(s: &Status, now: u64) -> Option<Problem> {
    if s.install.installed == Some(false) || s.controller.held.is_some() {
        return None;
    }
    match s.controller.stale {
        Some(Stale::Never) => return None,
        // Old results: no fault and no repair can be read from them.
        Some(Stale::Seconds(_) | Stale::Future) => return Some(overdue(s)),
        Some(Stale::No) | None => {}
    }
    let (mut p, down) = match fault(s) {
        Some(p) => (p, true),
        None => (complaint(s)?, false),
    };
    p.down = down;
    p.repair = underway(s, now, p.step.filter(|_| down));
    Some(p)
}

fn overdue(s: &Status) -> Problem {
    if s.controller.schedule.as_deref() == Some("stopped") {
        card(
            "Automatic checks are off",
            "Nothing is checked or repaired until they are on again, but DNS goes on as before.",
            Some("health-start"),
            None,
        )
    } else {
        card(
            "Automatic checks are overdue",
            "What is shown comes from the last check, and DNS may have changed since then.",
            Some("health-run"),
            None,
        )
    }
}

fn obs<'a>(s: &'a Status, id: &str) -> Option<&'a Obs> {
    s.obs.iter().find(|o| o.name == id)
}

fn is(s: &Status, id: &str, h: Health) -> bool {
    obs(s, id).is_some_and(|o| level::health(o) == h)
}

/// Runs, but fails its own health test (lib/health.sh, `container:*`).
fn runs_unwell(o: &Obs) -> bool {
    o.reason.starts_with("unhealthy:")
}

/// The containers that do not run: those that say so, and those the runtime
/// reports missing ("containers-missing: a b (running: c)").
fn stopped(s: &Status) -> Vec<&'static CheckDef> {
    let missing: Vec<&str> = obs(s, "runtime")
        .filter(|o| level::health(o) == Health::Unhealthy)
        .and_then(|o| o.reason.strip_prefix("containers-missing: "))
        .map(|r| r.split(" (running").next().unwrap_or("").split_whitespace().collect())
        .unwrap_or_default();
    level::table()
        .iter()
        .filter(|d| {
            d.id.strip_prefix("container:").is_some_and(|name| {
                missing.contains(&name) || obs(s, d.id).is_some_and(|o| level::health(o) == Health::Unhealthy && !runs_unwell(o))
            })
        })
        .collect()
}

/// No route nice-dns can use answers. The legacy one is never selected
/// (DEC-005), so it alone is no help once lookups fail.
fn no_route(s: &Status) -> bool {
    level::no_route_answers(s)
        || (level::level(s) == Level::Down
            && level::routes(s).any(|o| o.name != LEGACY)
            && level::routes(s).filter(|o| o.name != LEGACY).all(|o| level::health(o) == Health::Unhealthy))
}

/// A container that runs but fails its own health test while the lookups that
/// pass through it are answered. The proxy's test asks the legacy route alone.
fn unwell_but_serving(s: &Status, o: &Obs) -> bool {
    level::health(o) == Health::Unhealthy
        && runs_unwell(o)
        && match o.name.as_str() {
            "container:pi-hole" => is(s, "local-service", Health::Healthy),
            "container:unbound" => is(s, "unbound", Health::Healthy),
            "container:tor-socat" | "container:tor-haproxy" => usable_route(s),
            _ => false,
        }
}

fn usable_route(s: &Status) -> bool {
    level::routes(s).any(|o| o.name != LEGACY && level::health(o) == Health::Healthy)
}

/// The route in use fails and another one answers: the controller moves to it.
fn selected_route_fails(s: &Status) -> Option<Problem> {
    let id = format!("route:{}", s.route.as_ref()?.id);
    let d = level::known(&id)?;
    (is(s, &id, Health::Unhealthy) && usable_route(s)).then(|| {
        card(
            d.headline,
            "New websites may not load until nice-dns moves to another route, but Pi-hole still answers names it remembers.",
            d.fix,
            d.node,
        )
    })
}

/// What stops DNS on this computer, the cause before what follows from it.
fn fault(s: &Status) -> Option<Problem> {
    let def = |id: &str| level::known(id).expect("a row of checks.tsv");
    if is(s, "dns-owner", Health::Unhealthy) {
        return Some(from_table(def("dns-owner")));
    }
    let stopped = stopped(s);
    let some_run = s.obs.iter().any(|o| o.name.starts_with("container:") && level::health(o) == Health::Healthy);
    if let Some(d) = stopped.first().filter(|_| some_run) {
        return Some(from_table(d));
    }
    if is(s, "runtime", Health::Unhealthy) {
        return Some(from_table(def("runtime")));
    }
    if let Some(d) = stopped.first() {
        return Some(from_table(d));
    }
    // Unbound asks through the route in use, so it fails with that route.
    let through_route = obs(s, "unbound").is_some_and(|o| level::health(o) == Health::Unhealthy && o.reason.starts_with("route:"));
    if through_route && !is(s, "local-service", Health::Unhealthy) {
        if let Some(p) = selected_route_fails(s) {
            return Some(p);
        }
    }
    // With no route, Unbound and the health tests of the containers fail too.
    let no_route = no_route(s);
    if !no_route {
        let unwell = |d: &&CheckDef| {
            d.id.starts_with("container:")
                && obs(s, d.id).is_some_and(|o| level::health(o) == Health::Unhealthy && runs_unwell(o) && !unwell_but_serving(s, o))
        };
        if let Some(d) = level::table().iter().find(unwell) {
            return Some(Problem { title: d.headline.replace("is not running", "is not answering"), ..from_table(d) });
        }
    }
    let down = |d: &&CheckDef| {
        d.when_unhealthy == Severity::Down
            && obs(s, d.id).is_some_and(|o| {
                level::health(o) == Health::Unhealthy
                    && !unwell_but_serving(s, o)
                    && !(no_route && (runs_unwell(o) || o.reason.starts_with("route:")))
            })
    };
    if let Some(d) = level::table().iter().find(down) {
        return Some(from_table(d));
    }
    if no_route {
        return Some(card(
            "No route through Tor is answering",
            "New websites will not load until a route answers, but Pi-hole still answers names it remembers.",
            Some("restart"),
            Some(NodeId::Resolver),
        ));
    }
    if level::verdict_fails_the_chain(s) {
        return Some(card(
            "Lookups get no answer",
            "New websites will not load, though each part of nice-dns answers by itself.",
            Some("restart"),
            None,
        ));
    }
    None
}

/// What needs attention while DNS works: a failed check, then one that gave
/// no answer, then what no single check is to blame for.
fn complaint(s: &Status) -> Option<Problem> {
    // In the table's order, then the names it does not list.
    let first = |h: Health| {
        level::table()
            .iter()
            .find_map(|d| obs(s, d.id).filter(|o| level::health(o) == h && !unwell_but_serving(s, o)))
            .or_else(|| s.obs.iter().find(|o| level::known(&o.name).is_none() && level::health(o) == h))
    };
    if let Some(o) = first(Health::Unhealthy) {
        let Some(d) = level::known(&o.name) else {
            let any = level::wildcard();
            return Some(card(level::resolve(&o.name).headline, any.meaning, any.fix, any.node));
        };
        if o.name.starts_with("route:") {
            if let Some(p) = selected_route_fails(s) {
                return Some(p);
            }
        }
        let mut p = from_table(d);
        if o.name.starts_with("route:") && o.name != LEGACY && !usable_route(s) {
            p.meaning = "No other route is known to work, so new websites may not load.".into();
        }
        return Some(p);
    }
    if let Some(d) = level::table().iter().find(|d| obs(s, d.id).is_some_and(|o| unwell_but_serving(s, o))) {
        return Some(card(
            format!("{} fails its own health test", d.name),
            "The lookups that pass through it are still answered, so DNS works.",
            None,
            d.node,
        ));
    }
    if let Some(o) = first(Health::Indeterminate) {
        let r = level::resolve(&o.name);
        return Some(card(
            format!("Could not check: {}", r.name),
            "The check gave no clear answer, so DNS may still work.",
            Some("health-run"),
            r.node,
        ));
    }
    if !s.unreadable.is_empty() {
        return Some(card("Some files could not be read", "The status is incomplete, so DNS may still work.", None, None));
    }
    if s.controller.verdict.as_deref() != Some("OK") {
        return Some(card("The last check was not clean", "No single check is to blame, so DNS may still work.", Some("health-run"), None));
    }
    None
}

/// The newest repair of the journal that was asked for and has no end yet.
/// `about` is the step that is down: a repair of that step is said as "it".
fn underway(s: &Status, now: u64, about: Option<NodeId>) -> Option<Underway> {
    let mut open: Vec<(&str, u64)> = Vec::new();
    for r in &s.recent {
        let at = open.iter().position(|(t, _)| *t == r.target);
        match (r.result.as_str(), at, r.epoch) {
            ("requested", Some(i), Some(e)) => open[i].1 = e,
            // Its request may have left the five rows `status` shows.
            ("requested" | "acknowledged", None, Some(e)) => open.push((&r.target, e)),
            ("requested" | "acknowledged", ..) => {}
            (_, Some(i), _) => {
                open.remove(i);
            }
            _ => {}
        }
    }
    let (target, since) = open.into_iter().filter(|(_, e)| now.saturating_sub(*e) <= REPAIR_MAX_S).max_by_key(|(_, e)| *e)?;
    Some(Underway { text: repair_text(s, target, about)?, since })
}

fn repair_text(s: &Status, target: &str, about: Option<NodeId>) -> Option<String> {
    if let Some(id) = target.strip_prefix("route:") {
        return Some(format!("nice-dns is moving to the {} route now.", level::route_name(id)));
    }
    let step = match target {
        "pi-hole" => Some(NodeId::Pihole),
        "unbound" => Some(NodeId::Unbound),
        "tor" | "service" => Some(NodeId::Tor),
        _ => None,
    };
    let container = matches!(about, Some(NodeId::Pihole | NodeId::Unbound | NodeId::Tor));
    if container && (step == about || target == "runtime") {
        return Some("nice-dns is restarting it now.".into());
    }
    // On macOS the proxy's service restart rebuilds the whole stack.
    let whole = target == "stack" || (target == "service" && s.install.platform.as_deref() == Some("macos"));
    let what = match target {
        "runtime" => return Some("nice-dns is starting the containers again.".into()),
        _ if whole => "the whole stack",
        "pi-hole" => "Pi-hole",
        "unbound" => "Unbound",
        "tor" | "service" => "the Tor proxy",
        _ => return None,
    };
    Some(format!("nice-dns is restarting {what} now."))
}
