//! The terminal UI of nice-dns (ARCH-01 `tui/`): `app` holds the state and
//! the keys, `ui` draws it, `pty` runs an action. A library only so that the tests can drive both.

pub mod app;
pub mod pty;
pub mod ui;
