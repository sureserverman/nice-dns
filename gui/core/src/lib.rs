//! What the nice-dns UIs on Linux share (DEC-035): the status model, the
//! status level, the problem card, the action table, the command runner, the
//! words said about an action and the installer's step lines. The standard
//! library only: no toolkit and no terminal code.

pub mod actions;
pub mod level;
pub mod model;
pub mod problem;
pub mod runner;
pub mod steps;
pub mod words;
