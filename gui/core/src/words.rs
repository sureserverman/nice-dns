//! The words every UI says about an action, with no toolkit in them: its
//! title while it runs, its result, what its exit means and the time it took;
//! the two selectors' data; and the status command's argv.

use crate::actions;
use crate::runner::{self, Event, Exit};

// ----------------------------------------------------------------- selectors

/// A two-choice selector whose picks are rows of the action table.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Selector {
    /// `proxy` or `pihole`: the widget is named `selector-<kind>`.
    pub kind: &'static str,
    pub title: &'static str,
    pub subtitle: &'static str,
    /// What the question calls it: "Switch {subject} to {choice}?".
    pub subject: &'static str,
    pub choices: [&'static str; 2],
    /// The action ids (gui/share/actions.tsv) that pick each choice.
    pub actions: [&'static str; 2],
    /// Which choice `status` names; `None`: it names none, or one outside the
    /// two, and the selector is disabled and says `unknown`.
    pub installed: Option<usize>,
}

pub const PROXY: Selector = Selector {
    kind: "proxy",
    title: "Tor proxy",
    subtitle: "HAProxy is the default. socat is lighter.",
    subject: "the Tor proxy",
    choices: ["haproxy", "socat"],
    actions: ["proxy-haproxy", "proxy-socat"],
    installed: None,
};
pub const PIHOLE: Selector = Selector {
    kind: "pihole",
    title: "Pi-hole image",
    subtitle: "Hardened is a smaller build: about 109 MB instead of 700 MB.",
    subject: "Pi-hole",
    choices: ["standard", "hardened"],
    actions: ["pihole-standard", "pihole-hardened"],
    installed: None,
};

/// `base` with the choice `status` names.
pub fn selector(base: Selector, value: &Option<String>) -> Selector {
    let installed = value.as_deref().and_then(|v| base.choices.iter().position(|c| *c == v));
    Selector { installed, ..base }
}

/// The selector and the choice index that action `id` picks, if it is one of
/// the four selector actions.
pub fn selector_for(id: &str) -> Option<(Selector, usize)> {
    [PROXY, PIHOLE].into_iter().find_map(|s| s.actions.iter().position(|a| *a == id).map(|i| (s, i)))
}

// ------------------------------------------------------------ an action's words

/// The action said while it runs: "Switching the Tor proxy to haproxy".
pub fn running_title(id: &str) -> String {
    let fixed = match id {
        "install" => "Installing nice-dns",
        "reinstall" => "Reinstalling nice-dns",
        "restart" => "Restarting the stack",
        "uninstall" => "Uninstalling nice-dns",
        "update-check" => "Checking for updates",
        "update" => "Installing the update",
        "bridges-on" => "Turning Tor bridges on",
        "bridges-off" => "Turning Tor bridges off",
        "health-start" => "Turning on automatic checks",
        "health-stop" => "Turning off automatic checks",
        "health-run" => "Running checks",
        "failures" => "Reading recent failures",
        _ => "",
    };
    if !fixed.is_empty() {
        return fixed.to_string();
    }
    match selector_for(id) {
        Some((sel, idx)) => format!("Switching {} to {}", sel.subject, sel.choices[idx]),
        None => actions::lookup(id).map_or(id, |a| a.label).to_string(),
    }
}

/// The result of an action that finished: the action's own last line where
/// the contract defines one, otherwise "{label}: finished".
pub fn result_title(id: &str, last_line: Option<&str>) -> String {
    let own = last_line.map(str::trim).filter(|l| match id {
        "bridges-on" | "bridges-off" => l.starts_with("Bridges are"),
        "update" => l.starts_with("updated to "),
        "update-check" => *l == "current",
        _ => selector_for(id).is_some() && l.starts_with("Switched:"),
    });
    match own {
        Some(l) => l.to_string(),
        None => format!("{}: finished", actions::lookup(id).map_or(id, |a| a.label)),
    }
}

/// `nice-dns-health run` ran every check and one was not clean: exit 1.
fn found_something(id: &str, end: &Event) -> bool {
    id == "health-run" && matches!(end, Event::Exit(Exit::Code(1)))
}

/// "{label} did not finish", with the label the window's own buttons use; for
/// checks that did run and found something, that.
pub fn failed_title(id: &str, end: &Event) -> String {
    if found_something(id, end) {
        return "Not every check passed".into();
    }
    let label = match id {
        "install" => "Install".to_string(),
        "reinstall" => "Reinstall".into(),
        "restart" => "Restart".into(),
        "uninstall" => "Uninstall".into(),
        "update-check" => "Check for update".into(),
        "update" => "Update".into(),
        "bridges-on" => "Turning Tor bridges on".into(),
        "bridges-off" => "Turning Tor bridges off".into(),
        "health-start" => "Turning on automatic checks".into(),
        "health-stop" => "Turning off automatic checks".into(),
        "health-run" => "Run checks".into(),
        "failures" => "Show failures".into(),
        _ => running_title(id),
    };
    format!("{label} did not finish")
}

/// A time taken: "12 s", "2 min 48 s", "1 h 5 min".
pub fn elapsed_text(secs: u64) -> String {
    match secs {
        s if s < 60 => format!("{s} s"),
        s if s < 3600 && s % 60 == 0 => format!("{} min", s / 60),
        s if s < 3600 => format!("{} min {} s", s / 60, s % 60),
        s if (s % 3600) / 60 == 0 => format!("{} h", s / 3600),
        s => format!("{} h {} min", s / 3600, (s % 3600) / 60),
    }
}

/// What the command printed when root work could not go ahead (lib/root.sh):
/// pkexec's dialog was dismissed (126), or nothing could authorise it (127).
pub const CANCELLED: &str = "authorisation cancelled";
pub const NOT_AUTHORISED: &str = "not authorised";

/// The one line said under an action's output. `id` is the action's id:
/// `update-check` answers 0 and 10 as the contract does.
pub fn outcome(id: &str, end: &Event, lines: &[String]) -> String {
    let saw = |needle: &str| lines.iter().any(|l| l.contains(needle));
    match end {
        Event::Exit(Exit::Code(c)) => {
            let c = *c;
            if c == 126 || (c != 0 && saw(CANCELLED)) {
                format!("{CANCELLED} (exit {c})")
            } else if c == 127 || (c != 0 && saw(NOT_AUTHORISED)) {
                format!("{NOT_AUTHORISED} (exit {c})")
            } else if id == "update-check" && c == 0 {
                "up to date (exit 0)".into()
            } else if id == "update-check" && c == 10 {
                "a different version is available (exit 10)".into()
            } else if id == "update-check" && c == 1 {
                "unknown (exit 1)".into()
            } else if id == "update" && c == 11 {
                "installed, but the check afterwards did not say current (exit 11)".into()
            } else if found_something(id, end) {
                "finished with a finding (exit 1)".into()
            } else if c == 0 {
                "finished (exit 0)".into()
            } else {
                format!("failed (exit {c})")
            }
        }
        Event::Exit(Exit::Signal(s)) => format!("stopped by signal {s}"),
        Event::Failed(msg) => format!("could not run: {msg}"),
        Event::Line(..) => "still running".into(),
    }
}

/// Whether an action's end counts as success: exit 0, and 10 for
/// `update-check` (a different version is available).
pub fn succeeded(id: &str, end: &Event) -> bool {
    matches!(end, Event::Exit(Exit::Code(0)))
        || (id == "update-check" && matches!(end, Event::Exit(Exit::Code(10))))
        // The update was installed and the stack runs it (the contract's 11).
        || (id == "update" && matches!(end, Event::Exit(Exit::Code(11))))
}

// -------------------------------------------------------- the status command

/// The status command's argv: `<nice-dns> status --tsv`, the command found
/// as `runner::resolve` finds it (PATH first, then where the installer put it).
///
/// `NICE_DNS_GUI_STATUS_CMD`, when set, replaces it, split on whitespace. It
/// exists for tests and proofs only (a fake status script), not for users.
pub fn status_argv() -> Result<Vec<String>, runner::NotFound> {
    if let Some(cmd) = std::env::var_os("NICE_DNS_GUI_STATUS_CMD") {
        return Ok(cmd.to_string_lossy().split_whitespace().map(str::to_string).collect());
    }
    let bin = runner::resolve("nice-dns")?;
    Ok(vec![bin.to_string_lossy().into_owned(), "status".into(), "--tsv".into()])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bar_running_titles_say_the_action_in_the_present_tense() {
        assert_eq!(running_title("proxy-haproxy"), "Switching the Tor proxy to haproxy");
        assert_eq!(running_title("pihole-hardened"), "Switching Pi-hole to hardened");
        assert_eq!(running_title("bridges-off"), "Turning Tor bridges off");
        assert_eq!(running_title("restart"), "Restarting the stack");
        assert_eq!(running_title("health-run"), "Running checks");
        // Every action that runs a command has words of its own.
        for a in actions::all().iter().filter(|a| a.program.is_some()) {
            let t = running_title(a.id);
            assert!(t.ends_with(|c: char| c.is_alphanumeric()) && t != a.label, "{}: {t}", a.id);
        }
    }

    #[test]
    fn bar_result_titles_use_the_actions_own_last_line_where_the_contract_has_one() {
        assert_eq!(
            result_title("bridges-on", Some("Bridges are on; the proxy restarted and DNS is answering.")),
            "Bridges are on; the proxy restarted and DNS is answering."
        );
        assert_eq!(result_title("update", Some("updated to 0f6a6e7c3d2b")), "updated to 0f6a6e7c3d2b");
        assert_eq!(result_title("update-check", Some("current")), "current");
        assert_eq!(
            result_title("proxy-socat", Some("Switched: the proxy is now tor-socat, and DNS is answering.")),
            "Switched: the proxy is now tor-socat, and DNS is answering."
        );
        // Otherwise, and for a last line that is not the answer: the label.
        assert_eq!(result_title("restart", Some("done")), "Restart the stack: finished");
        assert_eq!(result_title("bridges-on", Some("fake nice-dns: done")), "Turn bridges on: finished");
        assert_eq!(result_title("update-check", None), "Check for an update: finished");
        assert_eq!(failed_title("proxy-socat", &code(1)), "Switching the Tor proxy to socat did not finish");
        assert_eq!(failed_title("restart", &code(1)), "Restart did not finish");
    }

    #[test]
    fn checks_that_ran_and_found_a_fault_are_not_called_unfinished() {
        // `nice-dns-health run` exits 1 when a check is not clean.
        assert_eq!(failed_title("health-run", &code(1)), "Not every check passed");
        assert_eq!(outcome("health-run", &code(1), &[]), "finished with a finding (exit 1)");
        assert_eq!(failed_title("health-run", &code(130)), "Run checks did not finish");
        assert_eq!(outcome("health-run", &code(2), &[]), "failed (exit 2)");
        assert!(!succeeded("health-run", &code(1)));
    }

    #[test]
    fn bar_elapsed_time_in_words() {
        assert_eq!(elapsed_text(0), "0 s");
        assert_eq!(elapsed_text(59), "59 s");
        assert_eq!(elapsed_text(60), "1 min");
        assert_eq!(elapsed_text(168), "2 min 48 s");
        assert_eq!(elapsed_text(3600), "1 h");
        assert_eq!(elapsed_text(3900), "1 h 5 min");
    }

    fn code(c: i32) -> Event {
        Event::Exit(Exit::Code(c))
    }

    #[test]
    fn actions_outcome_names_a_dismissed_dialog_and_a_refusal() {
        assert_eq!(outcome("restart", &code(126), &[]), "authorisation cancelled (exit 126)");
        assert_eq!(outcome("restart", &code(127), &[]), "not authorised (exit 127)");
        // The command's own exit with lib/root.sh's line on stderr.
        let said = vec!["nice-dns: authorisation cancelled".to_string()];
        assert_eq!(outcome("reinstall", &code(1), &said), "authorisation cancelled (exit 1)");
        let said = vec!["nice-dns: not authorised (or no polkit authentication agent could ask for a password)".into()];
        assert_eq!(outcome("uninstall", &code(3), &said), "not authorised (exit 3)");
    }

    #[test]
    fn actions_outcome_reads_update_check_as_the_contract_does() {
        assert_eq!(outcome("update-check", &code(0), &[]), "up to date (exit 0)");
        assert_eq!(outcome("update-check", &code(10), &[]), "a different version is available (exit 10)");
        assert!(succeeded("update-check", &code(10)));
        assert!(!succeeded("restart", &code(10)));
        assert_eq!(outcome("restart", &code(10), &[]), "failed (exit 10)");
        assert_eq!(outcome("update-check", &code(1), &[]), "unknown (exit 1)");
        assert!(outcome("update", &code(11), &[]).starts_with("installed, but"));
        assert!(succeeded("update", &code(11)));
        assert!(!succeeded("update-check", &code(11)));
    }

    #[test]
    fn actions_outcome_plain_exits() {
        assert_eq!(outcome("restart", &code(0), &[]), "finished (exit 0)");
        assert_eq!(outcome("restart", &code(3), &[]), "failed (exit 3)");
        assert_eq!(outcome("restart", &Event::Exit(Exit::Signal(9)), &[]), "stopped by signal 9");
        assert!(outcome("restart", &Event::Failed("x".into()), &[]).starts_with("could not run"));
    }
}
