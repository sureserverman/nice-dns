# Task 2.2 — one install that upgrades Apple's `container`

2026-12-31, the Mac (macOS 27.3.1), run 20261231T190212Z-d371e24f. One
`target.sh install-cell`, cell `socat/standard`, from be12d5b. Exit 0 in 78 s.
Times are GMT.

| | before | after |
|---|---|---|
| `container` | 1.7.1 (Homebrew 1.7.1_3) | 1.8.0 |
| `vminit:0.60.1` (init image of 1.8.0) | absent | present |
| `builder:0.13.3` (builder of both versions) | present | present |
| DNS at 172.31.240.250 | answers | answers |

The order in the installer's output:

    19:04:14 ==> Fetching container from homebrew/core
    19:04:17 ▸ Fetching ghcr.io/apple/containerization/vminit:0.60.1, which the container runtime needs
    19:04:26 ▸ Step 2/4 replace: Replace the running stack
    19:04:36 ==> Upgrading container (1.7.1_3 -> 1.8.0)
    19:05:25 Chain is resolving, and Unbound resolves over its authenticated route.
    19:05:28 installer_exit 0

**DNS away:** 57 s between the last answer and the next one (19:04:26 to
19:05:23), one fresh name every 2 to 6 s. Every name asked while the image was
fetched was answered.

**Premises that held:** 1.7.1 runs on the data 1.8.0 wrote (DNS 13 s after its
start), and 1.7.1 can pull the newer version's init image.

**Not shown:**

- A second pull line. The plan wanted both images absent, but
  `container image delete` skips an image the installed runtime names as its
  own and still exits 0, and 1.7.1 names the same builder as 1.8.0. A real
  1.7.1 host has that image too. The fakes cover two missing images
  (`tests/integration/runtime-images.sh`).
- The images cannot be fetched: `container` stays at its version, and the next
  install tries again.
- An image missing with no upgrade pending: fetched, or the install ends before
  the stack is touched. Both need a Mac that cannot reach ghcr.io or that lost
  its images; the fakes cover them.

The 1.7.1 folder was unpacked by hand. It got a copy of the 1.8.0 install
receipt with the version changed, as a poured package has one.
