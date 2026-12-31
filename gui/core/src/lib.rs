//! What the nice-dns UIs on Linux share (DEC-035): the status model, the
//! status level, the action table, the command runner and the words said about
//! an action. The standard library only: no toolkit and no terminal code.

pub mod actions;
pub mod level;
pub mod model;
pub mod runner;
pub mod words;
