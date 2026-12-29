# Preview Closer

![The Preview Closer card, with the app icon: a white document with a red close badge on a blue rounded square](media/social-preview.png)

A macOS menubar app that quits Preview once its last document is closed. That is the
whole feature.

macOS used to let the last window close take the app with it. It doesn't any more, and
Preview in particular lingers with nothing open. Preview Closer puts that behaviour back,
for Preview only.

## Heads-up

I didn't write this code, and I haven't reviewed it. It was written entirely by an AI coding agent, to solve one very specific problem in my own setup. It works for me, but that's the only guarantee I can give, so read it before you run it.

I'm sharing it because it might be useful to someone else, and putting useful things online is still something I care about.

Since it's built around my own needs, I may not merge pull requests, especially ones that take it in a different direction. Suggestions and issues are still welcome: if something is broken or there's a better way to do it, I'd like to know. And if you need it to work differently, fork it and make it yours.

## Why not just count windows

Close the last file in Preview and it reports **zero documents but one window**. The
window is a leftover with no document behind it. So a tool that counts windows never sees
Preview reach zero, and once it's tuned aggressively enough to catch that case it starts
quitting apps that genuinely do have windows open. Accessibility window queries come back
empty during display sleep, screen lock, full screen, and on other Spaces.

Preview Closer asks Preview how many _documents_ it has, using the Standard Suite
`count documents` Apple event. That number doesn't care about sleep, locking, Spaces,
minimising or full screen.

## Rules it follows

- Quits Preview when the document count reads `0` for 2 seconds straight.
- Only after Preview has had at least one document open since it launched, so opening
  Preview on its own to browse with <kbd>⌘O</kbd> won't kill it.
- Never acts on a non-answer. If Preview doesn't reply, or replies with an error, that is
  "don't know", never "no documents".
- Stops polling entirely while the Mac sleeps, while the screens sleep, and while the
  session is switched away. Silence from a sleeping Mac is not evidence of anything.
- Stops polling entirely when Preview isn't running. Zero measurable CPU in that state.
- Waits 20 seconds after launch before the first permission check, so it never asks
  during the login stampede. See Permission below.

## Install

```sh
brew trust --cask fharper/tap/preview-closer
brew install fharper/tap/preview-closer
```

Preview Closer isn't notarized, so macOS blocks its first launch. To allow it, open System Settings > Privacy & Security and click Open Anyway.

Launch at login is switched on the first time it runs, and can be turned off from its menu.

To build and install it from source instead, run `./build.sh --install`; see [Build](#build).

## Permission

One prompt: **Automation → Preview**. It appears the first time Preview runs after
install, not at login, because Automation consent can't be requested without a running
target to name. Refuse it and the menu shows "Needs permission to control Preview…".
Clicking that opens the right pane in System Settings.

### The starved-tccd failure, and why the app waits before asking

On 2026-09-30, on macOS 27, the app claimed it needed permission it already had. The
cause was not the app and not the grant:

```text
tccd: SecStaticCodeCreateWithPath(.../PreviewCloser) fails for bundle (null): 100024
tccd: Refusing ... (kTCCServiceAppleEvents) ... unable to compute designated requirement
```

`100024` is POSIX `errno` 24, `EMFILE`, too many open files, encoded as `100000 + errno`
(`security error 100024` spells it out). Every login item hit `tccd` at once after boot,
it ran past the stock 256 file-descriptor limit, and it could no longer open app bundles
to compute their designated requirements. Rather than fail, it answered "not permitted":
132 times in one minute, across 20+ unrelated apps.

macOS caches that answer for the life of the asking process. One unlucky question at
login therefore leaves the app permanently sure it has no permission, while System
Settings shows it granted. Nothing inside the process can clear it.

Two defences, in order:

1. **Ask late.** The first consent check waits 20 seconds after launch, which puts it
   well clear of the stampede. This alone would have avoided the incident.
2. **Relaunch once.** If a denial arrives anyway, the app restarts itself and asks again
   against a fresh cache. Marked on disk at
   `~/Library/Application Support/Preview Closer/last-permission-retry`, which only a
   grant removes, so a genuine refusal settles into the normal "Needs permission…" state
   instead of looping.

Separately, raising the system-wide limit past Apple's 256 makes the starvation far less
likely for every app on the machine, not just this one. `launchctl limit maxfiles` shows
the current value.

### Entitlement

Under the hardened runtime this needs `com.apple.security.automation.apple-events`, which
is in `PreviewCloser.entitlements`. Without that entitlement macOS doesn't just deny the
event, it silently refuses to show the prompt at all:

```text
Prompting policy for hardened runtime; service: kTCCServiceAppleEvents
requires entitlement com.apple.security.automation.apple-events but it is missing
```

## Menu

| Item | |
| --- | --- |
| Status line | Whether Preview is running and how many documents it has |
| Pause / Resume | Stops and restarts watching |
| Launch at Login | Registers the app with `SMAppService` |
| Quit Preview Closer | |

## Cost

Measured on an M-series Mac, macOS 26.6:

| | |
| --- | --- |
| Preview not running | no measurable CPU over 30 s; the timer is invalidated, not idling |
| Preview running, polling once a second | ~40 ms of CPU per 30 s, about 1 ms per poll |
| Memory | ~60 MB resident, essentially all of it the AppKit baseline |
| On disk | 640 KB bundle, 146 KB binary |

A slower poll while Preview sits in the background was tried and reverted. Whether Preview
may be quit depends on having _seen_ a document. At a five second interval, a document
opened and closed between two samples was never seen at all, and Preview then stayed open
forever. One second costs about a millisecond. That is not a price worth paying in
reliability.

## Tests

```sh
./test.sh
```

Drives the installed app against the real Preview: last document closed, two documents
with one closed, a bare launch left alone, Preview in the background, Preview quit and
relaunched, Preview Closer restarted, and Pause/Resume. It opens and closes Preview
repeatedly, so don't run it with unsaved work in Preview. It never sleeps the display.
Pause/Resume clicks the menubar icon, so turn it on in System Settings > Menu Bar
first if you hid it: macOS hides it from scripts too, and the test stops there.

The sleep path is not in the suite, because testing it means blanking the screen. While
the Mac or its screens sleep, or the session is switched away, the log shows
`timer stopped` and no ticks, then `timer running` once the last of them ends.

## Debugging

Logging is at debug level, so it costs nothing until you go looking:

```sh
log stream --predicate 'subsystem == "dev.fred.previewcloser"' --debug
```

You'll see the poll timer starting and stopping, each document count, and why a tick was
skipped.

To check the grant itself rather than what the app thinks of it: on macOS 27 the
per-user TCC database moved out of `~/Library/Application Support/com.apple.TCC/` into a
protected data container, under a per-user UUID. Derive the path, don't hardcode it:

```sh
DB=$(find /private/var/containers/Data/ProtectedSystem -maxdepth 6 \
       -path "*com.apple.TCC/TCC.db" -user "$USER" 2>/dev/null | head -1)
sqlite3 "$DB" "select client, indirect_object_identifier, auth_value, \
datetime(last_modified,'unixepoch','localtime') from access \
where service='kTCCServiceAppleEvents';"
```

`auth_value` 2 is allowed, 0 is denied. If it reads 2 and the app still complains, the
app is holding a cached denial and restarting it is the fix.

## Icon

`make_icon.swift` draws `AppIcon.icns`; `./make_icon.sh` regenerates it, and `build.sh`
does that automatically if the file is missing.

The artwork is drawn edge to edge deliberately. macOS 26 masks a legacy `.icns` to its own
rounded container, so artwork that draws its own rounded plate ends up as a plate nested
inside a plate. Bleeding past the canvas lets the system shape be the icon's shape.

## Build

```sh
./build.sh            # builds build/Preview Closer.app as a test build
./build.sh --release  # builds the real app
./build.sh --install  # builds the real app, installs it to /Applications and launches it
SIGN_ID="Developer ID Application: …" ./build.sh --install
```

A test build is named Preview Closer Dev and has its own bundle ID, so it never mixes its
menubar setting or Automation permission with an installed copy. macOS asks for its
Automation permission separately.

Without `SIGN_ID`, the first code signing identity in your keychain is used, falling back
to ad-hoc signing if you have none. Signing with a stable identity is what lets the
Automation permission survive a rebuild; sign with a different one, or ad-hoc, and macOS
will ask again on the next build.

Requires a Swift toolchain and macOS 13 or later.
