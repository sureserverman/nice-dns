//! The action bar and the output drawer (SPEC 7). The bar sits at the bottom
//! of the window only while an action runs and after it ends: a spinner, the
//! action said in the present tense and the time it has taken, with the steps
//! the command announces; when it ends, its result, or "did not finish" with
//! the step it stopped in and the drawer open. The drawer holds the log pane's
//! whole output.

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::{Duration, Instant};

use adw::prelude::*;
use gtk4 as gtk;
use gtk::glib;
use libadwaita as adw;

use nice_dns_core::steps::{Progress, Step};
use nice_dns_core::words::elapsed_text;

// ------------------------------------------------------------------- widgets

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum State {
    Idle,
    Running,
    Finished,
    Failed,
}

impl State {
    fn name(self) -> &'static str {
        match self {
            State::Idle => "idle",
            State::Running => "running",
            State::Finished => "finished",
            State::Failed => "failed",
        }
    }
}

/// How a step stands.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Sign {
    Done,
    Now,
    Todo,
    Failed,
    /// The rollback of an action that is over.
    Ended,
}

fn step_row(sign: Sign, title: &str) -> gtk::Box {
    let (name, said) = match sign {
        Sign::Done => ("done", "Done"),
        Sign::Now => ("now", "Running"),
        Sign::Todo => ("todo", "To come"),
        Sign::Failed => ("failed", "Stopped here"),
        Sign::Ended => ("ended", "Tried"),
    };
    let mark: gtk::Widget = match sign {
        Sign::Now => gtk::Spinner::builder().spinning(true).build().upcast(),
        Sign::Done => gtk::Image::builder().icon_name("nice-dns-check-circle-symbolic").css_classes(["nd-icon-ok"]).build().upcast(),
        Sign::Failed => gtk::Image::builder().icon_name("nice-dns-warning-symbolic").css_classes(["nd-icon-down"]).build().upcast(),
        Sign::Todo | Sign::Ended => gtk::Box::builder().css_classes(["nd-step-dot"]).margin_start(2).margin_end(2).build().upcast(),
    };
    mark.set_valign(gtk::Align::Center);
    mark.set_size_request(if matches!(sign, Sign::Todo | Sign::Ended) { 12 } else { 16 }, -1);
    let label = gtk::Label::builder().label(title).xalign(0.0).wrap(true).build();
    label.update_property(&[gtk::accessible::Property::Label(&format!("{title}: {said}"))]);
    match sign {
        Sign::Now => label.add_css_class("nd-semibold"),
        Sign::Todo | Sign::Ended => label.add_css_class("nd-secondary"),
        _ => {}
    }
    let row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    row.set_widget_name(name);
    row.append(&mark);
    row.append(&label);
    row
}

pub struct Bar {
    /// The drawer above the bar.
    pub widget: gtk::Box,
    bar: gtk::Revealer,
    drawer: gtk::Revealer,
    /// The text and the buttons: side by side, or stacked in a narrow window.
    row: gtk::Box,
    spinner: gtk::Spinner,
    icon: gtk::Image,
    title: gtk::Label,
    elapsed: gtk::Label,
    /// The steps, once the command announced one, and a line under them.
    steps: gtk::Box,
    note: gtk::Label,
    progress: RefCell<Progress>,
    detail: gtk::Label,
    output: gtk::ToggleButton,
    close: gtk::Button,
    state: Cell<State>,
    started: Cell<Option<Instant>>,
    /// Bumped at each start: an older timer ends itself.
    tick: Cell<u64>,
}

impl Bar {
    /// `drawer` is the log pane's widget.
    pub fn new(drawer: &gtk::Widget) -> Rc<Bar> {
        let spinner = gtk::Spinner::builder().spinning(true).valign(gtk::Align::Start).margin_top(2).build();
        let icon = gtk::Image::builder().pixel_size(20).valign(gtk::Align::Start).visible(false).build();
        let title = gtk::Label::builder().xalign(0.0).hexpand(false).wrap(true).css_classes(["heading"]).build();
        let elapsed = gtk::Label::builder().xalign(0.0).css_classes(["dim-label"]).build();
        let top = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        top.append(&title);
        top.append(&elapsed);
        let detail = gtk::Label::builder()
            .xalign(0.0)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .single_line_mode(true)
            .css_classes(["nd-bar-detail"])
            .visible(false)
            .build();
        let steps = gtk::Box::builder().orientation(gtk::Orientation::Vertical).spacing(4).margin_top(4).margin_bottom(2).visible(false).build();
        let note = gtk::Label::builder().xalign(0.0).wrap(true).css_classes(["nd-secondary"]).visible(false).build();
        let text = gtk::Box::builder().orientation(gtk::Orientation::Vertical).spacing(2).hexpand(true).valign(gtk::Align::Center).build();
        text.append(&top);
        text.append(&steps);
        text.append(&note);
        text.append(&detail);
        let output = gtk::ToggleButton::builder().label("Show output").valign(gtk::Align::Center).build();
        let close = gtk::Button::builder().icon_name("window-close-symbolic").valign(gtk::Align::Center).css_classes(["flat", "circular"]).visible(false).build();
        close.set_tooltip_text(Some("Dismiss"));
        close.update_property(&[gtk::accessible::Property::Label("Dismiss")]);

        let row = gtk::Box::new(gtk::Orientation::Horizontal, 12);
        row.set_margin_start(18);
        row.set_margin_end(14);
        row.set_margin_top(10);
        row.set_margin_bottom(10);
        row.set_height_request(38);
        let said = gtk::Box::builder().spacing(12).hexpand(true).build();
        said.append(&spinner);
        said.append(&icon);
        said.append(&text);
        let buttons = gtk::Box::builder().spacing(12).halign(gtk::Align::End).build();
        buttons.append(&output);
        buttons.append(&close);
        row.append(&said);
        row.append(&buttons);

        let bar_box = gtk::Box::new(gtk::Orientation::Vertical, 0);
        bar_box.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
        bar_box.append(&row);
        let bar = gtk::Revealer::builder().transition_type(gtk::RevealerTransitionType::SlideUp).child(&bar_box).build();
        let drawer = gtk::Revealer::builder().transition_type(gtk::RevealerTransitionType::SlideUp).child(drawer).build();

        let widget = gtk::Box::new(gtk::Orientation::Vertical, 0);
        widget.append(&drawer);
        widget.append(&bar);

        let b = Rc::new(Bar {
            widget,
            bar,
            drawer,
            row,
            spinner,
            icon,
            title,
            elapsed,
            steps,
            note,
            progress: RefCell::default(),
            detail,
            output,
            close,
            state: Cell::new(State::Idle),
            started: Cell::new(None),
            tick: Cell::new(0),
        });
        let d = b.drawer.clone();
        b.output.connect_toggled(move |t| {
            d.set_reveal_child(t.is_active());
            t.set_label(if t.is_active() { "Hide output" } else { "Show output" });
        });
        let weak = Rc::downgrade(&b);
        b.close.connect_clicked(move |_| {
            if let Some(b) = weak.upgrade() {
                b.dismiss();
            }
        });
        b
    }

    /// `f` runs each time the drawer has opened.
    pub fn connect_opened(&self, f: impl Fn() + 'static) {
        self.drawer.connect_child_revealed_notify(move |d| {
            if d.is_child_revealed() {
                f();
            }
        });
    }

    pub fn set_narrow(&self, on: bool) {
        self.row.set_orientation(if on { gtk::Orientation::Vertical } else { gtk::Orientation::Horizontal });
    }

    /// An action starts: the spinner, its title and the time it has taken.
    /// `note` is said under its steps, if it announces any.
    pub fn running(self: &Rc<Self>, title: &str, note: &str) {
        *self.progress.borrow_mut() = Progress::default();
        self.draw_steps();
        self.note.set_text(note);
        self.note.set_visible(false);
        self.state.set(State::Running);
        self.started.set(Some(Instant::now()));
        self.spinner.set_visible(true);
        self.spinner.set_spinning(true);
        self.icon.set_visible(false);
        self.close.set_visible(false);
        self.title.set_text(title);
        self.draw_elapsed();
        self.detail.set_text("");
        self.detail.set_visible(false);
        self.bar.set_reveal_child(true);
        let gen = self.tick.get() + 1;
        self.tick.set(gen);
        let weak = Rc::downgrade(self);
        glib::timeout_add_local(Duration::from_secs(1), move || match weak.upgrade() {
            Some(b) if b.tick.get() == gen && b.state.get() == State::Running => {
                b.draw_elapsed();
                glib::ControlFlow::Continue
            }
            _ => glib::ControlFlow::Break,
        });
    }

    /// The command announced its next step.
    pub fn step(&self, s: Step) {
        self.progress.borrow_mut().enter(s);
        self.draw_steps();
        self.draw_elapsed();
        self.note.set_visible(!self.note.text().is_empty());
    }

    fn draw_elapsed(&self) {
        let place = self.progress.borrow().current().map(|(n, of, _)| format!("step {n} of {of} \u{b7} ")).unwrap_or_default();
        self.elapsed.set_text(&format!("\u{b7} {place}{}", self.took()));
    }

    /// One row for each step: done, the current one, those to come, and the
    /// one it stopped in; then the rollback, once it began.
    fn draw_steps(&self) {
        while let Some(old) = self.steps.first_child() {
            self.steps.remove(&old);
        }
        let (p, failed) = (self.progress.borrow(), self.state.get() == State::Failed);
        for (i, t) in p.titles.iter().enumerate() {
            let sign = match (i + 1).cmp(&p.at) {
                std::cmp::Ordering::Less => Sign::Done,
                std::cmp::Ordering::Equal if failed || p.rollback.is_some() => Sign::Failed,
                std::cmp::Ordering::Equal => Sign::Now,
                std::cmp::Ordering::Greater => Sign::Todo,
            };
            self.steps.append(&step_row(sign, &format!("{}. {t}", i + 1)));
        }
        if let Some(t) = &p.rollback {
            self.steps.append(&step_row(if failed { Sign::Ended } else { Sign::Now }, t));
        }
        self.steps.set_visible(self.steps.first_child().is_some());
    }

    /// The steps as drawn, for the probe hook: `<sign> <title>`, `|` between
    /// two; `none` while there is no list.
    pub fn steps_summary(&self) -> String {
        let mut out = Vec::new();
        let mut row = self.steps.first_child().filter(|_| self.steps.is_visible());
        while let Some(r) = row {
            let title = r.last_child().and_downcast::<gtk::Label>().map(|l| l.text().to_string()).unwrap_or_default();
            out.push(format!("{} {title}", r.widget_name()));
            row = r.next_sibling();
        }
        if out.is_empty() { "none".into() } else { out.join("|") }
    }

    /// How long the action ran, in words.
    pub fn took(&self) -> String {
        elapsed_text(self.started.get().map_or(0, |t| t.elapsed().as_secs()))
    }

    /// The action ended: its result, or "did not finish" with the drawer open.
    pub fn finished(&self, ok: bool, title: &str, detail: &str) {
        self.state.set(if ok { State::Finished } else { State::Failed });
        self.spinner.set_spinning(false);
        self.spinner.set_visible(false);
        self.icon.set_visible(true);
        self.icon.set_icon_name(Some(if ok { "nice-dns-check-circle-symbolic" } else { "nice-dns-warning-symbolic" }));
        self.icon.remove_css_class("nd-icon-ok");
        self.icon.remove_css_class("nd-icon-down");
        self.icon.add_css_class(if ok { "nd-icon-ok" } else { "nd-icon-down" });
        self.icon.update_property(&[gtk::accessible::Property::Label(if ok { "Finished" } else { "Did not finish" })]);
        self.title.set_text(title);
        self.elapsed.set_text("");
        self.detail.set_text(detail);
        self.detail.set_visible(true);
        // What went well needs no list; what did not says where it stopped.
        let stopped = if ok { None } else { self.progress.borrow().stopped() };
        if ok {
            *self.progress.borrow_mut() = Progress::default();
        }
        self.draw_steps();
        self.note.set_text(stopped.as_deref().unwrap_or(""));
        self.note.set_visible(stopped.is_some());
        self.close.set_visible(true);
        self.bar.set_reveal_child(true);
        if !ok {
            self.output.set_active(true);
        }
    }

    /// Close the bar (and the drawer with it).
    pub fn dismiss(&self) {
        if self.state.get() == State::Running {
            return;
        }
        self.state.set(State::Idle);
        self.bar.set_reveal_child(false);
        self.output.set_active(false);
    }

    /// One line for the probe hook: state, title, note, detail, drawer.
    pub fn summary(&self) -> String {
        format!(
            "state={} title={} note={} detail={} drawer={}",
            self.state.get().name(),
            self.title.text().replace(' ', "_"),
            self.note.text().replace(' ', "_"),
            self.detail.text().replace(' ', "_"),
            if self.drawer.reveals_child() { "open" } else { "closed" }
        )
    }
}
