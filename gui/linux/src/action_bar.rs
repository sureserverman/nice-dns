//! The action bar and the output drawer (SPEC 7). The bar sits at the bottom
//! of the window only while an action runs and after it ends: a spinner, the
//! action said in the present tense, the time it has taken and the command's
//! latest output line; when it ends, its result, or "did not finish" with the
//! drawer open. The drawer holds the log pane's whole output.

use std::cell::Cell;
use std::rc::Rc;
use std::time::{Duration, Instant};

use adw::prelude::*;
use gtk4 as gtk;
use gtk::glib;
use libadwaita as adw;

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

pub struct Bar {
    /// The drawer above the bar.
    pub widget: gtk::Box,
    bar: gtk::Revealer,
    drawer: gtk::Revealer,
    spinner: gtk::Spinner,
    icon: gtk::Image,
    title: gtk::Label,
    elapsed: gtk::Label,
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
        let spinner = gtk::Spinner::builder().spinning(true).valign(gtk::Align::Center).build();
        let icon = gtk::Image::builder().pixel_size(20).valign(gtk::Align::Center).visible(false).build();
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
            .build();
        let text = gtk::Box::builder().orientation(gtk::Orientation::Vertical).spacing(2).hexpand(true).valign(gtk::Align::Center).build();
        text.append(&top);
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
        row.append(&spinner);
        row.append(&icon);
        row.append(&text);
        row.append(&output);
        row.append(&close);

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
            spinner,
            icon,
            title,
            elapsed,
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

    /// An action starts: the spinner, its title and the time it has taken.
    pub fn running(self: &Rc<Self>, title: &str) {
        self.state.set(State::Running);
        self.started.set(Some(Instant::now()));
        self.spinner.set_visible(true);
        self.spinner.set_spinning(true);
        self.icon.set_visible(false);
        self.close.set_visible(false);
        self.title.set_text(title);
        self.elapsed.set_text(&format!("\u{b7} {}", elapsed_text(0)));
        self.detail.set_text("");
        self.bar.set_reveal_child(true);
        let gen = self.tick.get() + 1;
        self.tick.set(gen);
        let weak = Rc::downgrade(self);
        glib::timeout_add_local(Duration::from_secs(1), move || match weak.upgrade() {
            Some(b) if b.tick.get() == gen && b.state.get() == State::Running => {
                let secs = b.started.get().map_or(0, |t| t.elapsed().as_secs());
                b.elapsed.set_text(&format!("\u{b7} {}", elapsed_text(secs)));
                glib::ControlFlow::Continue
            }
            _ => glib::ControlFlow::Break,
        });
    }

    /// The command's latest output line.
    pub fn latest(&self, line: &str) {
        if self.state.get() == State::Running {
            self.detail.set_text(line);
        }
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

    /// One line for the probe hook: state, title, detail, drawer.
    pub fn summary(&self) -> String {
        format!(
            "state={} title={} detail={} drawer={}",
            self.state.get().name(),
            self.title.text().replace(' ', "_"),
            self.detail.text().replace(' ', "_"),
            if self.drawer.reveals_child() { "open" } else { "closed" }
        )
    }
}
