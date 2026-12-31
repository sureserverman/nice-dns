//! The installer's step lines, read from a real install's stdout
//! (`gui/share/fixtures/install-steps.txt`, from tests/integration/install-steps.sh).

use nice_dns_core::steps::{parse, Step};

const SAMPLE: &str = include_str!("../../share/fixtures/install-steps.txt");

fn step(place: Option<(u32, u32)>, id: &str, title: &str) -> Step {
    Step { number: place.map(|p| p.0), total: place.map(|p| p.1), id: id.into(), title: title.into() }
}

#[test]
fn the_sample_gives_four_steps_and_a_rollback() {
    let got: Vec<Step> = SAMPLE.lines().filter_map(parse).collect();
    assert_eq!(
        got,
        [
            step(Some((1, 4)), "prepare", "Prepare the new images"),
            step(Some((2, 4)), "replace", "Replace the running stack"),
            step(Some((3, 4)), "connect", "Wait for Tor to connect"),
            step(Some((4, 4)), "confirm", "Confirm that DNS answers"),
            step(None, "rollback", "Put the earlier stack back"),
        ]
    );
    assert!(SAMPLE.lines().count() > got.len(), "the sample has other lines too");
}

#[test]
fn every_other_line_is_no_step() {
    for line in [
        "",
        "▸ Preparing generation 20261231T011018Z-0123456789ab (source checkout; previous none, rollback none)",
        "Step 1/4 prepare: Prepare the new images",
        " ▸ Step 1/4 prepare: Prepare the new images",
        "▸ Step 1/4 prepare",
        "▸ Step 1/4 prepare: ",
        "▸ Step 1/4: Prepare",
        "▸ Step 0/4 prepare: Prepare",
        "▸ Step 5/4 prepare: Prepare",
        "▸ Step +1/4 prepare: Prepare",
        "▸ Step 1/x prepare: Prepare",
        "▸ Step 1 prepare: Prepare",
        "▸ Step 1/4 Pre pare: Prepare",
        "▸ Step 99999999999/99999999999 prepare: Prepare",
        "▸ Step : Prepare",
    ] {
        assert_eq!(parse(line), None, "{line:?}");
    }
    // A title may hold a colon of its own.
    assert_eq!(parse("▸ Step 2/3 x-y: a: b"), Some(step(Some((2, 3)), "x-y", "a: b")));
}
