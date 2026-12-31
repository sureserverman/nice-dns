# Task 2.3 — live from the v1.8.0 release

2026-12-31, both machines installed from 04dc32b (branch `window-macos`), whose
`release/assets.lock` is the same as main's bda0859.

- **mint** (`live gui-linux`, run 20261231T145124Z-bb65e5a4): 9 of 9 passed,
  receipt with 6 scenarios and 0 errors. Pictures: `gui-linux.png` (page),
  `gui-linux-settings.png` (Settings).
- **the Mac** (`live gui-mac`, run 20261231T163247Z-e956a827): 10 of 10 passed,
  receipt with 7 scenarios and 0 errors, app 1.8.0. Pictures: `gui-mac.png`,
  `gui-mac-settings.png`.

The session read the four pictures: each page shows the live stack as protected,
each Settings picture shows Settings.

Deviation: the first Mac run (20261231T145124Z-e9316ebc) stopped before it
changed anything, because the Mac had 12 GiB free and a build needs 20. The
owner agreed to delete five unused images there, and the run was repeated.

Limit: that the Settings picture really shows Settings is checked only by its
hash differing from the page's, and by a person reading it (BL-079).
