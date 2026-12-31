# The `nice-dns` command contract

What scripts and the GUIs may rely on. The GUIs pin to this file: a change to a
row, a key or an exit code here is a change to the contract.

## `nice-dns status [--tsv]`

Schema line: `schema<TAB>nice-dns-status/1`, always the first row of `--tsv`.

`status` reads files only: the install's current generation, the controller's
receipt, its last observations (`observations.tsv`, which the controller writes
after every pass), its state and journal, the bridge files and the update-check
cache. It runs no probe, no container runtime, no scheduler and no network
call, so it answers in well under a second and may be polled every few seconds.
Values never carry control characters (tabs included); each is at most 200
characters. `obs` rows keep their tab separators and are cut at 400 characters.
A file `status` reads that is there but cannot be read — permissions, a parent
directory that cannot be entered, the wrong kind of file, or content that is not
what the controller writes — is never read as absent: its group gets a
`<group> unreadable <reason>` row (the reason names the file, under `~/`) and the
exit code is 2. Implemented by `lib/status.sh` (`nd_status_rows`); `nice-dns status`
without `--tsv` prints the same rows as sections.

### Exit codes

| Code | Meaning |
|---|---|
| 0 | The rows were printed. A stale controller is still exit 0; read `controller stale`. |
| 1 | Nothing is installed: `install installed no` and `install hint <the README's curl line>`. |
| 2 | A file `status` reads cannot be read (see the `unreadable` rows; 2 wins over 1, and the `install hint` row is still printed). Also, with nothing on stdout, a usage error, or an installed command whose kept source predates `status` (the message on stderr says to reinstall). |

### Rows

Every row after the schema line is `<group><TAB><key><TAB><value>[<TAB><value>...]`,
except `obs`, which is the controller's observation record copied as written.
Rows of a group come together, in this order of groups.

| Group | Keys and values |
|---|---|
| `install` | `installed yes\|no`; when installed: `generation <id>`, `source_commit <sha or unknown>`, `branch <name>`, `variant haproxy\|socat`, `pihole standard\|hardened`, `platform linux\|macos`, `lock sha256:<digest of release/images.lock>`, `ui window\|terminal\|none` (the UI that is installed; no row when the record is from before the choice); when not: `hint <the README's install line>`, which the `nice-dns` command adds (the library itself names no command). |
| `controller` | `mode active\|shadow\|not-installed`; `last_pass <epoch>\|never`; `verdict <text>\|unknown` — `OK`, `FAIL [<names>]` (optionally followed by ` indeterminate=(<names>)`) or `INDETERMINATE [<names>]`; `stale no\|<seconds>\|never\|future` — a pass older than 300 s is stale, and its observations are still printed; `future` is a pass dated after the clock (the clock moved back), also stale; `held <epoch>` — since when a running install, uninstall, restart or bridges change has stopped the passes: the last one says nothing about now, and DNS may be stopped (no row when none runs); `schedule loaded\|stopped` — `stopped` when the schedule is not installed or `nice-dns-health stop` stopped it (on macOS the stop keeps the agent's plist and leaves `schedule-stopped` beside the controller's receipt; `start` and an install remove it); when the state cannot be read, `unreadable <reason>`. |
| `obs` | The last pass's records, one per observation: `obs<TAB><name><TAB><verdict><TAB><ms><TAB><reason>`, with `<name>` like `container:pi-hole` or `route:cloudflare-onion` and `<verdict>` `healthy\|unhealthy\|indeterminate`. Absent when no pass was recorded. |
| `route` | `selected <route id> <state generation>`, from the controller's state. Absent before the controller has chosen a route. |
| `bridges` | `mode on\|off` (`on` unless the bridges toggle wrote `TOR_BRIDGES=off`); `count <n>` (bridge lines in `bridges.env`); `last_refresh <epoch>\|never`. |
| `update` | `result current\|available\|unknown`; with a cache, `checked_at <epoch>` and `remote_commit <sha>`; with none, `result unknown never-checked`. Only `nice-dns update --check` and `nice-dns update` write the cache, and the controller's twice-daily `nice-dns-health update-check`, which runs `nice-dns update --check` and keeps a check that did not finish as `unknown`. `auto loaded\|stopped` — `loaded` when that twice-daily check is scheduled (Linux: the `nice-dns-health-update.timer` enable link; macOS: the `org.nice-dns.health-update` plist with no `schedule-stopped` mark); `stopped` when it is not installed (shadow mode, or an install from before it) or `nice-dns-health stop` stopped it. |
| `helper` | `path <where nice-dns-helper is installed>` (`/usr/libexec/nice-dns-helper` on Linux, `/usr/local/libexec/nice-dns-helper` on macOS); `installed yes\|no` (the file is there and executable; it is never run); `version <v>`, what the current generation recorded after it installed or found the helper (`absent`; `unknown` when there is no generation or it recorded none). The version is the installed file's, whether or not this tree can use it. Actions without a terminal (the GUIs) need it. An install whose UI is not the window records `version absent` and removes the helper once that UI is in place (until then `installed` may still say `yes`): its root steps ask through sudo. |
| `admin` | `url <Pi-hole admin URL>`; when installed, `password_path <file holding the admin password>` — the path, never the password. |
| `recent` | The last five rows of the controller's journal, oldest first: `recent<TAB><epoch><TAB><target><TAB><result>`. |

A reader ignores a group or key it does not know; a new key is added without a
schema change, a changed meaning bumps the schema.

## `nice-dns update --check [--branch B]` and `nice-dns update [--force] [haproxy|socat] [--hardened|--standard] [--branch B] [--ui U]`

The check asks GitHub for the newest commit of the recorded branch (or `B`)
with `git ls-remote --heads` and compares it with the installed source commit.
`available` means the two DIFFER — usually the branch is newer, but an install
from a local commit the branch does not have reads as `available` too, and
`update` then installs the branch's commit. The check is the only part of
`status` and `update` that uses the network. Where `timeout` exists (Linux, and
macOS 27) it is the hard bound, 55 s, so the answer comes within a minute; without it, git's low-speed limit ends
only a transfer that has started, not a stalled name lookup or connection.

### Exit codes and output

The last line on stdout is the answer. Without `--check`, the installer's own
output comes before it.

| Code | Last line on stdout | Meaning |
|---|---|---|
| 0 | `current` | `--check`: the installed commit is the branch's. |
| 10 | `available <first 12 hex>` | `--check`: the branch has a different commit. |
| 1 | `unknown: <reason>` | Nothing is installed; the remote could not be reached; the branch does not exist there; git is missing; or the installed source was not a clean commit (`source_commit` not 40 hex, or `source_dirty` not 0). Nothing is installed by `update`, even with `--force`; without `--check`, stderr names `nice-dns reinstall`. |
| 0 | `already current` | Without `--check`, nothing different and neither `--force` nor `--ui`: nothing is installed. |
| 0 | `updated to <first 12 hex>` | Without `--check`: the branch's commit (with `--force` or `--ui`, even the same one) was installed like `nice-dns reinstall`, from a clone of the checked branch with the recorded choices (options override them; the branch only changes when `--branch` says so), and a second check says `current`. |
| 11 | `installed; the check now says <answer>` | The install finished, but the second check did not say `current` (the branch moved meanwhile, or the new record is not a clean commit). The stack runs what was installed. |
| 3 | — | The install failed (stderr names the installer's exit); the installer kept or restored the running stack, and stderr names `nice-dns reinstall --local`. |
| 2 | — | A usage error: `--local` (update installs the branch, not the kept source), `--check` with `--force` or a choice. |

### The cache `status` reads

A check of the recorded branch writes `update-check.tsv` in the controller's
state directory (0600, renamed over a temporary file):
`schema<TAB>nice-dns-update-check/1`, `checked_at <epoch>`, `branch <name>`,
`local_commit <40-hex sha, or - when the record names none>`, `remote_commit <sha or ->`,
`result current|available|unknown`. A check of another branch (`--branch`) keeps
nothing, and nothing is kept while the controller has no state directory.
`status` prints the cache as the `update` rows; it never asks the remote itself.

## `nice-dns bridges on|off|status`

The bridges mode is one line, `TOR_BRIDGES=on` or `TOR_BRIDGES=off`, in
`~/.config/nice-dns/bridges-mode.env` (0644, no secret). An absent file means
`on`. `on` and `off` write it, renamed over a temporary file in the same
directory. When the mode changed they then restart the proxy (macOS: the whole
stack) as `restart` does: the controller's schedules held and its state lock
taken, the restart journalled (`bridges mode-change <mode>`, then the service
restart's `requested` and `acknowledged`; the controller's next pass adds
`ready`), then a wait for DNS; the schedules are released on every exit. An
unchanged mode is written again and restarts nothing. They never touch `bridges.env`,
the bridge pool, so `on` uses the last good set again. Nothing reads the mode
file as shell: it is parsed for its `TOR_BRIDGES=` lines only, and a hand edit
that left more than one means its last, everywhere, as systemd's
`EnvironmentFile=` reads it. The controller also counts its cooldown from the
proxy restart. An uninstall removes the mode file and keeps `bridges.env`.

With bridges off, the ISP no longer sees obfs4 traffic. It sees plain
connections to Tor guards: it can tell Tor is in use, though still not what is
looked up. `off` says so before its answer.

### Exit codes and output

The last line on stdout is the answer.

| Code | Last line on stdout | Meaning |
|---|---|---|
| 0 | `Bridges are <mode>; the proxy restarted and DNS is answering.` | `on` or `off` changed the mode: the file holds it, the proxy restarted with it and DNS answers. `off` prints the note about what the ISP sees before it. |
| 0 | `Bridges are already <mode>; nothing restarted.` | `on` or `off` asked for the mode already in force (an absent file is `on`). |
| 0 | `last_refresh <epoch>\|never` | `status`: the `bridges` rows of `status --tsv` without the group column, in order: `mode<TAB>on\|off`, `count<TAB><n>` (bridge lines in `bridges.env`), `last_refresh<TAB><epoch>\|never`. |
| 1 | — | Nothing is installed (stderr: ``nice-dns is not installed; run `nice-dns install` ``); the mode file is not written. Or `on`/`off` would change the mode on an install whose proxy launcher does not pass `TOR_BRIDGES` (stderr: `predates the bridges switch` and ``Run `nice-dns update` first``): nothing is written or restarted. Or `on`/`off` could not write the mode file: stderr names its path, and the mode and everything else are unchanged. Or the controller stayed busy (stderr: `still busy`): the mode is unchanged. Or the restart failed (stderr: the mode is written and takes effect at the next proxy start; `nice-dns restart` applies it now, since asking for the same mode again restarts nothing) or DNS did not answer after it (stderr: `not answering yet`). |
| 2 | — | A usage error (no subcommand, another word, or more than one), with nothing on stdout; or `status` found a file it reads there but unreadable (an `unreadable<TAB><reason>` line, as in `status`). |

## `nice-dns switch proxy haproxy|socat` and `nice-dns switch pihole standard|hardened`

A switch reinstalls the source kept at the last install
(`~/.local/share/nice-dns/source`) with that one choice changed: the recorded
branch and the other recorded choice stay. It runs what `reinstall --local`
runs, through the install transaction and its rollback (DEC-018). It never
clones, and the installed commit (`source_commit`) does not change. The
GUIs' actions `proxy-haproxy`, `proxy-socat`, `pihole-standard` and
`pihole-hardened` (gui/share/actions.tsv) run these four commands.

### Exit codes and output

The last line on stdout is the answer; the installer's own output comes before it.

| Code | Last line on stdout | Meaning |
|---|---|---|
| 0 | `Switched: the proxy is now tor-<variant>, and DNS is answering.` or `Switched: Pi-hole is now the <flavour> one, and DNS is answering.` | The install with the new choice finished: the installer returns only after DNS answers through the new stack. `status` shows the new `variant` or `pihole`. |
| 0 | `Already <choice>; nothing changed.` | The choice asked for is the one installed; no installer ran. |
| 1 | — | Nothing is installed (stderr: ``nice-dns is not installed; run `nice-dns install` ``), or there is no kept source (stderr names the missing directory and ``nice-dns reinstall``), or the record names no variant or flavour. Nothing ran. |
| 2 | — | A usage error (no word, an unknown word, or more than two), with nothing on stdout. Nothing ran. |
| 3 | — | The install failed (stderr: `the switch did not happen`, and which proxy or Pi-hole still runs): the installer kept or restored the running stack. |

## `--ui auto|window|terminal|none` and `nice-dns ui`

`nice-dns install`, `reinstall` and `update` take `--ui`; the install scripts
take the same word in `NICE_DNS_UI`. It picks the UI of this machine:

- `window`: `nice-dns-gui` and the helper it needs (macOS: `nice-dns.app`).
- `terminal`: `nice-dns-tui`, and no helper (Linux only).
- `none`: no UI and no helper (Linux only).
- `auto`: the window on a machine with a desktop, which is a `.desktop` file
  in `/usr/share/xsessions` or `/usr/share/wayland-sessions`; the terminal UI
  on one without. macOS always gets the window.

The choice is recorded, and every later install, `reinstall`, `update` and
`switch` without `--ui` keeps it; `--ui auto` goes back to looking. A record
from before the choice means `auto`. After a whole install the other UI goes,
and with the window the helper; a chosen UI that could not be fetched or does
not start leaves the earlier one, and the install says so in its last lines.
A failed install leaves the UI, the helper and the recorded choice as they
were. Another word is a usage error: exit 2, and nothing changed.

`nice-dns ui` opens the UI that is installed, in place of itself: the window,
the app on macOS, or the terminal UI in the terminal it is run from.

| Code | Meaning |
|---|---|
| the UI's own | The UI was started (macOS: `open`'s status). |
| 1 | Nothing is installed; no UI is (stderr names `nice-dns reinstall --ui ...`); the UI is a window and there is no display; or it is the terminal UI and this is no terminal. Nothing was started. |
| 2 | A usage error: `ui` takes nothing. |

## The installer's step lines

`nice-dns install`, `reinstall`, `update` and `switch`, and the install
scripts themselves, name their steps on stdout, on Linux and macOS alike.
Each line is printed once, when its step starts, among the installer's other
output:

```text
▸ Step 1/4 prepare: Prepare the new images
▸ Step 2/4 replace: Replace the running stack
▸ Step 3/4 connect: Wait for Tor to connect
▸ Step 4/4 confirm: Confirm that DNS answers
▸ Step rollback: Put the earlier stack back
```

The form is `▸ Step <n>/<total> <id>: <title>`, or `▸ Step <id>: <title>` for
a step outside the count. The ids are the contract; a title is for people.

- The stack is untouched until `replace`. On macOS the images are built
  inside `replace`.
- A failure ends the steps: the last one named is where it happened. From
  `replace` until DNS is confirmed, `rollback` follows it, and then the error
  on stderr. A first
  install prints `rollback` too, though it has no earlier stack: it takes the
  new one away.
- No line says that the last step ended. The exit code does.
- `update` and `switch` print their answer after the installer's output, so
  it is still the last line on stdout. An `update` or a `switch` that installs
  nothing prints no step line, nor does an install script older than this
  section.

`gui/core` (`steps.rs`, a Rust crate with no toolkit in it) reads these lines
for the Linux UIs, and also the status rows, the action table and the check
table; `gui/mac/Sources/NiceDNSKit` does the same in Swift. Both are tested
against `gui/share/fixtures/install-steps.txt`, an installer's own stdout.

## Consumers: `nice-dns-gui` (Linux)

`nice-dns-gui` (`gui/linux`, GTK 4 and libadwaita; installed by the Linux
installer from a release asset, `docs/release-inputs.md`) reads this contract
and nothing else:

- It runs `nice-dns status --tsv` when its window opens and every 5 s, and
  refuses any schema but `nice-dns-status/1`. Exit 1 (or 2 with
  `install installed no`) is the not-installed page with the hint; exit 2
  with rows of an installed stack lists the `unreadable` rows; anything else
  is one error page naming what went wrong.
- The window is one page: the headline with Run checks, a card for the
  problem to fix first, the lookup path, the bridges and automatic-check
  switches, the Pi-hole admin page, the last repair with its history, and the
  checks that belong to no step. A step of the path opens its checks under
  it. While the card has a button, that button stands in for Run checks. The
  gear opens Settings: the two selectors, the installed version, the update
  check, restart, reinstall and uninstall. A different version is announced
  by a banner on the page and nowhere else; Check now asks at once whether to
  install the one it finds.
- Every button, the two switches and the update banner is a row of
  `gui/share/actions.tsv`: the command words it runs as a subprocess of
  `nice-dns` or `nice-dns-health` (the first on `PATH`, else where the
  installer put them), with no shell. It reads exits and last lines as the
  tables above say: `update --check` 0 and 10 are answers, `update` 11 is an
  install whose re-check disagreed, and a root step a person dismissed or
  could not authorise shows `authorisation cancelled` or `not authorised`.
- While an action runs, the bar under the page shows the installer's steps
  (from its step lines on stdout), the current one and the elapsed time; a
  failure names the step it stopped in and opens the output. A command with
  no step lines shows the elapsed time alone.
- Settings' Proxy selector (haproxy, socat) and Pi-hole selector (standard,
  hardened) are the rows `proxy-haproxy`, `proxy-socat`,
  `pihole-standard` and `pihole-hardened` (`nice-dns switch ...`). Each shows
  the `install variant` / `install pihole` row; a missing or other value
  disables it and shows `unknown`. Picking the other value asks first; while
  the switch runs the selector shows the new value, and a failed switch (or
  Not now) puts it back on the installed one. No row has two places; the
  card's button is a shortcut to one of them.
- One action runs at a time (both selectors are disabled while one runs);
  uninstall (typed), reinstall, update and a switch ask first.

Its hooks are for tests and live proofs, not for people. A picture is
`nice-dns-gui --screenshot <png> [--view main|settings] [--dark] [--width <px>] [--run <id>]`.

| Hook | What it does |
|---|---|
| `--check` | Reads the status once with no display; prints one line; exit 0 installed, 1 not installed or no `nice-dns` (the line names the path looked for), 2 otherwise. |
| `--screenshot <png>` | Shows the window for the status, renders it into `<png>` and exits (needs a display; Xvfb will do, with `GDK_BACKEND=x11` in a Wayland session). Light unless `--dark` is given. |
| `--view main\|settings` | With `--screenshot`: the page, or the page with Settings open. |
| `--dark` | With `--screenshot`: the dark appearance. |
| `--width <px>` | With `--screenshot`: the window's width, 360 to 4000. |
| `--run <id>` | With `--screenshot`: starts action `id` first, with no dialog, so the picture shows it running or ended. The action really runs, and the hook does not wait for it: it exits about 2 s later, and the command, with nobody reading its output, may stop partway (an install rolls back). Use it with a fake `nice-dns`; `--run-action` runs an action to its end. |
| `--run-action <id> --exit` | Runs one action of the table with no dialog, prints the log pane and exits with the action's status. |
| `--probe <id>` | Clicks `id` as a person would and prints what the window shows before, during and after (the test suite's hook). For a selector id it prints the question with its dialog open, then answers Switch, so the switch really runs; with `NICE_DNS_GUI_PROBE_ANSWER=cancel` it answers Not now. It also prints which actions the page and Settings offer. |
| `--probe steps` | Presses each step of the lookup path from the keyboard and prints the checks under it, then those of no step. |
| `--version` | `nice-dns-gui <version>`. |

`NICE_DNS_GUI_STATUS_CMD` replaces the status command for the fixture tests.

## Consumers: `nice-dns-tui` (Linux)

`nice-dns-tui` (`gui/tui`, one static program; installed by the Linux
installer from a release asset, `docs/release-inputs.md`) is the UI of a
machine without a desktop. It shares `gui/core` with the Linux GUI, so it
reads the same status every 5 s, refuses the same schemas and runs the same
rows of `gui/share/actions.tsv`, one at a time, with the same questions
first. An action runs on a terminal of its own: a password prompt of sudo
appears in the UI and what is typed goes to it alone, unseen and unkept.
When the connection drops, the action runs to its end; a question it asks
after that gets the end of input.

Its hooks are for tests and live proofs:

| Hook | What it does |
|---|---|
| `--check` | As the Linux GUI's. |
| `--screen <columns>x<rows>` | Prints one frame for the current status as text. |
| `--run-action <id> --exit` | Runs one action of the table with no question of its own, prints its output and exits with the action's status. A prompt is printed and answered from stdin. |
| `--version` | `nice-dns-tui <version>`. |

`NICE_DNS_GUI_STATUS_CMD` replaces the status command for the fixture tests.

## Consumers: `nice-dns.app` (macOS)

The menu-bar app (`gui/mac`, Swift; installed by the macOS installer into
`~/Applications/nice-dns.app` from a release asset, `docs/release-inputs.md`)
reads this contract the same way as the Linux GUI:

- It runs `nice-dns status --tsv` when it starts and every 5 s, and refuses
  any schema but `nice-dns-status/1`. It finds `nice-dns` on `PATH`, else in
  `~/.local/bin`, else where the installer falls back to; the commands it runs
  get `~/.local/bin`, `/opt/homebrew/bin` and `/usr/local/bin` on their `PATH`.
- Every button and switch that runs a command is a row of its bundled copy of
  `gui/share/actions.tsv` (checked against the shared table at build time).
- The window is the Linux window's page, with the same words
  (`gui/mac/Sources/NiceDNSKit/Page.swift`): the headline, the problem card,
  the lookup path with each step's checks, the switches, the Pi-hole admin
  page, the last repair, the checks of no step, and the banner for a
  different version. The bar under it shows the installer's steps in the same
  way.
- The gear and Command-comma open Settings, a window of its own with what
  Linux has there. The Proxy and Pi-hole selectors are the same four `switch`
  rows, set and put back as on Linux. A question is asked in the window it
  came from; an action started in Settings closes it and shows the page.
- The menu-bar panel shows the window's headline and problem card, the path
  as one line, the bridges switch, Run checks, Open Pi-hole admin and Restart
  everything, and leads to the window and Settings; for a different version it
  has a row that opens the window with its banner. It has no control the
  window lacks. An action started there opens the window only when it asks a
  question or fails.
- The menu-bar symbol follows the headline's level
  (`gui/mac/Sources/NiceDNSKit/Level.swift`): green when DNS is protected; red
  when it is down or the status cannot be shown; amber when a check needs
  attention, the last pass is stale or a change runs (`controller held`); grey
  when nothing is installed or no pass has run yet.
- One action runs at a time; uninstall (typed), reinstall, update and a
  switch ask first.

Its hooks are for tests and live proofs. The program is
`~/Applications/nice-dns.app/Contents/MacOS/NiceDNSGUI`; over ssh, run it in
the user's gui domain (`launchctl asuser`), where the stack's commands see the
container runtime.

| Hook | What it does |
|---|---|
| `--check` | Reads the status once; prints one line; exit 0 installed (`installed: generation <g>; controller <verdict>, <freshness>`), 1 not installed or no `nice-dns` (the line names the path looked for), 2 otherwise. |
| `--screenshot <png>` | Draws the window for the current status into `<png>` from an off-screen window (no Screen Recording permission) and exits. |
| `--view main\|settings` | After `--screenshot <png>`: the page, or the Settings window (exit 1 when nothing is installed). |
| `--screenshot-panel <png>` | Draws the menu-bar panel in the same way. |
| `--run-action <id> --exit` | Runs one action of the table with no dialog, prints the output pane and exits with the action's status; an action that runs no command (`open-admin`, `show-password-path`) is refused with exit 2. |
| `--version` | `nice-dns-gui <version>` (the release tag without its `v`). |

`NICE_DNS_GUI_STATUS_CMD` replaces the status command for the fixture tests.
