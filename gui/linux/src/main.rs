//! nice-dns-gui: the GTK4/libadwaita desktop GUI for nice-dns on Linux. It
//! reads only the `nice-dns` command contract (docs/cli-contract.md).


mod action_bar;
mod log_pane;
mod page;
mod theme;
mod window;

use std::cell::{Cell, RefCell};
use std::path::PathBuf;
use std::process::Command;
use std::rc::Rc;
use std::time::Duration;

use gtk4::{gio, glib};
use glib::ExitCode;
use gtk4::prelude::*;
use adw::prelude::*;
use libadwaita as adw;

use nice_dns_core::model::{self, View};
use nice_dns_core::level::NodeId;
use nice_dns_core::{actions, words};

const USAGE: &str =
    "usage: nice-dns-gui [--check | --version | --screenshot <png> [--view main|settings] [--dark] [--width <px>] [--run <id>] | --run-action <id> --exit | --probe <id>|steps]";

/// Run the status command once; the exit code and the one line `--check`
/// prints.
fn check(argv: &[String]) -> (i32, String) {
    let Some((program, args)) = argv.split_first() else {
        return (2, "nice-dns-gui: the status command is empty".into());
    };
    let out = match Command::new(program).args(args).output() {
        Ok(o) => o,
        Err(e) => return (2, format!("nice-dns-gui: cannot run {program}: {e}")),
    };
    let stdout = String::from_utf8_lossy(&out.stdout);
    match model::classify(out.status.code(), &stdout) {
        View::Installed(s) => {
            let unknown = || "unknown".to_string();
            let stale = s.controller.stale.map_or_else(unknown, |st| st.to_string());
            (
                0,
                format!(
                    "installed: generation {}; controller {}, {}",
                    s.install.generation.unwrap_or_else(unknown),
                    s.controller.verdict.unwrap_or_else(unknown),
                    stale
                ),
            )
        }
        // Exit 2 with `installed no` is still "not installed", with exit 2 as
        // status gave it (the contract: 2 wins over 1).
        View::NotInstalled { hint, unreadable } => {
            let mut line = "not installed".to_string();
            if !unreadable.is_empty() {
                let rows: Vec<String> = unreadable.iter().map(|u| format!("{}: {}", u.group, u.reason)).collect();
                line = format!("{line}; unreadable: {}", rows.join("; "));
            }
            if let Some(h) = hint {
                line = format!("{line}; install with: {h}");
            }
            (if unreadable.is_empty() { 1 } else { 2 }, line)
        }
        View::Unreadable(s) => {
            let rows: Vec<String> =
                s.unreadable.iter().map(|u| format!("{}: {}", u.group, u.reason)).collect();
            (2, format!("unreadable: {}", rows.join("; ")))
        }
        View::Error(msg) => {
            let stderr = String::from_utf8_lossy(&out.stderr);
            match stderr.lines().find(|l| !l.trim().is_empty()) {
                Some(l) => (2, format!("error: {msg} ({})", l.trim())),
                None => (2, format!("error: {msg}")),
            }
        }
    }
}

fn run_check() -> i32 {
    let (code, line) = match words::status_argv() {
        Ok(argv) => check(&argv),
        Err(nf) => (1, format!("nice-dns command not found: looked for {}", nf.primary.display())),
    };
    println!("{line}");
    code
}

/// The application. The hooks run `unique = false`, so a window already open
/// in the session is never handed their work.
fn application(unique: bool) -> adw::Application {
    let flags = if unique { gio::ApplicationFlags::empty() } else { gio::ApplicationFlags::NON_UNIQUE };
    adw::Application::builder().application_id("org.nice_dns.Gui").flags(flags).build()
}

/// The window: the status, refreshed every few seconds.
fn run_window() -> ExitCode {
    if let Err(code) = display_or_exit() {
        return code;
    }
    let app = application(true);
    // The window's handlers and its refresh timer hold it weakly: this is the
    // one strong hold, for as long as the application runs. A second launch
    // raises the window already open.
    let held: RefCell<Option<Rc<window::Ui>>> = RefCell::new(None);
    app.connect_activate(move |app| {
        if let Some(ui) = held.borrow().as_ref() {
            ui.window.present();
            return;
        }
        let ui = window::Ui::new(app);
        ui.start_refreshing();
        ui.window.present();
        *held.borrow_mut() = Some(ui);
    });
    // GTK is given no arguments: ours were parsed above.
    app.run_with_args::<&str>(&[])
}

/// The flags after `--screenshot <png>`, each at most once.
#[derive(Debug, Default, PartialEq, Eq)]
struct Shot {
    /// `--view settings`: with Settings open (`main`: without).
    settings: Option<bool>,
    dark: bool,
    /// The window's width; its smallest is 360.
    width: Option<i32>,
    /// An action to start, with no dialog, so the bar can be drawn running,
    /// finished or failed.
    run: Option<String>,
}

/// `--screenshot <png> [--view main|settings] [--dark] [--width <px>] [--run
/// <id>]`: read the status once, show the window, render it into `png` and
/// exit (0, or 1 with the reason on stderr). A hook for tests and proofs; it
/// needs a display (Xvfb will do).
fn run_screenshot(png: PathBuf, shot: Shot) -> ExitCode {
    if let Err(code) = display_or_exit() {
        return code;
    }
    // Never the desktop's own appearance: a picture is the same everywhere.
    let scheme = if shot.dark { adw::ColorScheme::ForceDark } else { adw::ColorScheme::ForceLight };
    adw::StyleManager::default().set_color_scheme(scheme);
    let app = application(false);
    let code = Rc::new(Cell::new(1i32));
    let c = Rc::clone(&code);
    app.connect_activate(move |app| {
        let ui = window::Ui::new(app);
        if let Some(w) = shot.width {
            ui.set_width(w);
        }
        let (page, status) = page::read_page();
        ui.show(page, status);
        ui.window.present();
        if let Some(id) = &shot.run {
            ui.run(id, None);
        }
        let (app, c, png) = (app.clone(), Rc::clone(&c), png.clone());
        // Give the window a frame or two to lay out before rendering it (and
        // a running action a moment to say something).
        let (settings, wait) = (shot.settings == Some(true), if shot.run.is_some() { 1600 } else { 800 });
        glib::spawn_future_local(async move {
            let pause = |ms| glib::timeout_future(Duration::from_millis(ms));
            // A busy machine draws the window late.
            for _ in 0..50 {
                if ui.has_drawn() {
                    break;
                }
                pause(100).await;
            }
            if settings {
                ui.open_settings();
            }
            pause(wait).await;
            match ui.save_png(&png) {
                Ok(()) => c.set(0),
                Err(e) => eprintln!("nice-dns-gui: screenshot: {e}"),
            }
            ui.window.destroy();
            app.quit();
        });
    });
    app.run_with_args::<&str>(&[]);
    ExitCode::from(code.get())
}

/// The rest of `--probe <id>` once the `before` report is out: the click,
/// the reports while it runs, and the last report when the window settles.
fn probe_pick(ui: Rc<window::Ui>, app: adw::Application, c: Rc<Cell<i32>>, id: String) {
    if id == "bridges-on" || id == "bridges-off" {
        walk(ui.window.upcast_ref(), &mut |w| {
            if let Some(sw) = w.downcast_ref::<adw::SwitchRow>() {
                if sw.widget_name() == "bridges" {
                    sw.set_active(id == "bridges-on");
                }
            }
        });
    } else if let Some((sel, idx)) = words::selector_for(&id) {
        let want = format!("selector-{}", sel.kind);
        ui.walk(&mut |w| {
            if let Some(c) = w.downcast_ref::<adw::ComboRow>() {
                if c.widget_name() == want {
                    c.set_selected(idx as u32);
                }
            }
        });
        println!("{}", probe_report(&ui, "question"));
        let cancel = std::env::var("NICE_DNS_GUI_PROBE_ANSWER").is_ok_and(|a| a == "cancel");
        click_in_dialog(&ui, if cancel { "Not now" } else { "Switch" });
    } else {
        ui.act(&id);
        if id == "reinstall" {
            click_in_dialog(&ui, "Reinstall");
        }
    }
    println!("{}", probe_report(&ui, "during"));
    if ui.is_busy() {
        // A second click while it runs: one that would open a dialog.
        ui.act("uninstall");
        println!("{}", probe_report(&ui, "second"));
        // Closing while it runs is refused.
        ui.window.close();
        println!("close-while-busy: {}", if ui.window.is_visible() { "refused" } else { "closed" });
    }
    let started = std::time::Instant::now();
    let mut steps = ui.steps_summary();
    glib::timeout_add_local(Duration::from_millis(100), move || {
        let now = ui.steps_summary();
        if now != steps {
            println!("steps: {now}");
            steps = now;
        }
        if !ui.settled() && started.elapsed() < Duration::from_secs(60) {
            return glib::ControlFlow::Continue;
        }
        if ui.settled() {
            println!("{}", probe_report(&ui, "after"));
            println!("pane: {}", ui.pane.text().lines().last().unwrap_or(""));
            println!("bar: {}", ui.bar_summary());
            println!("log: {}", ui.pane.text().replace('\n', "|"));
            println!("toast: {}", ui.last_toast());
            c.set(0);
        } else {
            eprintln!("nice-dns-gui: the window did not settle within 60 s");
            c.set(3);
        }
        if let Some(d) = ui.window.visible_dialog() {
            d.force_close();
        }
        ui.window.destroy();
        app.quit();
        glib::ControlFlow::Break
    });
}

/// `NICE_DNS_GUI_PROBE_REDRAW=1` with a selector id: before the pick, a status
/// read that changes the page must leave the person's selector alone. First
/// with Settings only open (`read: same=<yes|no> said=<text> now=<text>`, the
/// text of its row about updates before and after), then with its list open (`popup: opened=<yes|no> same=<yes|no> open=<yes|no>`;
/// `opened` is whether the list opened before the read), then with the
/// switch question open (`redraw: same=<yes|no> <kind>=<value> dialog=<heading>`),
/// which it then answers Not now. `same` is whether the selector is still the
/// widget the person was using.
fn probe_redraws(ui: Rc<window::Ui>, kind: &'static str, idx: usize, then: impl FnOnce() + 'static) {
    glib::spawn_future_local(async move {
        let settle = || glib::timeout_future(Duration::from_millis(1500));
        let id_of = |ui: &window::Ui| find_combo(ui, kind).map(|c| c.as_ptr() as usize);
        let popover_of = |ui: &window::Ui| {
            find_combo(ui, kind).and_then(|c| {
                let mut p = None;
                walk(c.upcast_ref(), &mut |w| {
                    if p.is_none() {
                        p = w.downcast_ref::<gtk4::Popover>().cloned();
                    }
                });
                p
            })
        };
        let row = |ui: &window::Ui| ui.updates_summary();
        let (before, said) = (id_of(&ui), row(&ui));
        ui.refresh();
        settle().await;
        println!("read: same={} said={} now={}", yes(before.is_some() && id_of(&ui) == before), said, row(&ui));
        let popover = popover_of(&ui);
        let before = id_of(&ui);
        // Wait until the list is really open (a loaded host maps it late).
        for _ in 0..20 {
            match &popover {
                Some(p) if !p.is_visible() => p.popup(),
                _ => break,
            }
            glib::timeout_future(Duration::from_millis(150)).await;
        }
        let opened = popover.as_ref().is_some_and(|p| p.is_visible());
        settle().await;
        ui.refresh();
        settle().await;
        // The list the person sees: the one under the selector drawn now.
        let open = popover_of(&ui).is_some_and(|p| p.is_visible());
        println!("popup: opened={} same={} open={}", yes(opened), yes(before.is_some() && id_of(&ui) == before), yes(open));
        if let Some(p) = popover_of(&ui) {
            p.popdown();
        }
        settle().await;
        if let Some(c) = find_combo(&ui, kind) {
            c.set_selected(idx as u32);
        }
        let before = id_of(&ui);
        ui.refresh();
        settle().await;
        let dialog = ui.window.visible_dialog().and_then(|d| d.downcast::<adw::AlertDialog>().ok()).and_then(|d| d.heading());
        println!(
            "redraw: same={} {kind}={} dialog={}",
            yes(before.is_some() && id_of(&ui) == before),
            selector_value(&ui, kind),
            dialog.map_or("none".to_string(), |h| h.replace(' ', "_"))
        );
        click_in_dialog(&ui, "Not now");
        settle().await;
        then();
    });
}

fn yes(b: bool) -> &'static str {
    if b {
        "yes"
    } else {
        "no"
    }
}

/// The Proxy or Pi-hole selector (`kind`) on the window, if it is drawn.
fn find_combo(ui: &window::Ui, kind: &str) -> Option<adw::ComboRow> {
    let want = format!("selector-{kind}");
    let mut found = None;
    ui.walk(&mut |w| {
        if let Some(c) = w.downcast_ref::<adw::ComboRow>() {
            if c.widget_name() == want {
                found = Some(c.clone());
            }
        }
    });
    found
}

/// `--run-action <id> --exit`: show the window, run action `id` with no
/// dialog, print the log pane's text on stdout and exit with the action's
/// status. A hook for tests and proofs; it needs a display (Xvfb will do).
fn run_action(id: String) -> ExitCode {
    if actions::lookup(&id).and_then(|a| a.program).is_none() {
        eprintln!("nice-dns-gui: '{id}' is not an action that runs a command");
        return ExitCode::from(2);
    }
    if let Err(code) = display_or_exit() {
        return code;
    }
    let app = application(false);
    let code = Rc::new(Cell::new(1i32));
    let c = Rc::clone(&code);
    app.connect_activate(move |app| {
        let ui = window::Ui::new(app);
        let (page, status) = page::read_page();
        ui.show(page, status);
        ui.window.present();
        let (app, c, pane_ui) = (app.clone(), Rc::clone(&c), Rc::clone(&ui));
        ui.run_headless(
            &id,
            Rc::new(move |status| {
                print!("{}", pane_ui.pane.text());
                c.set(status);
                pane_ui.window.close();
                app.quit();
            }),
        );
    });
    app.run_with_args::<&str>(&[]);
    ExitCode::from(code.get().clamp(0, 255))
}

/// The window and the hooks need a display; without one GTK cannot start.
fn display_or_exit() -> Result<(), ExitCode> {
    gtk4::init().map_err(|e| {
        eprintln!("nice-dns-gui: no display: {e} (the window and the hooks need one; Xvfb will do)");
        ExitCode::from(2)
    })
}

/// Every widget under `w`, `w` first.
fn walk(w: &gtk4::Widget, f: &mut dyn FnMut(&gtk4::Widget)) {
    f(w);
    let mut child = w.first_child();
    while let Some(c) = child {
        walk(&c, f);
        child = c.next_sibling();
    }
}

/// What a test reads off the window: the controls (action buttons, the
/// bridges and automatic-checks switches and the selectors) and how many are
/// disabled, the bridges switch, the open dialog, the status level and how
/// many parts are dimmed (old results).
fn probe_report(ui: &window::Ui, when: &str) -> String {
    let (mut controls, mut disabled, mut greyed) = (0, 0, 0);
    let mut fixes: Vec<String> = Vec::new();
    let mut switch = "none".to_string();
    ui.walk(&mut |w| {
        let name = w.widget_name();
        if name == "bridges" || name == "auto-checks" || name.starts_with("fix-") || name.starts_with("selector-") || offers_action(w, &name) {
            controls += 1;
            if !w.is_sensitive() {
                disabled += 1;
            }
        }
        if let Some(sw) = w.downcast_ref::<adw::SwitchRow>() {
            if name == "bridges" {
                switch = if sw.is_active() { "on" } else { "off" }.into();
            }
        }
        if let Some(id) = name.strip_prefix("fix-") {
            fixes.push(id.into());
        }
        if w.has_css_class("nd-dim") {
            greyed += 1;
        }
    });
    let (proxy, pihole) = (selector_value(ui, "proxy"), selector_value(ui, "pihole"));
    let alert = ui.window.visible_dialog().and_then(|d| d.downcast::<adw::AlertDialog>().ok());
    let dialog = alert.as_ref().and_then(|d| d.heading()).map_or("none".to_string(), |h| h.replace(' ', "_"));
    let body = alert.as_ref().map_or(String::new(), |d| d.body().to_string());
    let fixes = if fixes.is_empty() { "none".to_string() } else { fixes.join(",") };
    format!(
        "{when}: controls={controls} disabled={disabled} switch={switch} proxy={proxy} pihole={pihole} greyed={greyed} fixes={fixes} step={} level={} dialog={dialog} page={} body={body}",
        ui.step_summary(),
        ui.level_summary(),
        ui.page_summary()
    )
}

/// Every text a person can see or scroll to on the window, `|` between two.
fn page_text(ui: &window::Ui) -> String {
    let mut out = Vec::new();
    walk(ui.window.upcast_ref(), &mut |w| {
        if let Some(l) = w.downcast_ref::<gtk4::Label>().filter(|l| l.is_mapped() && !l.text().is_empty()) {
            out.push(l.text().replace('\n', " "));
        }
    });
    out.join("|")
}

/// The checks listed in `group` (a step's word, or `other`): `<id>=<reason>`,
/// `|` between two.
fn checks_in(ui: &window::Ui, group: &str) -> String {
    let want = format!("checks:{group}");
    let mut out = Vec::new();
    walk(ui.window.upcast_ref(), &mut |list| {
        if list.widget_name() == want {
            walk(list, &mut |w| {
                if let (Some(id), Some(r)) = (w.widget_name().strip_prefix("check:"), w.downcast_ref::<adw::ActionRow>()) {
                    out.push(format!("{id}={}", r.subtitle().unwrap_or_default()));
                }
            });
        }
    });
    out.join("|")
}

/// `--probe steps`: give each step of the lookup path the keyboard focus,
/// press it as Enter does and print the checks under it (`step <id>: ...`),
/// then those of the last group (`other: ...`); the last step pressed again
/// prints `closed: ` and what is still under it.
fn probe_steps(ui: Rc<window::Ui>, app: adw::Application, c: Rc<Cell<i32>>) {
    glib::spawn_future_local(async move {
        let press = |id: &'static str| {
            let (want, mut found) = (format!("step:{id}"), None);
            walk(ui.window.upcast_ref(), &mut |w| {
                if w.widget_name() == want {
                    found = Some(w.clone());
                }
            });
            // GTK holds a button down for 250 ms when a key presses it.
            let pressed = found.is_some_and(|w| w.grab_focus() && w.activate());
            async move {
                glib::timeout_future(Duration::from_millis(400)).await;
                pressed
            }
        };
        let mut ok = true;
        // The one open by itself is closed first, so that each press opens.
        if let Some(open) = NodeId::ALL.iter().map(|n| n.id()).find(|id| *id == ui.step_summary()) {
            ok &= press(open).await;
        }
        for n in NodeId::ALL {
            ok &= press(n.id()).await;
            println!("step {}: {}", n.id(), checks_in(&ui, ui.step_summary()));
        }
        println!("other: {}", checks_in(&ui, "other"));
        ok &= press(NodeId::Resolver.id()).await;
        println!("closed: {}", checks_in(&ui, NodeId::Resolver.id()));
        c.set(if ok { 0 } else { 3 });
        ui.window.destroy();
        app.quit();
    });
}

/// A widget that offers action `name`: a hidden banner offers nothing.
fn offers_action(w: &gtk4::Widget, name: &str) -> bool {
    actions::lookup(name).is_some() && w.downcast_ref::<adw::Banner>().is_none_or(|b| b.is_revealed())
}

/// The actions the page and Settings offer by a control of their own (the
/// card's button is a shortcut), `,` between two.
fn offers(ui: &window::Ui) -> (String, String) {
    let (mut page, mut settings) = (Vec::new(), Vec::new());
    ui.walk(&mut |w| {
        let name = w.widget_name();
        let out = if w.ancestor(adw::PreferencesPage::static_type()).is_some() { &mut settings } else { &mut page };
        match name.as_str() {
            "bridges" => out.extend(page::BRIDGES_ACTIONS.map(String::from)),
            "auto-checks" => out.extend(page::AUTO_ACTIONS.map(String::from)),
            n if offers_action(w, n) => out.push(n.into()),
            n => {
                if let Some(sel) = n.strip_prefix("selector-").and_then(|k| [words::PROXY, words::PIHOLE].into_iter().find(|s| s.kind == k)) {
                    out.extend(sel.actions.map(String::from));
                }
            }
        }
    });
    (page.join(","), settings.join(","))
}

/// The value a selector (`proxy` or `pihole`) shows, or `none`.
fn selector_value(ui: &window::Ui, kind: &str) -> String {
    let want = format!("selector-{kind}");
    let mut value = "none".to_string();
    ui.walk(&mut |w| {
        if let Some(c) = w.downcast_ref::<adw::ComboRow>() {
            if c.widget_name() == want {
                if let Some(s) = c.selected_item().and_downcast::<gtk4::StringObject>() {
                    value = s.string().to_string();
                }
            }
        }
    });
    value
}

/// Click the button labelled `label` in the open dialog, as a person would.
fn click_in_dialog(ui: &window::Ui, label: &str) {
    if let Some(d) = ui.window.visible_dialog() {
        walk(d.upcast_ref(), &mut |w| {
            if let Some(b) = w.downcast_ref::<gtk4::Button>() {
                if b.label().as_deref() == Some(label) {
                    b.emit_clicked();
                }
            }
        });
    }
}

/// `--probe <id>`: a test hook for the window's own behaviour. It shows the
/// status, prints a report, clicks `id` the way a person would (the switch for
/// `bridges-on`/`bridges-off`; the Proxy or Pi-hole selector for the four
/// selector ids, which prints a `question` report with the dialog open and
/// then answers it: Switch, or Not now when `NICE_DNS_GUI_PROBE_ANSWER` is
/// `cancel`; otherwise the action, dialogs included, the reinstall's
/// answered), prints a report while it runs, the bar's step list each time it
/// changes (`steps: ...`), clicks Uninstall (one action at a time: that
/// second click must open no dialog and start nothing) and tries to close the window (refused
/// while an action runs), waits until the action has ended and the
/// status was read again, prints a last report with the pane's last line, and
/// exits 0 (3 when it never settles within 60 s). It needs a display. With
/// `steps` for the id it opens the lookup path instead (`probe_steps`).
fn run_probe(id: String) -> ExitCode {
    if let Err(code) = display_or_exit() {
        return code;
    }
    let app = application(false);
    let code = Rc::new(Cell::new(1i32));
    let c = Rc::clone(&code);
    app.connect_activate(move |app| {
        let ui = window::Ui::new(app);
        let (page, status) = page::read_page();
        ui.show(page, status);
        ui.window.present();
        // The selectors are in Settings: a list only opens on what is shown.
        if words::selector_for(&id).is_some() {
            ui.open_settings();
        }
        let (app, c, id) = (app.clone(), Rc::clone(&c), id.clone());
        glib::timeout_add_local_once(Duration::from_millis(500), move || {
            println!("{}", probe_report(&ui, "before"));
            println!("text: {}", page_text(&ui));
            let (page, settings) = offers(&ui);
            println!("offers page: {page}");
            println!("offers settings: {settings}");
            let redraw = std::env::var("NICE_DNS_GUI_PROBE_REDRAW").is_ok_and(|v| v == "1");
            match words::selector_for(&id) {
                None if id == "steps" => probe_steps(ui, app, c),
                Some((sel, idx)) if redraw => {
                    let u = Rc::clone(&ui);
                    probe_redraws(u, sel.kind, idx, move || probe_pick(ui, app, c, id));
                }
                _ => probe_pick(ui, app, c, id),
            }
        });
    });
    app.run_with_args::<&str>(&[]);
    ExitCode::from(code.get())
}

/// The GTK renderer to set when the user set none: cairo. The window is a
/// page of rows, which cairo draws as well; GTK's GL renderers hang older
/// GPUs (an Intel GM965 hung and aborted in Mesa). A `GSK_RENDERER` the user
/// set is kept.
fn default_renderer(set: Option<&std::ffi::OsStr>) -> Option<&'static str> {
    match set {
        Some(v) if !v.is_empty() => None,
        _ => Some("cairo"),
    }
}

fn screenshot_flags(flags: &[&str]) -> Option<Shot> {
    let mut shot = Shot::default();
    let mut it = flags.iter();
    while let Some(flag) = it.next() {
        match *flag {
            "--dark" if !shot.dark => shot.dark = true,
            "--view" if shot.settings.is_none() => {
                shot.settings = Some(match *it.next()? {
                    "main" => false,
                    "settings" => true,
                    _ => return None,
                });
            }
            "--width" if shot.width.is_none() => {
                shot.width = Some(it.next()?.parse().ok().filter(|w| (window::MIN_WIDTH..=4000).contains(w))?);
            }
            "--run" if shot.run.is_none() => {
                let id = *it.next()?;
                actions::lookup(id).and_then(|a| a.program)?;
                shot.run = Some(id.to_string());
            }
            _ => return None,
        }
    }
    Some(shot)
}

fn main() -> ExitCode {
    // Before GTK starts, and while this process has one thread.
    if let Some(r) = default_renderer(std::env::var_os("GSK_RENDERER").as_deref()) {
        std::env::set_var("GSK_RENDERER", r);
    }
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.iter().map(String::as_str).collect::<Vec<_>>()[..] {
        [] => run_window(),
        ["--version"] => {
            println!("nice-dns-gui {}", env!("CARGO_PKG_VERSION"));
            ExitCode::SUCCESS
        }
        ["--check"] => ExitCode::from(run_check()),
        ["--screenshot", png, ref flags @ ..] => match screenshot_flags(flags) {
            Some(shot) => run_screenshot(PathBuf::from(png), shot),
            None => {
                eprintln!("{USAGE}");
                ExitCode::from(2)
            }
        },
        ["--run-action", id, "--exit"] => run_action(id.to_string()),
        // Like --run-action: only actions that run a command.
        ["--probe", id] if *id == *"steps" || actions::lookup(id).and_then(|a| a.program).is_some() => run_probe(id.to_string()),
        _ => {
            eprintln!("{USAGE}");
            ExitCode::from(2)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fake(fixture: &str, exit: i32) -> Vec<String> {
        let dir = concat!(env!("CARGO_MANIFEST_DIR"), "/../share/fixtures");
        let fx = if fixture == "-" { "-".to_string() } else { format!("{dir}/{fixture}") };
        vec![format!("{dir}/fake-status.sh"), fx, exit.to_string()]
    }

    #[test]
    fn window_screenshot_flags() {
        assert_eq!(screenshot_flags(&[]), Some(Shot::default()));
        assert_eq!(screenshot_flags(&["--view", "settings"]), Some(Shot { settings: Some(true), ..Shot::default() }));
        assert_eq!(
            screenshot_flags(&["--run", "restart", "--dark", "--view", "main", "--width", "360"]),
            Some(Shot { settings: Some(false), dark: true, width: Some(360), run: Some("restart".into()) })
        );
        assert_eq!(screenshot_flags(&["--view", "nope"]), None);
        assert_eq!(screenshot_flags(&["--view"]), None);
        assert_eq!(screenshot_flags(&["--width", "359"]), None, "narrower than the window gets");
        assert_eq!(screenshot_flags(&["--width", "wide"]), None);
        assert_eq!(screenshot_flags(&["--dark", "--dark"]), None);
        assert_eq!(screenshot_flags(&["--run", "open-admin"]), None, "an action that runs no command");
        assert_eq!(screenshot_flags(&["--view", "settings", "--view", "main"]), None);
        assert_eq!(screenshot_flags(&["--other"]), None);
    }

    #[test]
    fn window_renderer_defaults_to_cairo_and_keeps_the_users_choice() {
        use std::ffi::OsStr;
        assert_eq!(default_renderer(None), Some("cairo"));
        assert_eq!(default_renderer(Some(OsStr::new(""))), Some("cairo"));
        assert_eq!(default_renderer(Some(OsStr::new("ngl"))), None);
        assert_eq!(default_renderer(Some(OsStr::new("cairo"))), None);
    }

    #[test]
    fn contract_check_installed_exits_0_naming_generation_verdict_and_staleness() {
        let (code, line) = check(&fake("status-installed.tsv", 0));
        assert_eq!(code, 0);
        assert_eq!(line, "installed: generation 20261109T180318Z-nogit0000000; controller OK, fresh");
        let (code, line) = check(&fake("status-stale.tsv", 0));
        assert_eq!(code, 0);
        assert!(line.ends_with("controller OK, stale 942s"), "{line}");
    }

    #[test]
    fn contract_check_not_installed_exits_1_with_the_hint() {
        let (code, line) = check(&fake("status-not-installed.tsv", 1));
        assert_eq!(code, 1);
        assert!(line.starts_with("not installed; install with: curl -fsSL "), "{line}");
    }

    #[test]
    fn contract_check_not_installed_with_an_unreadable_file_exits_2_and_says_not_installed() {
        let dir = std::env::temp_dir().join(format!("nice-dns-gui-check-ni-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let f = dir.join("ni-unreadable.tsv");
        let text = include_str!("../../share/fixtures/status-not-installed.tsv");
        std::fs::write(&f, format!("{text}bridges\tunreadable\t~/x: permission denied\n")).unwrap();
        let mut argv = fake("-", 2);
        argv[1] = f.to_string_lossy().into_owned();
        let (code, line) = check(&argv);
        assert_eq!(code, 2);
        assert!(line.starts_with("not installed; unreadable: bridges: ~/x: permission denied; install with: curl "), "{line}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn contract_check_failures_exit_2() {
        assert_eq!(check(&fake("-", 2)).0, 2);
        assert_eq!(check(&fake("status-installed.tsv", 5)).0, 2);
        assert_eq!(check(&["/nonexistent/nice-dns".to_string()]).0, 2);
        assert_eq!(check(&[]).0, 2);
    }

    #[test]
    fn contract_check_unreadable_and_refused_schema_exit_2() {
        let installed = include_str!("../../share/fixtures/status-installed.tsv");
        let dir = std::env::temp_dir().join(format!("nice-dns-gui-check-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let unreadable = dir.join("unreadable.tsv");
        std::fs::write(
            &unreadable,
            installed.replacen("bridges\tcount\t7\n", "bridges\tunreadable\t~/x: permission denied\n", 1),
        )
        .unwrap();
        let wrong = dir.join("wrong.tsv");
        std::fs::write(&wrong, installed.replacen(model::SCHEMA, "nice-dns-status/2", 1)).unwrap();

        let mut argv = fake("-", 2);
        argv[1] = unreadable.to_string_lossy().into_owned();
        assert_eq!(check(&argv), (2, "unreadable: bridges: ~/x: permission denied".into()));
        argv[1] = wrong.to_string_lossy().into_owned();
        argv[2] = "0".into();
        let (code, line) = check(&argv);
        assert_eq!(code, 2);
        assert!(line.contains("nice-dns-status/2"), "{line}");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
