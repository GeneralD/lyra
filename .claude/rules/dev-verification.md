---
paths:
  - "**/*.swift"
  - "**/Package.swift"
---

# Dev Verification — Run the Debug Build, Not the Installed One

When you need the user to **visually verify lyra runtime behavior** (overlay
rendering, ripple, lyrics, wallpaper — anything that requires the daemon to
actually run and draw on screen), you must make the debug build the *only*
running instance. On a machine where the Homebrew service is installed, that
means taking the brew service offline first, running the debug build in the
foreground, letting the user confirm, then **restoring the service to its
prior state**.

This is a standing behavioral mandate. **Whenever runtime verification is
wanted — whether you propose it OR the user says they want to check something
(e.g. "I want to see how this looks", "動作確認したい") — drive this
stop → run → restore cycle yourself.** Stop the running (brew) instance, show
the debug build, then put the service back. Do not tell the user to wrestle
with the lock race or the service lifecycle by hand.

## Why the installed service gets in the way

- The brew service (`sh.brew.lyra`; `homebrew.mxcl.lyra` on older Homebrew) runs under launchd with
  `KeepAlive = true`. Killing it (`SIGTERM`/`SIGKILL`) cannot keep it
  down — launchd resurrects the brew binary the instant it dies, and the
  resurrected process re-grabs the single-instance flock at
  `~/.cache/lyra/lyra.pid`. The debug `lyra daemon` then loses the race and
  never starts. Since #385 `lyra stop` knows this: while launchd has the brew
  job loaded it sends no signal and refuses, pointing at
  `brew services stop lyra`; `lyra start` / `lyra restart` ask launchd
  (`launchctl kickstart`) instead of spawning a second daemon.
- If both instances *do* run (e.g. with separate lock dirs), **both draw the
  overlay**. Z-order becomes ambiguous — you cannot tell which build you are
  looking at — and `check-overlay.swift` (matches `kCGWindowOwnerName == "lyra"`)
  reports multiple windows (a `WARN` line, then one verdict per window;
  `--pid <pid>` checks only the windows that process owns). Verification
  becomes meaningless. Exclusivity is required, not coexistence.
- Only `brew services stop lyra` (which boots the launchd job out, like
  `launchctl bootout gui/$UID/sh.brew.lyra`) keeps it down. General
  principle: **a KeepAlive launchd job must be booted out, not just killed.**

## Procedure

The debug daemon is foreground and blocks its terminal until Ctrl-C. The
overlay check must therefore run from a **second terminal** while the
daemon is still alive — running both in the same shell block would
make the check execute only after the daemon has already exited.

### Terminal A — pre-setup + keep the debug daemon alive

```sh
# 1. Capture prior state — is the brew service running?
brew services list | grep '^lyra'        # note "started" vs "stopped"/"none"

# 2. If it was started, take it offline so KeepAlive cannot resurrect it.
brew services stop lyra

# 3. Build and run the debug build in the FOREGROUND.
#    This blocks the terminal until Ctrl-C — intentional. `daemon` keeps
#    logs visible; `start` (detached, stdout nulled) is wrong for dev
#    verification.
swift build && .build/debug/lyra daemon
```

### Terminal B — runs WHILE Terminal A's daemon is alive

```sh
# 4. Let the user verify visually. Optionally assert the overlay is live
#    (now unambiguous — only the debug instance is running):
swift .claude/scripts/check-overlay.swift
```

What `check-overlay.swift` checks, per lyra window (#377, #407):

1. **Structure** (no permission needed): the window is on screen, its alpha is
   above 0, its bounds equal one online display's (a display asleep while the
   system is awake still counts), its layer is the desktop window
   level + 1 (where `AppWindow` puts it), and its sharing state is not "none".
2. **Permission**: `CGPreflightScreenCaptureAccess()`, which never prompts. It
   asks about whatever runs the script (the terminal, Claude Code, ssh), not
   about lyra. Without it the pixels are not checked, so a missing permission
   is never reported as a blank window.
3. **Pixels**: `screencapture -x -o -l<windowID>` twice, `--interval` seconds
   apart (default 1.5; each capture gives up after 10 s), into an owner-only
   temporary directory. Each PNG is deleted as soon as it is decoded, and the
   directory is removed at the end and on SIGINT / SIGTERM / SIGHUP, which
   also kill a `screencapture` still running (a SIGKILL leaves the directory
   under `$TMPDIR/check-overlay-*`). Each capture is
   shrunk to a 96x54 grid and only its centre is read (the region #373 used):
   - **transparent**: the centre's mean alpha is below 10% in either capture;
   - **dark**: under 2% of the centre's cells are lit (R+G+B above 24 of 765);
   - **changed**: the mean per-channel difference between the two captures is
     at least 1 of 255.

   Dark and unchanged is blank; lit but unchanged is frozen; changed is alive,
   however dark the scene. Lyrics columns, the ripple and a side spectrum can
   cross the centre, so a frozen wallpaper under moving lyrics still passes,
   and with `--no-liveness` (one capture) a dark scene reads as blank. With no
   wallpaper configured the window is see-through, but lyrics covering the
   centre can lift its alpha past 10% and read as frozen or alive: use
   `--no-wallpaper` when no wallpaper is configured.

| Exit | Meaning |
|---|---|
| 0 | Every lyra window passed |
| 1 | Bad arguments or an unexpected error |
| 2 | No lyra window (for `--pid`, none of that process) |
| 3 | Structure: off screen, alpha 0, bounds match no display, wrong layer, or not capturable |
| 4 | Blank: the centre is black and did not change |
| 5 | Frozen: the centre did not change. Expected while the occlusion pause (#355), system sleep or a dimmed display holds the wallpaper |
| 6 | No Screen Recording permission for the app running the script; structure was fine |
| 7 | `screencapture` failed or took longer than 10 s |
| 8 | Transparent: no wallpaper layer is attached (mean alpha of the centre below 10% in either capture). Expected when the config sets no wallpaper; rerun with `--no-wallpaper`, which checks the structure only |

With several windows the first failing one decides the exit code. Options:
`--pid <pid>`, `--no-wallpaper`, `--no-liveness` (one capture, no frozen
check), `--interval <seconds>`. `--classify <first.png> [<second.png>]`, on its
own as the first argument, runs the pixel verdict on saved images, to try the
thresholds without a broken daemon. Never keep or post a capture: it shows
the wallpaper, the lyrics and the track.

When a window reads as frozen or blank without an occlusion pause or a sleeping
display to explain it, read `${XDG_CACHE_HOME:-~/.cache}/lyra/starvation.log`
(#377). A line there means the daemon's main thread woke 2 s or more late at
that moment, and carries the load and the main thread's priority. The line is
written once the main thread runs again, so a thread that is still blocked has
none yet. Read a line as evidence of a stall, not a missing line as proof that
none happened: a stall within a minute of the last line is only counted, and
the count is written only if a later stall writes a line. While the window is
still frozen, a missing line is expected: a blocked thread cannot write one.
Once it has recovered, a line at the recovery is the stall; a freeze with a line
within a minute before it may be a stall the log only counted; with no line
anywhere near it, look elsewhere first.

A thread that is blocked right now shows up in `lyra.pid` instead (#412). While
the daemon runs, the file holds two lines: its pid, then a heartbeat the main
thread rewrites on start and every 2 s,
`v1 <uptime> <interval> <lag> <worst lag, last 60 s> <stalls> <worst lag since start>`
(seconds, fixed width). Read it twice, a few seconds apart: a heartbeat that
does not change while the daemon is alive means the main thread is not running
at this moment. A line read while no process holds the lock is left over from
a daemon that died, not a current reading; a new daemon empties the file when it
takes the lock. `.build/debug/lyra healthcheck` reads it for you: its `Daemon`
line (#413) warns from 2 s late and fails from 10 s.

### Starvation drill — the `Daemon` line under saturation (#413)

Tests fix the lock contents and the clock, so they cannot show that the 2 s
timer really falls behind on a saturated machine, or that it does not on a
healthy one. This drill does. It saturates the whole machine, so run it only
when the user has agreed to that, and stop the burners however it ends.

Instead of step 3's plain run, start the daemon the way the #373 daemon ran: as
a launchd job with no `ProcessType`, which gets launchd's light resource limits.
`taskpolicy -c utility` is not a substitute. It also puts the main thread at 20,
but on 2026-12-12 a daemon started that way kept its 2 s timer on time at a
1-minute load of 293 on 10 cores, while the same build as a launchd job with no
`ProcessType` fell 11 s behind at 344 (#377). The job has no `KeepAlive`, so
`bootout` keeps it down.

```sh
plist="$(mktemp -d)/dev.lyra.drill.plist"
cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>dev.lyra.drill</string>
  <key>ProgramArguments</key>
  <array><string>$PWD/.build/debug/lyra</string><string>daemon</string></array>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>RunAtLoad</key><true/>
</dict></plist>
EOF
launchctl bootstrap "gui/$(id -u)" "$plist"
```

Then, once the daemon has run for a minute (its start-up can be late on its own):

```sh
ps -M -p "$(pgrep -f "$PWD/.build/debug/lyra daemon")" | head -3   # main thread priority should read 20
uptime && .build/debug/lyra healthcheck     # usual load: Daemon PASS

# Saturate with 12 burners per logical core (#373 saw 11.6 to 23.4 per core)
# and read the line every 30 s for 5 minutes. The 1-minute load needs about
# 3.5 minutes to pass 11.6 per core; Ctrl-C once it has and Daemon reads WARN
# or FAIL. The drill is a shell of its own, so `$$` is that shell and `pkill -P`
# stops its children and nobody else's. It keeps no pid file to record a burner
# in, so there is no gap between starting one and knowing about it, and an
# interrupt at any moment still reaches every burner. The burners get KILL: one
# stopped just after `&` may not have exec'd `yes` yet, and a TERM reaching it
# then is lost to the shell's trap reset.
sh -c '
  trap "pkill -KILL -P $$" EXIT
  trap "exit 130" INT TERM HUP
  n=$((12 * $(sysctl -n hw.logicalcpu)))
  for _ in $(seq "$n"); do yes > /dev/null & done
  for _ in $(seq 10); do sleep 30; uptime; .build/debug/lyra healthcheck | grep Daemon; done
'
# A burner whose shell died without cleanup has been adopted by launchd (parent
# pid 1), so this sees only leftovers, never another `yes` that is still wanted.
pgrep -P 1 -x yes || echo "no burners left"
```

Last, with the burners gone, cover the overlay with a full-screen app for two
minutes (the occlusion pause, #355, and App Nap may coalesce timers) and run
`.build/debug/lyra healthcheck` from a terminal on another space: `Daemon`
should still pass. Other jobs keep the load up after the burners stop, and a
WARN while it is still high is that load, not the full-screen app: the
`starvation.log` line for the stall carries the load to tell them apart. Paste
three `Daemon` lines into the PR, each with the `uptime` before it: the usual
load, the last one under saturation, and the full-screen one. Then stop the job
in place of step 5's Ctrl-C:

```sh
launchctl bootout "gui/$(id -u)/dev.lyra.drill"
```

### After verification — stop and restore

```sh
# 5. In Terminal A: Ctrl-C to stop the debug daemon.

# 6. ALWAYS restore prior state (Terminal A or B, after Ctrl-C):
brew services start lyra                  # only if step 1 showed "started"
```

## Guardrails

- **Always restore.** Never leave the machine with the brew service stopped.
  Run the restore step even if the build or run failed partway.
- **Restore to prior state, don't impose a new one.** Only `brew services
  start lyra` if step 1 showed it was `started`. If the user had it off, leave
  it off.
- **Keep the build portable — never bake brew into the Makefile.** This is an
  agent operational responsibility, not a build target. `swift build` / `make`
  must stay brew-agnostic so CI, Linux, non-brew, and `lyra start` users are
  unaffected.
- **Manual (`lyra start`) installs need no brew commands.** A daemon started
  by `lyra start` (no KeepAlive) is stopped sufficiently by `lyra stop`;
  restart with `lyra start`. Detect which flavor is running before acting —
  `lyra stop` itself refuses (exit 1) while a brew job is loaded, so it never
  takes the brew service offline for the verification cycle.
- **The debug binary is a different path** (`.build/debug/lyra`) than the brew
  binary. It shares the real config and `~/.cache/lyra` (intended — you are
  verifying real behavior), but TCC-gated capabilities granted to the brew
  binary may need granting to the debug path too if a feature depends on them.

## When to use the VM lane instead

This document covers **host-side visual verification** (overlay rendering,
ripple, lyrics, wallpaper). For scenarios that require OS-level side effects
without touching the developer's machine — launchd KeepAlive, guest reboot,
unified log observation, CPU/memory profiling — use the UTM VM lane instead:

- `.claude/rules/vm-verification.md` — lyra VM verification lane map and harness usage
- `.claude/scripts/lyra-vm-harness.sh` — harness script (boot / run-lyra / capture / restore)
