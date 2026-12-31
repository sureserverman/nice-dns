# Task 2.2 — the window on mint

2026-12-31, release build of 6071f21 (sha256 bf4929e7d6b8), copied to a new
directory on mint and removed after. It ran in the user's X session through
`systemd-run --user`; no `GSK_RENDERER` was set (DEC-027).

- **Page** (`main.png`): `--screenshot --view main`, exit 0. Live status: every
  step of the stack green, the banner because `main` has a different commit.
- **Settings** (`settings.png`): `--view settings`, exit 0, with
  `GDK_DEBUG=no-vsync`.
- **Restart** (`restart-running.png`, 19 s in, that one window's pixels taken
  with `xwd` and cropped): `--run-action restart --exit`,
  exit 0 after 34 s, last line `finished (exit 0)`; all four containers were
  recreated and `dig @127.0.0.1 cloudflare.com` answered NOERROR.

- **Restart by its button** (at the gate): `--probe restart` in a private Xvfb
  on mint's own session bus, exit 0, `state=finished` after 25 s. Closing the
  window while it ran was refused. DNS gave no answer for about 20 s and
  answered from 26 s on.

Deviation: mint's screen was locked and its monitor off, so the compositor
gave no frames. The first run of `--view settings` exited 0 with a picture of
the page alone (BL-079). `GDK_DEBUG=no-vsync` was set for the Settings picture
and for the restart. The page's picture needed nothing.

Limit: `--run-action` reads the status once, so the headline in
`restart-running.png` is from before the restart. The `nice-dns` installed on
mint (6ccebe8) has no `controller held` row yet, so the window's "nice-dns is
being changed" was seen only on a fixture.
