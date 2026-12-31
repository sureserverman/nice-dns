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
