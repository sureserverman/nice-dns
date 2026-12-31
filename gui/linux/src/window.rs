//! The status window: one page built from `page::describe`, Settings behind
//! the gear, and the actions a person starts; read again every 5 s. The window
//! reports what the command says and never changes the install itself
//! (DEC-018): every change is an action the person starts.

use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::path::Path;
use std::rc::Rc;
use std::time::Duration;

use adw::prelude::*;
use gtk4 as gtk;
use gtk::{gio, glib};
use libadwaita as adw;

use crate::action_bar::Bar;
use crate::log_pane::LogPane;
use crate::page::{open_step, read_page, step_name, Body, Card, Check, Page, Setup, AUTO_ACTIONS, BRIDGES_ACTIONS, INSTALL_ACTION};
use nice_dns_core::actions::{self, Choices};
use nice_dns_core::level::{self, Level, NodeId, Severity, Tint};
use nice_dns_core::model::Status;
use nice_dns_core::runner::{self, Event, Exit, Stream};
use nice_dns_core::steps;
use nice_dns_core::words::{self, selector_for, Selector};

/// How often the window reads `nice-dns status --tsv` again.
pub const REFRESH: Duration = Duration::from_secs(5);

/// How many output lines the pane takes per 50 ms tick.
const LINES_PER_TICK: usize = 200;

/// The narrowest the window gets, and the width up to which the page is
/// stacked for a narrow one.
pub const MIN_WIDTH: i32 = 360;
const NARROW: i32 = 620;

/// Called with the action's exit status when `--run-action` ran it.
pub type OnDone = Rc<dyn Fn(i32)>;

pub struct Ui {
    pub window: adw::ApplicationWindow,
    /// The page.
    scroll: gtk::ScrolledWindow,
    /// Says that a different version is available, and offers it.
    banner: adw::Banner,
    /// Opens Settings; there only while a stack is installed.
    gear: gtk::Button,
    /// Settings, kept while closed: it is drawn with the page.
    settings: adw::PreferencesDialog,
    settings_page: RefCell<Option<adw::PreferencesPage>>,
    /// What Settings shows now, so that a status read which changes only the
    /// page leaves an open dialog alone.
    settings_shown: RefCell<Option<(Setup, bool)>>,
    /// Its row about updates: the time in it changes by itself.
    updates_row: RefCell<Option<adw::ActionRow>>,
    /// The card's repair line: its time alone changes at every read.
    repair_line: RefCell<Option<gtk::Label>>,
    narrow: Cell<bool>,
    /// The step of the lookup path whose checks are open, and the step of the
    /// problem shown last.
    step: Cell<Option<NodeId>>,
    problem_step: Cell<Option<NodeId>>,
    toasts: adw::ToastOverlay,
    /// The running or last action's output.
    pub pane: LogPane,
    /// The bar at the bottom while an action runs and after it ends, and
    /// the drawer with the pane's output.
    bar: Rc<Bar>,
    shown: RefCell<Option<Page>>,
    pub status: RefCell<Option<Status>>,
    reading: Cell<bool>,
    /// Bumped when an action ends: a read that began before it is dropped.
    read_gen: Cell<u64>,
    /// An action is running: buttons and the switch are disabled, one action
    /// at a time.
    busy: Cell<bool>,
    /// Set by `--run-action`: no dialogs, and this is told the exit status.
    headless: RefCell<Option<OnDone>>,
    /// When a close was refused while an action ran.
    close_asked: Cell<Option<std::time::Instant>>,
    /// The bridges mode a running bridges-on/off asked for: the switch shows
    /// it until the status says what came of it.
    bridges_pending: Cell<Option<bool>>,
    /// The same for the automatic-checks switch (health-start / health-stop).
    auto_pending: Cell<Option<bool>>,
    /// The selector pick a running switch asked for (selector kind, choice
    /// index): the selector shows it until the status says what came of it.
    selector_pending: Cell<Option<(&'static str, usize)>>,
    /// While a selector's list or the switch question is open, a redraw would
    /// replace the selector under the person: `show` keeps the latest page in
    /// `held` instead, and it is drawn when the last hold is released.
    holds: Cell<u32>,
    held: RefCell<Option<(Page, Option<Status>)>>,
    /// The last toast's text (the probe hook reports it).
    last_toast: RefCell<String>,
    /// Which expanders the person opened or closed: a redraw keeps them.
    open: RefCell<HashMap<String, bool>>,
}

/// `w` and every widget under it.
fn walk_widgets(w: &gtk::Widget, f: &mut dyn FnMut(&gtk::Widget)) {
    f(w);
    let mut child = w.first_child();
    while let Some(c) = child {
        walk_widgets(&c, f);
        child = c.next_sibling();
    }
}

impl Ui {
    pub fn new(app: &adw::Application) -> Rc<Ui> {
        crate::theme::init();

        let scroll = gtk::ScrolledWindow::builder().hscrollbar_policy(gtk::PolicyType::Never).vexpand(true).build();
        let loading = adw::StatusPage::builder().title("Reading the status").description("nice-dns status --tsv").build();
        let spin = gtk::Spinner::builder().spinning(true).halign(gtk::Align::Center).width_request(32).height_request(32).build();
        loading.set_child(Some(&spin));
        scroll.set_child(Some(&loading));

        let header = adw::HeaderBar::builder().show_title(false).build();
        let name = gtk::Label::new(Some("nice-dns"));
        name.add_css_class("heading");
        name.set_margin_start(8);
        header.pack_start(&name);
        let gear = gtk::Button::builder().icon_name("emblem-system-symbolic").tooltip_text("Settings").visible(false).build();
        gear.set_widget_name("settings");
        gear.update_property(&[gtk::accessible::Property::Label("Settings")]);
        header.pack_end(&gear);
        let banner = adw::Banner::builder().title("A different version is available").button_label("Install\u{2026}").build();
        banner.set_widget_name("update");
        let settings = adw::PreferencesDialog::builder().title("Settings").content_width(600).build();

        let pane = LogPane::new();
        let bar = Bar::new(pane.widget.upcast_ref());

        let toasts = adw::ToastOverlay::new();
        toasts.set_child(Some(&scroll));
        let view = adw::ToolbarView::new();
        view.add_top_bar(&header);
        view.add_top_bar(&banner);
        view.set_content(Some(&toasts));
        view.add_bottom_bar(&bar.widget);

        let window = adw::ApplicationWindow::builder()
            .application(app)
            .title("nice-dns")
            .icon_name("nice-dns")
            .default_width(760)
            .default_height(700)
            .width_request(MIN_WIDTH)
            .height_request(520)
            .content(&view)
            .build();

        let ui = Rc::new(Ui {
            window,
            scroll,
            banner,
            gear,
            settings,
            settings_page: RefCell::new(None),
            settings_shown: RefCell::new(None),
            updates_row: RefCell::new(None),
            repair_line: RefCell::new(None),
            narrow: Cell::new(false),
            step: Cell::new(None),
            problem_step: Cell::new(None),
            toasts,
            pane,
            bar,
            shown: RefCell::new(None),
            status: RefCell::new(None),
            reading: Cell::new(false),
            read_gen: Cell::new(0),
            busy: Cell::new(false),
            headless: RefCell::new(None),
            close_asked: Cell::new(None),
            bridges_pending: Cell::new(None),
            auto_pending: Cell::new(None),
            selector_pending: Cell::new(None),
            holds: Cell::new(0),
            held: RefCell::new(None),
            last_toast: RefCell::new(String::new()),
            open: RefCell::new(HashMap::new()),
        });
        let weak = Rc::downgrade(&ui);
        let manager = adw::StyleManager::default();
        ui.pane.restyle(manager.is_dark());
        manager.connect_dark_notify(move |m| {
            if let Some(ui) = weak.upgrade() {
                ui.pane.restyle(m.is_dark());
            }
        });
        let weak = Rc::downgrade(&ui);
        // A closed drawer has no height to scroll in.
        ui.bar.connect_opened(move || {
            if let Some(ui) = weak.upgrade() {
                ui.pane.scroll_to_end();
            }
        });
        let weak = Rc::downgrade(&ui);
        ui.banner.connect_button_clicked(move |_| {
            if let Some(ui) = weak.upgrade() {
                ui.act("update");
            }
        });
        let weak = Rc::downgrade(&ui);
        ui.gear.connect_clicked(move |_| {
            if let Some(ui) = weak.upgrade() {
                ui.open_settings();
            }
        });
        let small = adw::Breakpoint::new(adw::BreakpointCondition::new_length(
            adw::BreakpointConditionLengthType::MaxWidth,
            f64::from(NARROW),
            adw::LengthUnit::Px,
        ));
        for on in [true, false] {
            let weak = Rc::downgrade(&ui);
            // Not from inside the signal: it comes while the window is laid out.
            let set = move |_: &adw::Breakpoint| {
                let weak = weak.clone();
                glib::idle_add_local_once(move || {
                    if let Some(ui) = weak.upgrade() {
                        ui.set_narrow(on);
                        ui.redraw();
                    }
                });
            };
            if on {
                small.connect_apply(set);
            } else {
                small.connect_unapply(set);
            }
        }
        ui.window.add_breakpoint(small);
        // Closing the window would end this process and leave the running
        // command with no one reading its output, midway through (say) a
        // reinstall: the window stays until the action ends.
        let weak = Rc::downgrade(&ui);
        // A command that hangs (a dialog nobody answers) must not trap the
        // person: a second close within 10 s goes through.
        ui.window.connect_close_request(move |_| match weak.upgrade() {
            Some(ui) if ui.busy.get() => {
                let now = std::time::Instant::now();
                if ui.close_asked.get().is_some_and(|t| now.duration_since(t) < Duration::from_secs(10)) {
                    return glib::Propagation::Proceed;
                }
                ui.close_asked.set(Some(now));
                ui.toast("An action is running; close again to leave it running without this window");
                glib::Propagation::Stop
            }
            _ => glib::Propagation::Proceed,
        });
        ui
    }

    /// The page shown, in one line: `installed`, `not-installed` or
    /// `error: <message>`.
    pub fn page_summary(&self) -> String {
        match self.shown.borrow().as_ref() {
            Some(Page::Installed(_)) => "installed".into(),
            Some(Page::NotInstalled { .. }) => "not-installed".into(),
            Some(Page::Error(m)) => format!("error: {m}"),
            None => "none".into(),
        }
    }

    /// The status level of the page shown (`ok`, `attention`, ...), or `none`.
    pub fn level_summary(&self) -> &'static str {
        match self.shown.borrow().as_ref() {
            Some(Page::Installed(b)) => b.level.name(),
            Some(Page::NotInstalled { .. }) => Level::NotInstalled.name(),
            Some(Page::Error(_)) => Level::Error.name(),
            None => "none",
        }
    }

    /// The step whose checks are open.
    pub fn step_summary(&self) -> &'static str {
        self.step.get().map_or("none", NodeId::id)
    }

    /// What Settings says about the last update check.
    pub fn updates_summary(&self) -> String {
        self.updates_row.borrow().as_ref().and_then(|r| r.subtitle()).unwrap_or_default().replace(' ', "_")
    }

    /// The width the window opens with (the `--screenshot` hook).
    pub fn set_width(&self, w: i32) {
        self.window.set_default_width(w);
        self.set_narrow(w <= NARROW);
    }

    fn set_narrow(&self, on: bool) {
        self.narrow.set(on);
        self.bar.set_narrow(on);
    }

    /// Open Settings, when a stack is installed.
    pub fn open_settings(&self) {
        // Not `shown`: it is empty from an action's end to the next read.
        if self.gear.is_visible() {
            self.settings.present(Some(&self.window));
        }
    }

    /// Every widget of the window and of Settings, open or closed.
    pub fn walk(&self, f: &mut dyn FnMut(&gtk::Widget)) {
        walk_widgets(self.window.upcast_ref(), f);
        // A closed dialog does not hold its page among its children.
        if let Some(page) = self.settings_page.borrow().as_ref().filter(|p| !p.is_ancestor(&self.window)) {
            walk_widgets(page.upcast_ref(), f);
        }
    }

    /// Whether an action is running.
    pub fn is_busy(&self) -> bool {
        self.busy.get()
    }

    /// No action running, no read under way, and a page shown: what a test
    /// may inspect.
    pub fn settled(&self) -> bool {
        !self.busy.get() && !self.reading.get() && self.shown.borrow().is_some()
    }

    /// A button, the switch or the banner asked for action `id`. Actions
    /// that change the install ask first; the rest run at once.
    pub fn act(self: &Rc<Self>, id: &str) {
        if matches!(id, "open-admin" | "show-password-path") {
            return self.act_local(id);
        }
        if self.busy.get() {
            return self.toast("Another action is running");
        }
        if let Some((sel, idx)) = selector_for(id) {
            return self.ask_switch(sel, idx, None);
        }
        match id {
            "uninstall" => self.confirm_uninstall(),
            "reinstall" => self.choose_reinstall(),
            "update" => self.confirm_update(None),
            _ => self.run(id, None),
        }
    }

    /// `--run-action`: run `id` with no dialog (reinstall keeps the recorded
    /// choices) and call `done` with its exit status.
    pub fn run_headless(self: &Rc<Self>, id: &str, done: OnDone) {
        *self.headless.borrow_mut() = Some(done);
        self.run(id, None);
    }

    /// Run action `id` now, streaming its output into the pane.
    pub fn run(self: &Rc<Self>, id: &str, choices: Option<&Choices>) {
        // Every way in (a button, a dialog's answer, the hook) meets this:
        // one action at a time.
        if self.busy.get() {
            return self.toast("Another action is running");
        }
        let argv = match actions::argv(id, choices, runner::resolve) {
            Ok(Some(v)) => v,
            Ok(None) => return self.act_local(id),
            Err(e) => {
                self.pane.start(&[]);
                return self.end(id, Event::Failed(e));
            }
        };
        match id {
            "bridges-on" => self.bridges_pending.set(Some(true)),
            "bridges-off" => self.bridges_pending.set(Some(false)),
            "health-start" => self.auto_pending.set(Some(true)),
            "health-stop" => self.auto_pending.set(Some(false)),
            _ => {}
        }
        if let Some((sel, idx)) = selector_for(id) {
            self.selector_pending.set(Some((sel.kind, idx)));
        }
        self.set_busy(true);
        // What it does is said on the page.
        if self.settings.is_ancestor(&self.window) {
            self.settings.close();
        }
        self.pane.start(&argv);
        // The first install has nothing to come back to.
        let note = if id == INSTALL_ACTION { "" } else { "If a step fails, your current setup comes back." };
        self.bar.running(&words::running_title(id), note);
        let rx = match runner::spawn(&argv) {
            Ok(rx) => rx,
            Err(e) => return self.end(id, Event::Failed(e.to_string())),
        };
        let (ui, id) = (Rc::clone(self), id.to_string());
        // At most LINES_PER_TICK lines each 50 ms, scrolled once: a chatty
        // command cannot hold the main loop.
        glib::timeout_add_local(Duration::from_millis(50), move || {
            let mut added = false;
            for _ in 0..LINES_PER_TICK {
                match rx.try_recv() {
                    Ok(Event::Line(stream, text)) => {
                        ui.pane.line(stream, &text);
                        if let Some(s) = steps::parse(text.trim_end_matches('\r')).filter(|_| stream == Stream::Stdout) {
                            ui.bar.step(s);
                        }
                        added = true;
                    }
                    Ok(end) => {
                        ui.pane.scroll_to_end();
                        ui.end(&id, end);
                        return glib::ControlFlow::Break;
                    }
                    Err(std::sync::mpsc::TryRecvError::Empty) => break,
                    Err(std::sync::mpsc::TryRecvError::Disconnected) => {
                        ui.end(&id, Event::Failed("the command's output stopped with no exit".into()));
                        return glib::ControlFlow::Break;
                    }
                }
            }
            // Only new output scrolls: someone reading back is left there.
            if added {
                ui.pane.scroll_to_end();
            }
            glib::ControlFlow::Continue
        });
    }

    fn end(self: &Rc<Self>, id: &str, end: Event) {
        if let Event::Failed(msg) = &end {
            self.pane.line(Stream::Stderr, msg);
        }
        let said = self.pane.finish(id, &end);
        self.bridges_pending.set(None);
        self.auto_pending.set(None);
        // A switch that did not happen goes back at once; one that did stays
        // on the new value until the next status read says so.
        if !words::succeeded(id, &end) {
            self.selector_pending.set(None);
        }
        self.close_asked.set(None);
        // The bar says how it ended: a result, or "did not finish" with the
        // drawer open (a failure is no toast).
        if words::succeeded(id, &end) {
            let title = words::result_title(id, self.pane.last_stdout_line().as_deref());
            self.bar.finished(true, &title, &format!("Finished in {}. {said}", self.bar.took()));
        } else {
            self.bar.finished(false, &words::failed_title(id, &end), &said);
        }
        self.set_busy(false);
        let done = self.headless.borrow_mut().take();
        if let Some(done) = done {
            return done(match end {
                Event::Exit(Exit::Code(c)) => c,
                Event::Exit(Exit::Signal(s)) => 128 + s,
                _ => 1,
            });
        }
        // Re-read and redraw everything: a switch the command did not turn
        // goes back to what the status says. A read already under way is
        // from before the action and is dropped.
        self.read_gen.set(self.read_gen.get() + 1);
        self.shown.borrow_mut().take();
        self.settings_shown.borrow_mut().take();
        self.refresh();
        if id == "update-check" && matches!(end, Event::Exit(Exit::Code(10))) {
            // The commit this check found: its `available <commit>` line.
            let found = self.pane.last_line_with_prefix("available ").map(|l| l["available ".len()..].trim().to_string());
            self.confirm_update(found);
        }
    }

    fn set_busy(self: &Rc<Self>, busy: bool) {
        self.busy.set(busy);
        self.redraw();
    }

    /// Draw the page shown once more: something but the status changed.
    fn redraw(self: &Rc<Self>) {
        if self.holds.get() > 0 {
            // Redrawn on release; a later page already held is the one drawn.
            if self.held.borrow().is_none() {
                if let Some(page) = self.shown.borrow_mut().take() {
                    *self.held.borrow_mut() = Some((page, self.status.borrow().clone()));
                }
            }
            return;
        }
        let page = self.shown.borrow_mut().take();
        if let Some(page) = page {
            let status = self.status.borrow().clone();
            self.show(page, status);
        }
    }

    /// Hold redraws (see `holds`).
    fn hold(&self) {
        self.holds.set(self.holds.get() + 1);
    }

    /// Release a hold; the last one draws the latest held page: at once, or,
    /// from inside a signal of a widget the redraw would replace
    /// (`later`), on the main loop's next turn.
    fn release(self: &Rc<Self>, later: bool) {
        let n = self.holds.get().saturating_sub(1);
        self.holds.set(n);
        if n > 0 {
            return;
        }
        let ui = Rc::clone(self);
        let draw = move || {
            if ui.holds.get() == 0 {
                let held = ui.held.borrow_mut().take();
                if let Some((page, status)) = held {
                    ui.shown.borrow_mut().take();
                    ui.show(page, status);
                }
            }
        };
        if later {
            glib::idle_add_local_once(draw);
        } else {
            draw();
        }
    }

    /// Ask before a switch to `sel.choices[idx]`. `combo` is the selector the
    /// person used (none when the pick came from `act`): anything but Switch
    /// puts it back on the installed value and runs nothing.
    fn ask_switch(self: &Rc<Self>, sel: Selector, idx: usize, combo: Option<adw::ComboRow>) {
        let back = move || {
            if let (Some(c), Some(i)) = (&combo, sel.installed) {
                c.set_selected(i as u32);
            }
        };
        if self.busy.get() {
            back();
            return self.toast("Another action is running");
        }
        let d = adw::AlertDialog::new(
            Some(&format!("Switch {} to {}?", sel.subject, sel.choices[idx])),
            Some(
                "The stack is rebuilt from the kept source. This takes a few minutes and DNS stops briefly. \
                 The running stack stays if anything fails.",
            ),
        );
        d.add_responses(&[("cancel", "Not now"), ("switch", "Switch")]);
        d.set_response_appearance("switch", adw::ResponseAppearance::Suggested);
        d.set_close_response("cancel");
        let ui = Rc::clone(self);
        d.connect_response(None, move |_, r| {
            if r == "switch" {
                ui.run(sel.actions[idx], None);
            } else {
                back();
            }
            ui.release(false);
        });
        // The selector behind the question stays the one the person used.
        self.hold();
        d.present(Some(&self.window));
    }

    fn confirm_uninstall(self: &Rc<Self>) {
        let d = adw::AlertDialog::new(
            Some("Uninstall nice-dns?"),
            Some(
                "This removes the stack and what it keeps (Tor state, the Pi-hole lists, \
                 the admin password) and the nice-dns command, and gives DNS back to the \
                 system. Type uninstall to go ahead.",
            ),
        );
        let entry = gtk::Entry::builder().placeholder_text("uninstall").build();
        d.set_extra_child(Some(&entry));
        d.add_responses(&[("cancel", "Cancel"), ("uninstall", "Uninstall")]);
        d.set_response_appearance("uninstall", adw::ResponseAppearance::Destructive);
        d.set_response_enabled("uninstall", false);
        d.set_close_response("cancel");
        let dd = d.clone();
        entry.connect_changed(move |e| dd.set_response_enabled("uninstall", e.text() == "uninstall"));
        let ui = Rc::clone(self);
        d.connect_response(None, move |_, r| {
            if r == "uninstall" {
                ui.run("uninstall", None);
            }
        });
        d.present(Some(&self.window));
    }

    fn choose_reinstall(self: &Rc<Self>) {
        let rec = self.status.borrow().as_ref().map(|s| s.install.clone()).unwrap_or_default();
        // Choices the status could not tell (the install group unreadable)
        // are not guessed: the reinstall keeps the recorded ones.
        if rec.variant.is_none() || rec.pihole.is_none() {
            return self.confirm_plain_reinstall();
        }
        let variants = ["haproxy", "socat"];
        let flavours = ["standard", "hardened"];
        let pick = |list: &[&str], v: &Option<String>| {
            v.as_deref().and_then(|v| list.iter().position(|x| *x == v)).unwrap_or(0) as u32
        };
        let variant = gtk::DropDown::from_strings(&variants);
        variant.set_selected(pick(&variants, &rec.variant));
        let flavour = gtk::DropDown::from_strings(&flavours);
        flavour.set_selected(pick(&flavours, &rec.pihole));
        let branch = gtk::Entry::builder().text(rec.branch.clone().unwrap_or_else(|| "main".into())).build();
        let grid = gtk::Grid::builder().row_spacing(6).column_spacing(12).build();
        for (i, (name, w)) in [("Tor proxy", variant.upcast_ref::<gtk::Widget>()), ("Pi-hole image", flavour.upcast_ref()), ("Branch", branch.upcast_ref())]
            .into_iter()
            .enumerate()
        {
            grid.attach(&gtk::Label::builder().label(name).xalign(0.0).build(), 0, i as i32, 1, 1);
            grid.attach(w, 1, i as i32, 1, 1);
        }
        let d = adw::AlertDialog::new(
            Some("Reinstall nice-dns?"),
            Some("The new stack is prepared first; the running one is replaced only when it is ready, and comes back if anything fails."),
        );
        d.set_extra_child(Some(&grid));
        d.add_responses(&[("cancel", "Cancel"), ("reinstall", "Reinstall")]);
        d.set_response_appearance("reinstall", adw::ResponseAppearance::Suggested);
        d.set_close_response("cancel");
        let ui = Rc::clone(self);
        d.connect_response(None, move |_, r| {
            if r != "reinstall" {
                return;
            }
            let c = Choices {
                variant: variants[variant.selected() as usize % variants.len()].into(),
                pihole: flavours[flavour.selected() as usize % flavours.len()].into(),
                branch: branch.text().to_string(),
            };
            match c.words() {
                Ok(_) => ui.run("reinstall", Some(&c)),
                Err(e) => ui.toast(&format!("Not reinstalled: {e}")),
            }
        });
        d.present(Some(&self.window));
    }

    /// Reinstall with the recorded choices, asked first.
    fn confirm_plain_reinstall(self: &Rc<Self>) {
        let d = adw::AlertDialog::new(
            Some("Reinstall nice-dns?"),
            Some("The status does not say which choices are installed, so the reinstall keeps the recorded ones."),
        );
        d.add_responses(&[("cancel", "Cancel"), ("reinstall", "Reinstall")]);
        d.set_response_appearance("reinstall", adw::ResponseAppearance::Suggested);
        d.set_close_response("cancel");
        let ui = Rc::clone(self);
        d.connect_response(None, move |_, r| {
            if r == "reinstall" {
                ui.run("reinstall", None);
            }
        });
        d.present(Some(&self.window));
    }

    /// Ask before `nice-dns update`. `found`: the commit a check just found;
    /// otherwise the last check's, from the status.
    fn confirm_update(self: &Rc<Self>, found: Option<String>) {
        let commit = found.or_else(|| self.status.borrow().as_ref().and_then(|s| s.update.remote_commit.clone()));
        let body = match commit {
            Some(c) => format!(
                "The branch's commit {} is installed like a reinstall, with the recorded choices. The stack restarts.",
                level::short(&c)
            ),
            None => "The branch's current commit is installed like a reinstall, with the recorded choices. The stack restarts.".into(),
        };
        let d = adw::AlertDialog::new(Some("Install the update?"), Some(&body));
        d.add_responses(&[("cancel", "Not now"), ("update", "Install")]);
        d.set_response_appearance("update", adw::ResponseAppearance::Suggested);
        d.set_close_response("cancel");
        let ui = Rc::clone(self);
        d.connect_response(None, move |_, r| {
            if r == "update" {
                ui.run("update", None);
            }
        });
        d.present(Some(&self.window));
    }

    /// The actions that run no command: the admin page and the password path.
    pub fn act_local(self: &Rc<Self>, id: &str) {
        let admin = self.status.borrow().as_ref().map(|s| s.admin.clone()).unwrap_or_default();
        match id {
            "open-admin" => match admin.url {
                Some(url) => {
                    if let Err(e) = gio::AppInfo::launch_default_for_uri(&url, None::<&gio::AppLaunchContext>) {
                        self.toast(&format!("Could not open {url}: {e}"));
                    }
                }
                None => self.toast("The status names no admin page"),
            },
            "show-password-path" => match admin.password_path {
                Some(p) => self.reveal_password_file(&p),
                None => self.toast("The status names no password file"),
            },
            other => self.toast(&format!("{other}: not available here")),
        }
    }
    /// Show the admin password file in the file manager; when that cannot be
    /// done, say where it is, with a Copy button.
    fn reveal_password_file(self: &Rc<Self>, path: &str) {
        let weak = Rc::downgrade(self);
        let shown = path.to_string();
        gtk::FileLauncher::new(Some(&gio::File::for_path(path))).open_containing_folder(
            Some(&self.window),
            gio::Cancellable::NONE,
            move |res| {
                // A dismissed chooser is no failure.
                let Err(e) = res else { return };
                if e.matches(gtk::DialogError::Dismissed) {
                    return;
                }
                if let Some(ui) = weak.upgrade() {
                    ui.toast_with_copy(&format!("The admin password is in {shown}"), &shown);
                }
            },
        );
    }

    /// A toast with a Copy button that puts `copy` on the clipboard.
    fn toast_with_copy(&self, text: &str, copy: &str) {
        let t = adw::Toast::new(text);
        t.set_use_markup(false);
        t.set_timeout(15);
        t.set_button_label(Some("Copy"));
        let (clip, copy) = (self.window.clipboard(), copy.to_string());
        t.connect_button_clicked(move |_| clip.set_text(&copy));
        self.add_toast(text, t);
    }

    /// The bar in one line (the probe hook reports it).
    pub fn bar_summary(&self) -> String {
        self.bar.summary()
    }

    pub fn steps_summary(&self) -> String {
        self.bar.steps_summary()
    }

    pub fn toast(&self, text: &str) {
        let t = adw::Toast::new(text);
        t.set_use_markup(false);
        t.set_timeout(8);
        self.add_toast(text, t);
    }

    /// On Settings while it is open: it covers the page's own toasts.
    fn add_toast(&self, text: &str, t: adw::Toast) {
        *self.last_toast.borrow_mut() = text.to_string();
        if self.settings.is_mapped() {
            self.settings.add_toast(t);
        } else {
            self.toasts.add_toast(t);
        }
    }

    /// Show a page; a page equal to the one shown changes nothing. A different
    /// one is drawn anew, with the scroll position, the keyboard focus and the
    /// expanders the person opened as they were.
    pub fn show(self: &Rc<Self>, page: Page, status: Option<Status>) {
        if self.holds.get() > 0 {
            *self.held.borrow_mut() = Some((page, status));
            return;
        }
        *self.status.borrow_mut() = status;
        if self.shown.borrow().as_ref() == Some(&page) {
            return;
        }
        if self.show_repair_time(&page) {
            *self.shown.borrow_mut() = Some(page);
            return;
        }
        let focus = self.focus_name();
        let adj = self.scroll.vadjustment();
        let at = adj.value();
        self.repair_line.borrow_mut().take();
        let installed = matches!(page, Page::Installed(_));
        self.gear.set_visible(installed);
        self.banner.set_revealed(matches!(&page, Page::Installed(b) if b.different_version));
        self.banner.set_sensitive(!self.busy.get());
        if !installed && self.settings.is_ancestor(&self.window) {
            self.settings.close();
        }
        match &page {
            Page::Installed(b) => {
                self.step.set(open_step(self.step.get(), self.problem_step.replace(b.problem_step), b.problem_step));
                self.scroll.set_child(Some(&self.render_page(b)));
                self.render_settings(b);
                self.window.update_property(&[gtk::accessible::Property::Description(&b.subtitle)]);
            }
            Page::NotInstalled { hint, can_install, unreadable } => {
                let page = adw::StatusPage::builder()
                    .icon_name("network-offline-symbolic")
                    .title("nice-dns is not installed")
                    .description("Install it with this line in a terminal:")
                    .build();
                let column = gtk::Box::new(gtk::Orientation::Vertical, 12);
                column.set_halign(gtk::Align::Center);
                if let Some(h) = hint {
                    // Selectable, so it can be copied into a terminal; the
                    // button copies it for the person.
                    let line = gtk::Label::builder().label(h.as_str()).selectable(true).can_focus(false).wrap(true).wrap_mode(gtk::pango::WrapMode::WordChar).xalign(0.0).hexpand(true).build();
                    line.add_css_class("nd-record");
                    let copy = gtk::Button::with_label("Copy");
                    copy.set_valign(gtk::Align::Center);
                    let (weak, text) = (Rc::downgrade(self), h.clone());
                    copy.connect_clicked(move |_| {
                        if let Some(ui) = weak.upgrade() {
                            ui.copy_text(&text, "Install line copied");
                        }
                    });
                    let row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
                    row.append(&line);
                    row.append(&copy);
                    column.append(&row);
                }
                for u in unreadable {
                    let l = gtk::Label::builder().label(format!("Could not read {u}")).wrap(true).build();
                    l.add_css_class("error");
                    column.append(&l);
                }
                if *can_install {
                    let b = self.action_button(INSTALL_ACTION, "Install nice-dns");
                    b.add_css_class("suggested-action");
                    b.set_halign(gtk::Align::Center);
                    column.append(&b);
                }
                page.set_child(Some(&clamp(&column, 620)));
                self.scroll.set_child(Some(&page));
            }
            Page::Error(msg) => {
                let page = adw::StatusPage::builder()
                    .icon_name("dialog-error-symbolic")
                    .title("nice-dns cannot be read")
                    .description(glib::markup_escape_text(msg).as_str())
                    .build();
                let copy = gtk::Button::with_label("Copy details");
                copy.set_halign(gtk::Align::Center);
                let (weak, text) = (Rc::downgrade(self), msg.clone());
                copy.connect_clicked(move |_| {
                    if let Some(ui) = weak.upgrade() {
                        ui.copy_text(&text, "Details copied");
                    }
                });
                page.set_child(Some(&copy));
                self.scroll.set_child(Some(&page));
            }
        }
        glib::idle_add_local_once(move || adj.set_value(at));
        *self.shown.borrow_mut() = Some(page);
        if let Some(name) = focus {
            self.focus(&name);
        }
    }

    /// When `page` differs from the one shown only in how long the repair has
    /// run, say the new time in place: a redraw at every read would take a
    /// button away under the pointer.
    fn show_repair_time(&self, page: &Page) -> bool {
        let line_of = |p: &Page| match p {
            Page::Installed(b) => b.card.as_ref().and_then(|c| c.repair.clone()),
            _ => None,
        };
        let (shown, label) = (self.shown.borrow(), self.repair_line.borrow());
        let (Some(old), Some(label), Some(new)) = (shown.as_ref(), label.as_ref(), line_of(page)) else { return false };
        let mut same = old.clone();
        if let Page::Installed(b) = &mut same {
            if let Some(line) = b.card.as_mut().and_then(|c| c.repair.as_mut()) {
                line.clone_from(&new);
            }
        }
        if same != *page {
            return false;
        }
        label.set_text(&new);
        true
    }

    /// The name of the control with the keyboard focus. A widget that was
    /// given none is called after its type; one of its parents may have one.
    fn focus_name(&self) -> Option<String> {
        let mut w = gtk::prelude::GtkWindowExt::focus(&self.window);
        while let Some(x) = w {
            if x.widget_name() != x.type_().name() {
                return Some(x.widget_name().into());
            }
            w = x.parent();
        }
        None
    }

    fn focus(&self, name: &str) {
        let mut found = None;
        walk_widgets(self.window.upcast_ref(), &mut |w| {
            if found.is_none() && w.widget_name() == name {
                found = Some(w.clone());
            }
        });
        if let Some(w) = found {
            w.grab_focus();
        }
    }

    /// Put `text` on the clipboard and say so.
    fn copy_text(&self, text: &str, said: &str) {
        self.window.clipboard().set_text(text);
        self.toast(said);
    }

    /// A button that asks for action `id`, disabled while an action runs.
    fn action_button(self: &Rc<Self>, id: &'static str, label: &str) -> gtk::Button {
        let b = gtk::Button::with_label(label);
        b.set_widget_name(id);
        let weak = Rc::downgrade(self);
        b.connect_clicked(move |_| {
            if let Some(ui) = weak.upgrade() {
                ui.act(id);
            }
        });
        b.set_sensitive(!self.busy.get());
        b
    }

    /// The automatic-checks switch's setter:
    /// `health-start` or `health-stop`, unless the switch is already there.
    fn set_auto(self: &Rc<Self>, on: bool) {
        let now_on = self.auto_pending.get().unwrap_or_else(|| {
            self.status.borrow().as_ref().is_some_and(|s| s.controller.schedule.as_deref() == Some("loaded"))
        });
        if on != now_on {
            self.act(AUTO_ACTIONS[usize::from(!on)]);
        }
    }

    /// An expander row that remembers, across redraws, whether the person
    /// left it open (`key`); `default` is how it starts.
    fn remember(self: &Rc<Self>, key: String, default: bool, row: &adw::ExpanderRow) {
        row.set_expanded(self.open.borrow().get(&key).copied().unwrap_or(default));
        let weak = Rc::downgrade(self);
        row.connect_expanded_notify(move |r| {
            if let Some(ui) = weak.upgrade() {
                ui.open.borrow_mut().insert(key.clone(), r.is_expanded());
            }
        });
    }

    // ------------------------------------------------------------- the page

    /// A box that runs across the page, or down it in a narrow window.
    fn across(&self, spacing: i32) -> gtk::Box {
        let way = if self.narrow.get() { gtk::Orientation::Vertical } else { gtk::Orientation::Horizontal };
        gtk::Box::new(way, spacing)
    }

    fn render_page(self: &Rc<Self>, b: &Body) -> gtk::Widget {
        let col = gtk::Box::new(gtk::Orientation::Vertical, 18);
        let side = if self.narrow.get() { 12 } else { 40 };
        col.set_margin_top(14);
        col.set_margin_bottom(24);
        col.set_margin_start(side);
        col.set_margin_end(side);
        col.append(&self.headline(b));
        if let Some(c) = &b.card {
            col.append(&self.problem_card(c));
        }
        if !b.unreadable.is_empty() {
            let g = adw::PreferencesGroup::builder().title("Some files could not be read").build();
            for u in &b.unreadable {
                let r = adw::ActionRow::builder().title(u.as_str()).use_markup(false).title_lines(0).build();
                r.add_prefix(&status_icon(Severity::Attention));
                g.add(&r);
            }
            col.append(&g);
        }
        col.append(&self.path_card(b));
        col.append(&self.controls(b));
        col.append(&self.repairs(b));
        if let Some(other) = self.other_checks(b) {
            col.append(&other);
        }
        clamp(&col, 760).upcast()
    }

    /// Is DNS protected? With the Run checks button, the one place of
    /// `health-run`.
    fn headline(self: &Rc<Self>, b: &Body) -> gtk::Widget {
        let h = &b.header;
        let row = gtk::Box::new(gtk::Orientation::Horizontal, 18);
        // Not hexpand, whatever its glyph says: the title takes the room.
        let circle = gtk::Box::builder().valign(gtk::Align::Center).halign(gtk::Align::Start).hexpand(false).build();
        circle.add_css_class("nd-hero-circle");
        circle.add_css_class(tint_class(h.tint));
        let glyph = icon(h.icon, 30);
        glyph.set_hexpand(true);
        glyph.set_halign(gtk::Align::Center);
        circle.append(&glyph);
        let text = gtk::Box::builder().orientation(gtk::Orientation::Vertical).spacing(4).hexpand(true).valign(gtk::Align::Center).build();
        text.append(&gtk::Label::builder().label(h.title.as_str()).xalign(0.0).wrap(true).css_classes(["title-1"]).build());
        if !h.subtitle.is_empty() {
            text.append(&gtk::Label::builder().label(h.subtitle.as_str()).xalign(0.0).wrap(true).css_classes(["dim-label"]).build());
        }
        row.append(&circle);
        row.append(&text);
        let all = self.across(12);
        all.append(&row);
        if b.run_checks {
            let button = self.action_button("health-run", "Run checks");
            button.set_valign(gtk::Align::Center);
            all.append(&button);
        }
        all.upcast()
    }

    /// What broke, what still works, the repair under way and one button.
    fn problem_card(self: &Rc<Self>, c: &Card) -> gtk::Widget {
        let card = gtk::Box::new(gtk::Orientation::Vertical, 14);
        card.set_css_classes(&["card", "nd-problem", if c.down { "nd-down" } else { "nd-attention" }]);
        let text = gtk::Box::new(gtk::Orientation::Vertical, 4);
        if let Some(t) = &c.title {
            text.append(&gtk::Label::builder().label(t.as_str()).xalign(0.0).wrap(true).css_classes(["title-4"]).build());
        }
        text.append(&gtk::Label::builder().label(c.meaning.as_str()).xalign(0.0).wrap(true).build());
        card.append(&text);
        if let Some(line) = &c.repair {
            let row = gtk::Box::new(gtk::Orientation::Horizontal, 12);
            row.add_css_class("nd-repair");
            row.append(&gtk::Spinner::builder().spinning(true).valign(gtk::Align::Center).build());
            let label = gtk::Label::builder().label(line.as_str()).xalign(0.0).wrap(true).hexpand(true).build();
            row.append(&label);
            card.append(&row);
            *self.repair_line.borrow_mut() = Some(label);
        }
        if let Some(f) = c.fix {
            let row = self.across(10);
            row.append(&gtk::Label::builder().label(f.lead).xalign(0.0).wrap(true).hexpand(true).css_classes(["nd-secondary"]).build());
            let button = self.action_button(f.id, f.button);
            // Its own name: the action's place is elsewhere, this is a shortcut.
            button.set_widget_name(&format!("fix-{}", f.id));
            button.add_css_class("suggested-action");
            button.set_valign(gtk::Align::Center);
            row.append(&button);
            card.append(&row);
        }
        card.upcast()
    }

    /// "How a lookup travels": five steps joined by lines (one under the other
    /// in a narrow window). A step pressed shows its checks in place of the
    /// footer; pressed again, the footer is back.
    fn path_card(self: &Rc<Self>, b: &Body) -> gtk::Widget {
        let card = gtk::Box::new(gtk::Orientation::Vertical, 0);
        card.add_css_class("card");
        let row = self.across(0);
        row.add_css_class("nd-path");
        let under = gtk::Box::new(gtk::Orientation::Vertical, 0);
        let steps: Rc<RefCell<Vec<(NodeId, gtk::ToggleButton)>>> = Rc::default();
        let body = Rc::new(b.clone());
        for (i, n) in b.path.iter().enumerate() {
            if i > 0 && !self.narrow.get() {
                let line = gtk::Box::builder().hexpand(true).valign(gtk::Align::Start).margin_top(31).width_request(8).build();
                line.add_css_class("nd-line");
                line.add_css_class(tint_class(n.state.tint()));
                if n.dashed_in {
                    line.add_css_class("nd-dashed");
                }
                row.append(&line);
            }
            let button = self.node(n);
            button.set_active(self.step.get() == Some(n.id));
            let (weak, id, all, under, body) = (Rc::downgrade(self), n.id, Rc::downgrade(&steps), under.clone(), Rc::clone(&body));
            // `clicked`, not `toggled`: only a person's press, by any device.
            button.connect_clicked(move |button| {
                let (Some(ui), Some(all)) = (weak.upgrade(), all.upgrade()) else { return };
                ui.step.set(button.is_active().then_some(id));
                for (_, other) in all.borrow().iter().filter(|(other, _)| *other != id) {
                    other.set_active(false);
                }
                ui.fill_under(&under, &body);
            });
            row.append(&button);
            steps.borrow_mut().push((n.id, button));
        }
        // The buttons live as long as the row does.
        row.connect_destroy(move |_| steps.borrow_mut().clear());
        row.update_property(&[gtk::accessible::Property::Label(&b.path_sentence)]);
        card.append(&row);
        card.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
        self.fill_under(&under, b);
        card.append(&under);
        card.upcast()
    }

    /// Under the path: the open step's checks, or the footer line.
    fn fill_under(&self, under: &gtk::Box, b: &Body) {
        while let Some(old) = under.first_child() {
            under.remove(&old);
        }
        if let Some(step) = self.step.get() {
            let list = gtk::ListBox::builder().selection_mode(gtk::SelectionMode::None).css_classes(["nd-checks"]).build();
            list.set_widget_name(&format!("checks:{}", step.id()));
            for c in b.checks.iter().filter(|c| c.step == Some(step)) {
                list.append(&check_row(c, b.level));
            }
            list.set_placeholder(Some(&gtk::Label::builder().label("No check of this step has run yet.").xalign(0.0).css_classes(["nd-secondary", "nd-foot"]).build()));
            under.append(&list);
            return;
        }
        let foot = gtk::Label::builder().label(b.path_footer.as_str()).xalign(0.0).wrap(true).css_classes(["nd-secondary", "nd-foot"]).build();
        if b.level.old_results() {
            foot.add_css_class("nd-dim");
        }
        under.append(&foot);
    }

    /// The checks that belong to no step.
    fn other_checks(self: &Rc<Self>, b: &Body) -> Option<gtk::Widget> {
        let rows: Vec<&Check> = b.checks.iter().filter(|c| c.step.is_none()).collect();
        if rows.is_empty() {
            return None;
        }
        let bad = rows.iter().filter(|c| c.row.severity != Severity::Healthy).count();
        let subtitle = match bad {
            0 => format!("{} passing", rows.len()),
            1 => "1 needs attention".into(),
            n => format!("{n} need attention"),
        };
        let er = adw::ExpanderRow::builder().title("Other checks").subtitle(subtitle).use_markup(false).build();
        er.set_widget_name("checks:other");
        for c in rows {
            er.add_row(&check_row(c, b.level));
        }
        self.remember("other-checks".into(), bad > 0 && !b.level.old_results(), &er);
        let g = adw::PreferencesGroup::new();
        g.add(&er);
        Some(g.upcast())
    }

    /// One step of the path, a button: its circle, its name and what it does
    /// or how it fails.
    fn node(&self, n: &level::Node) -> gtk::ToggleButton {
        let narrow = self.narrow.get();
        let node = gtk::Box::builder().spacing(if narrow { 12 } else { 3 }).build();
        node.set_orientation(if narrow { gtk::Orientation::Horizontal } else { gtk::Orientation::Vertical });
        // Not hexpand, whatever its glyph says: the circles stay in one line.
        let circle = gtk::Box::builder().halign(gtk::Align::Center).valign(gtk::Align::Center).hexpand(false).build();
        circle.add_css_class("nd-node-circle");
        circle.add_css_class(tint_class(n.state.tint()));
        let glyph = icon(n.icon, 20);
        glyph.set_hexpand(true);
        glyph.set_halign(gtk::Align::Center);
        circle.append(&glyph);
        node.append(&circle);
        let label = gtk::Label::builder().label(n.label.as_str()).css_classes(["nd-node-label"]).build();
        let caption = gtk::Label::builder().label(n.caption.as_str()).css_classes(["nd-node-caption"]).build();
        match n.state {
            level::NodeState::Attention => caption.add_css_class("nd-attention"),
            level::NodeState::Down => caption.add_css_class("nd-down"),
            _ => {}
        }
        if narrow {
            label.set_xalign(0.0);
            label.set_hexpand(true);
        } else {
            for l in [&label, &caption] {
                l.set_justify(gtk::Justification::Center);
                l.set_wrap(true);
                l.set_max_width_chars(14);
            }
        }
        node.append(&label);
        node.append(&caption);
        let button = gtk::ToggleButton::builder().child(&node).css_classes(["flat", "nd-node"]).tooltip_text("Show the checks of this step").build();
        button.set_widget_name(&format!("step:{}", n.id.id()));
        button.update_property(&[gtk::accessible::Property::Label(&step_name(n))]);
        button
    }

    /// The everyday controls: Tor bridges, the automatic checks and the
    /// Pi-hole admin page.
    fn controls(self: &Rc<Self>, b: &Body) -> gtk::Widget {
        let g = adw::PreferencesGroup::new();

        let sw = adw::SwitchRow::builder()
            .title("Tor bridges")
            .subtitle(b.bridges.subtitle)
            .use_markup(false)
            .active(self.bridges_pending.get().unwrap_or(b.bridges.on))
            .sensitive(!self.busy.get())
            .build();
        sw.set_widget_name("bridges");
        sw.set_tooltip_text(b.bridges.tooltip.as_deref());
        let weak = Rc::downgrade(self);
        sw.connect_active_notify(move |sw| {
            if let Some(ui) = weak.upgrade() {
                ui.act(BRIDGES_ACTIONS[usize::from(!sw.is_active())]);
            }
        });
        g.add(&sw);

        let sw = adw::SwitchRow::builder()
            .title("Check and repair automatically")
            .subtitle(b.auto_checks.subtitle)
            .use_markup(false)
            .active(self.auto_pending.get().unwrap_or(b.auto_checks.on))
            .sensitive(!self.busy.get())
            .build();
        sw.set_widget_name("auto-checks");
        // Connected after the value is set: only a person's switch asks.
        let weak = Rc::downgrade(self);
        sw.connect_active_notify(move |sw| {
            if let Some(ui) = weak.upgrade() {
                ui.set_auto(sw.is_active());
            }
        });
        g.add(&sw);

        let admin = adw::ActionRow::builder().title("Pi-hole admin").subtitle(b.admin.subtitle.as_str()).use_markup(false).build();
        let pw = self.action_button("show-password-path", "Password file");
        pw.add_css_class("flat");
        let open = self.action_button("open-admin", "Open");
        let inner = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        inner.append(&gtk::Label::new(Some("Open")));
        inner.append(&icon("nice-dns-external-symbolic", 14));
        open.set_child(Some(&inner));
        open.update_property(&[gtk::accessible::Property::Label("Open the Pi-hole admin page")]);
        for b in [&pw, &open] {
            b.set_valign(gtk::Align::Center);
            admin.add_suffix(b);
        }
        g.add(&admin);
        g.upcast()
    }

    /// The last repair; opened, the ones before it and the failures' button.
    fn repairs(self: &Rc<Self>, b: &Body) -> gtk::Widget {
        let g = adw::PreferencesGroup::new();
        let (title, subtitle) = &b.last_repair;
        let er = adw::ExpanderRow::builder().title(title.as_str()).subtitle(subtitle.as_str()).use_markup(false).build();
        er.set_widget_name("history");
        er.set_tooltip_text(Some("Show the repair history"));
        for r in &b.repairs {
            let row = adw::ActionRow::builder().title(r.text.as_str()).use_markup(false).title_lines(0).build();
            row.add_suffix(&gtk::Label::builder().label(r.when.as_str()).css_classes(["dim-label"]).build());
            er.add_row(&row);
        }
        let row = adw::ActionRow::builder().title("Recent failures").subtitle("What failed, from the controller's record.").build();
        let failures = self.action_button("failures", "Show failures");
        failures.set_valign(gtk::Align::Center);
        row.add_suffix(&failures);
        er.add_row(&row);
        self.remember("history".into(), false, &er);
        g.add(&er);
        g.upcast()
    }

    // ------------------------------------------------------------- settings

    /// Draw Settings again, open or closed, when something in it changed.
    fn render_settings(self: &Rc<Self>, b: &Body) {
        // "Checked 5 min ago" is said in place: a page drawn anew starts at
        // its top, under someone who reads further down.
        let mut now = (b.setup.clone(), self.busy.get());
        let (title, subtitle) = std::mem::take(&mut now.0.updates);
        if let Some(r) = self.updates_row.borrow().as_ref() {
            r.set_title(&title);
            r.set_subtitle(&subtitle);
        }
        if self.settings_shown.borrow().as_ref() == Some(&now) {
            return;
        }
        let s = &b.setup;
        let page = adw::PreferencesPage::new();

        let stack = adw::PreferencesGroup::builder().title("Stack").description(s.stack_note).build();
        stack.add(&self.selector_row(s.proxy));
        stack.add(&self.selector_row(s.pihole));
        page.add(&stack);

        let version = adw::PreferencesGroup::builder().title("Version").build();
        let row = adw::ActionRow::builder().title(s.version.title.as_str()).subtitle(hex_markup(&s.version.subtitle)).use_markup(true).build();
        let copy = gtk::Button::builder().label("Copy build details").valign(gtk::Align::Center).css_classes(["flat"]).build();
        copy.set_widget_name("copy-build-details");
        let (weak, text) = (Rc::downgrade(self), s.version.details.clone());
        copy.connect_clicked(move |_| {
            if let Some(ui) = weak.upgrade() {
                ui.copy_text(&text, "Build details copied");
            }
        });
        row.add_suffix(&copy);
        version.add(&row);
        let r = adw::ActionRow::builder().title(title.as_str()).subtitle(subtitle.as_str()).use_markup(false).subtitle_lines(0).build();
        let check = self.action_button("update-check", "Check now");
        check.set_valign(gtk::Align::Center);
        r.add_suffix(&check);
        version.add(&r);
        *self.updates_row.borrow_mut() = Some(r);
        if s.helper_missing {
            let r = adw::ActionRow::builder()
                .title("Root helper is missing")
                .subtitle("Actions that need root will ask in a terminal.")
                .build();
            r.add_prefix(&status_icon(Severity::Attention));
            version.add(&r);
        }
        page.add(&version);

        let maint = adw::PreferencesGroup::builder().title("Maintenance").build();
        for m in &s.maintenance {
            let r = adw::ActionRow::builder().title(m.title).subtitle(m.subtitle).use_markup(false).build();
            let btn = self.action_button(m.id, m.button);
            btn.set_valign(gtk::Align::Center);
            if m.destructive {
                btn.add_css_class("flat");
                btn.add_css_class("error");
            }
            r.add_suffix(&btn);
            maint.add(&r);
        }
        page.add(&maint);

        if let Some(old) = self.settings_page.borrow_mut().replace(page.clone()) {
            self.settings.remove(&old);
        }
        self.settings.add(&page);
        *self.settings_shown.borrow_mut() = Some(now);
    }

    /// The Proxy or Pi-hole selector: a combo row, disabled while an action
    /// runs or when `status` names no usable value (it then says `unknown`).
    fn selector_row(self: &Rc<Self>, sel: Selector) -> gtk::Widget {
        let names: &[&str] = if sel.installed.is_some() { &sel.choices } else { &["unknown"] };
        let shown = match self.selector_pending.get() {
            Some((kind, idx)) if kind == sel.kind => Some(idx),
            _ => sel.installed,
        };
        let combo = adw::ComboRow::builder()
            .title(sel.title)
            .subtitle(sel.subtitle)
            .use_markup(false)
            .model(&gtk::StringList::new(names))
            .selected(shown.unwrap_or(0) as u32)
            .sensitive(!self.busy.get() && sel.installed.is_some())
            .build();
        combo.set_widget_name(&format!("selector-{}", sel.kind));
        // A redraw while the list is open would close it under the pointer.
        let mut popover = None;
        walk_widgets(combo.upcast_ref(), &mut |w| {
            if popover.is_none() {
                popover = w.downcast_ref::<gtk::Popover>().cloned();
            }
        });
        if let Some(p) = popover {
            let holding = Rc::new(Cell::new(false));
            let weak = Rc::downgrade(self);
            p.connect_visible_notify(move |p| {
                let Some(ui) = weak.upgrade() else { return };
                if p.is_visible() && !holding.replace(true) {
                    ui.hold();
                } else if !p.is_visible() && holding.replace(false) {
                    ui.release(true);
                }
            });
        }
        // Connected after the value is set: only a person's pick asks.
        let weak = Rc::downgrade(self);
        combo.connect_selected_notify(move |c| {
            let (Some(ui), Some(installed)) = (weak.upgrade(), sel.installed) else { return };
            let idx = c.selected() as usize;
            if idx != installed && idx < sel.choices.len() && !ui.busy.get() {
                ui.ask_switch(sel, idx, Some(c.clone()));
            }
        });
        combo.upcast()
    }

    /// The last toast's text.
    pub fn last_toast(&self) -> String {
        self.last_toast.borrow().clone()
    }
    /// Read the status off the main loop and show it. A read still under way
    /// makes this a no-op.
    pub fn refresh(self: &Rc<Self>) {
        if self.reading.replace(true) {
            return;
        }
        let ui = Rc::clone(self);
        let gen = self.read_gen.get();
        glib::spawn_future_local(async move {
            let (page, status) = gio::spawn_blocking(read_page)
                .await
                .unwrap_or_else(|_| (Page::Error("the status reader stopped".into()), None));
            ui.reading.set(false);
            if gen != ui.read_gen.get() {
                // An action ended while this read ran: what it read may be
                // from before; read again rather than paint it.
                return ui.refresh();
            }
            // The status has the say now (not while an action runs: a read
            // then is one of the timer's, and the pick is still under way).
            if !ui.busy.get() {
                ui.selector_pending.set(None);
            }
            ui.show(page, status);
        });
    }

    /// Refresh now and every [`REFRESH`].
    pub fn start_refreshing(self: &Rc<Self>) {
        self.refresh();
        let weak = Rc::downgrade(self);
        glib::timeout_add_local(REFRESH, move || match weak.upgrade() {
            Some(ui) => {
                ui.refresh();
                glib::ControlFlow::Continue
            }
            None => glib::ControlFlow::Break,
        });
    }

    /// Whether there is anything to render yet.
    pub fn has_drawn(&self) -> bool {
        self.window.is_mapped() && self.window.width() > 0 && {
            let snap = gtk::Snapshot::new();
            let (w, h) = (f64::from(self.window.width()), f64::from(self.window.height()));
            gtk::WidgetPaintable::new(Some(&self.window)).snapshot(&snap, w, h);
            snap.to_node().is_some()
        }
    }

    /// Render the window into a PNG at `path` (the `--screenshot` hook).
    pub fn save_png(&self, path: &Path) -> Result<(), String> {
        let (w, h) = (self.window.width(), self.window.height());
        if w <= 0 || h <= 0 {
            return Err("the window has no size yet".into());
        }
        let paintable = gtk::WidgetPaintable::new(Some(&self.window));
        let snap = gtk::Snapshot::new();
        paintable.snapshot(&snap, f64::from(w), f64::from(h));
        let node = snap.to_node().ok_or("the window drew nothing")?;
        let renderer = self.window.renderer().ok_or("the window has no renderer")?;
        let rect = gtk::graphene::Rect::new(0.0, 0.0, w as f32, h as f32);
        let texture = renderer.render_texture(&node, Some(&rect));
        texture.save_to_png(path).map_err(|e| format!("{}: {e}", path.display()))
    }
}

/// The CSS class of a tint (`style.css`).
fn tint_class(t: Tint) -> &'static str {
    match t {
        Tint::Ok => "nd-ok",
        Tint::Attention => "nd-attention",
        Tint::Down => "nd-down",
        Tint::Neutral => "nd-neutral",
    }
}

/// A bundled symbolic icon at `px`.
fn icon(name: &str, px: i32) -> gtk::Image {
    gtk::Image::builder().icon_name(name).pixel_size(px).build()
}

/// The icon of a row that is not healthy; its own shape as well as its
/// colour, so the level never rests on colour alone.
fn status_icon(sev: Severity) -> gtk::Image {
    let i = gtk::Image::from_icon_name("nice-dns-warning-symbolic");
    i.add_css_class(if sev == Severity::Down { "nd-icon-down" } else { "nd-icon-attention" });
    i.update_property(&[gtk::accessible::Property::Label(if sev == Severity::Down { "Not working" } else { "Needs attention" })]);
    i
}

/// One check: its sign, its name with the reason under it, and its state.
fn check_row(c: &Check, level: Level) -> adw::ActionRow {
    let r = adw::ActionRow::builder()
        .title(c.row.name.as_str())
        .subtitle(c.row.reason.as_str())
        .use_markup(false)
        .title_lines(0)
        .subtitle_lines(0)
        .tooltip_text(c.row.record.as_str())
        .build();
    r.set_widget_name(&format!("check:{}", c.row.id));
    if c.row.severity == Severity::Healthy {
        let i = gtk::Image::from_icon_name("nice-dns-check-circle-symbolic");
        i.add_css_class("nd-icon-ok");
        i.update_property(&[gtk::accessible::Property::Label("Working")]);
        r.add_prefix(&i);
    } else {
        r.add_prefix(&status_icon(c.row.severity));
    }
    if c.row.in_use {
        r.add_suffix(&gtk::Label::builder().label("In use").valign(gtk::Align::Center).css_classes(["nd-pill"]).build());
    }
    let class = match c.row.severity {
        Severity::Healthy => "nd-secondary",
        Severity::Attention => "nd-text-attention",
        Severity::Down => "nd-text-down",
    };
    r.add_suffix(&gtk::Label::builder().label(c.state.as_str()).css_classes([class]).build());
    if level.old_results() {
        r.add_css_class("nd-dim");
    }
    r
}

/// A commit in a subtitle (a 12-hex word) in monospace, as Pango markup; the
/// rest of the text is escaped.
fn hex_markup(s: &str) -> String {
    s.split(' ')
        .map(|w| {
            let core = w.trim_end_matches(['.', ',']);
            if core.len() == 12 && core.bytes().all(|b| b.is_ascii_hexdigit()) {
                format!("<tt>{core}</tt>{}", glib::markup_escape_text(&w[core.len()..]))
            } else {
                glib::markup_escape_text(w).to_string()
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// `max` px wide at most, centred, around `child`.
fn clamp(child: &impl IsA<gtk::Widget>, max: i32) -> adw::Clamp {
    adw::Clamp::builder().maximum_size(max).tightening_threshold(max).child(child).build()
}
