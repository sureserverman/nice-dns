//! The installer's step lines (`docs/cli-contract.md`):
//!
//! ```text
//! ▸ Step 1/4 prepare: Prepare the new images
//! ▸ Step rollback: Put the earlier stack back
//! ```

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Step {
    /// Its place, from 1; `None` for a step outside the count (`rollback`).
    pub number: Option<u32>,
    pub total: Option<u32>,
    pub id: String,
    pub title: String,
}

fn count(v: &str) -> Option<u32> {
    v.bytes().all(|b| b.is_ascii_digit()).then(|| v.parse().ok()).flatten()
}

/// The step `line` announces; `None` for every other line of the output.
pub fn parse(line: &str) -> Option<Step> {
    let (head, title) = line.strip_prefix("▸ Step ")?.split_once(": ")?;
    let (place, id) = match head.split_once(' ') {
        Some((place, id)) => (Some(place), id),
        None => (None, head),
    };
    if title.is_empty() || id.is_empty() || !id.bytes().all(|b| b.is_ascii_lowercase() || b == b'-') {
        return None;
    }
    let (number, total) = match place {
        None => (None, None),
        Some(p) => {
            let (n, of) = p.split_once('/')?;
            let (n, of) = (count(n)?, count(of)?);
            if n == 0 || n > of {
                return None;
            }
            (Some(n), Some(of))
        }
    };
    Some(Step { number, total, id: id.into(), title: title.into() })
}

/// The steps an install names (`docs/cli-contract.md`), so that the ones to
/// come can be shown before it reaches them.
const INSTALL: [&str; 4] =
    ["Prepare the new images", "Replace the running stack", "Wait for Tor to connect", "Confirm that DNS answers"];

/// How far an action has come, from the steps it announced.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Progress {
    /// The title of every step so far known; empty until one is announced.
    pub titles: Vec<String>,
    /// The current one, from 1.
    pub at: usize,
    /// The step that puts the earlier stack back, once it began.
    pub rollback: Option<String>,
}

impl Progress {
    pub fn enter(&mut self, s: Step) {
        let (Some(n), Some(of)) = (s.number, s.total) else {
            self.rollback = Some(s.title);
            return;
        };
        let (n, of) = (n as usize, (of as usize).min(20));
        if self.titles.len() != of {
            self.titles = if of == INSTALL.len() { INSTALL.map(String::from).to_vec() } else { vec!["…".into(); of] };
        }
        if let Some(t) = self.titles.get_mut(n - 1) {
            *t = s.title;
            self.at = n;
        }
    }

    /// The current step's place, how many there are, and its title.
    pub fn current(&self) -> Option<(usize, usize, &str)> {
        self.titles.get(self.at.checked_sub(1)?).map(|t| (self.at, self.titles.len(), t.as_str()))
    }

    /// "It stopped in step 3 of 4: Wait for Tor to connect."
    pub fn stopped(&self) -> Option<String> {
        self.current().map(|(n, of, t)| format!("It stopped in step {n} of {of}: {t}."))
    }
}
