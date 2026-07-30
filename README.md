# quill

A minimal, fully local macOS meeting recorder + transcriber. One menu-bar
click records your mic and all system audio as two separate tracks; when you
stop, quill transcribes both on-device and writes a speaker-tagged transcript.
Nothing ever leaves the machine.

Named for the feather. Sibling of [parrot](https://github.com/digimata/parrot), same skeleton: single
Swift binary, menu-bar tray, no app bundle.

## Install

```sh
cd quill
swift build -c release
sudo cp .build/release/quill /usr/local/bin/quill
quill install --launch-at-login   # optional — runs in the background on login
```

**Requires:** macOS 15+ (Core Audio process taps for system audio — no
virtual device, no kernel extension). Apple Silicon recommended for
transcription speed.

## How to use

1. **Run it** (`quill` in a terminal, or the LaunchAgent).
2. **Click the feather in the menu bar → Start recording.** First use prompts
   for microphone and System Audio Recording permissions. While recording, the
   icon turns red with a running elapsed counter, and macOS shows the purple
   recording indicator.
3. **Click → Stop recording** when the meeting ends. Transcription starts
   automatically (the menu shows progress); a notification fires when the
   transcript is ready.

Each session lands in `~/Recordings/<yyyy.MM.dd-HHmm>/`:

| File | Contents |
|---|---|
| `mic.caf` | your side (default input device, AAC) |
| `system.caf` | everything the Mac played — the other side of the call (AAC) |
| `screen.mp4` | the screen, HEVC (see [Screen recording](#screen-recording)) |
| `meta.json` | start/end timestamps, duration, per-track start offsets |
| `transcript.json` | canonical transcript — engine provenance + timed, speaker-tagged segments |
| `transcript.md` | the same transcript rendered for reading |
| `summary.md` | summary, decisions, action items (see [Summaries](#summaries)) |
| `transcribe.log` | transcription progress/errors for this session |

When a session finishes, its notes open on screen automatically, and the last
few meetings are listed in the menu so you never have to go looking in Finder.
Set `open_when_ready: false` to keep the notes on disk and quiet.

## Rebuilding

Use `scripts/rebuild.sh`, not a bare `swift build`.

Swift ad-hoc signs the binary it produces, and macOS pins a permission grant to
an ad-hoc binary's exact bytes (`designated => cdhash H"…"`). Every rebuild is
therefore a different program as far as TCC is concerned, the Screen Recording
grant is discarded, and you are asked for permission again — every time,
forever. Swift doesn't even build byte-identically from unchanged source, so
this bites without any code change at all.

The script re-signs with a stable self-signed certificate, which changes the
requirement to `identifier "com.digimata.quill" and certificate leaf = H"…"` —
the same string across every build. Grant the permission once and it sticks.
The certificate is untrusted, and that's fine: nothing here needs it trusted,
only unchanging.

```sh
./scripts/rebuild.sh     # build → sign → restart the daemon
quill doctor             # is screen recording actually granted?
quill grant-screen       # ask for it, or explain why it can't be asked
```

**Don't `sudo cp` the binary into `/usr/local/bin` while it's running** — that
rewrites pages under a live process and leaves a signature that doesn't match
its own contents, and macOS then SIGKILLs it at launch (`Invalid Page`). Point
the LaunchAgent at the build product instead.

## Screen recording

The screen is captured as a third track via ScreenCaptureKit, alongside the two
audio tracks. Meeting screens are nearly static, so it records at ~5fps and half
resolution and lets HEVC do the rest — about **300 MB/hour**, with slide text
still legible, instead of the ~2 GB/hour a naive full-rate Retina capture costs.

The writer is fragmented, so an interrupted session still leaves a playable
file — the same crash-safety property CAF gives the audio. Screen capture is
best-effort: if it fails, the meeting keeps recording audio, because a meeting
with no video is still usable and one with no audio isn't.

## Summaries

After transcription, the transcript is sent to the Claude API and written back
as `summary.md` — a short summary, the decisions that were actually settled,
action items with owners, and anything left open.

**This is the only part of quill that leaves the machine.** It is strictly
opt-in: with no API key configured, nothing is sent anywhere and a session ends
up exactly as it would without this feature. Recording and transcription stay
fully local either way. Failures never fail a session — the transcript is the
part you can't reconstruct, so a network error is logged and the session stands
on its transcript alone.

The key is read from `ANTHROPIC_API_KEY`, then the Keychain, then the config
file. Prefer the Keychain: quill usually runs as a LaunchAgent, which inherits
none of your shell's environment, so an exported variable that works in
Terminal is invisible to the daemon.

```sh
security add-generic-password -a "$USER" -s quill-anthropic -w
```

Two tracks on purpose: speech models do better on clean single-source audio,
and mic-vs-system is free two-party diarization — `me` vs `them` with no
speaker-identification model. CAF on purpose: unlike m4a, it needs no
finalization pass — if the process dies mid-meeting, everything already
written is still readable.

## Transcription

Built in, on-device, automatic. The default engine is **Parakeet TDT 0.6B v2**
(English) via [FluidAudio](https://github.com/FluidInference/FluidAudio)'s
Core ML port — roughly 20 seconds per hour of audio on Apple Silicon. Models
(~600 MB) download once on first transcription; `quill doctor` tells you
whether they're already cached so you're never downloading after an important
meeting.

Each track is transcribed separately, shifted by its start offset so both
share one clock, and merged by timestamp. Jobs run in a serial queue — you can
start a new recording while the last one transcribes. Unfinished jobs resume
on next launch (the filesystem is the queue: a session with `meta.json` but no
`transcript.json` is pending). Failures append to the session's
`transcribe.log` and never block later jobs.

The engine sits behind a small protocol; a Whisper engine (WhisperKit
large-v3-turbo) is planned as the fallback / re-transcription option.

## Config

Optional, at `~/.config/quill/config.json`:

```json
{
  "recordings_dir": "~/Recordings",
  "transcription": { "enabled": true, "engine": "parakeet" },
  "screen": { "enabled": true, "fps": 5, "height": 832, "bitrate": 800000 },
  "summary": { "enabled": true, "model": "claude-opus-5" },
  "open_when_ready": true,
  "on_stop": "my-hook"
}
```

- `recordings_dir` — where sessions land. Resolution order: `--out` flag >
  config > `~/Recordings`.
- `transcription.enabled` — set `false` to just record.
- `screen` — the video track. `enabled: false` records audio only; `fps`,
  `height`, and `bitrate` trade file size against fidelity.
- `summary` — the Claude pass. `enabled: false` skips it; so does having no API
  key, which is the default state.
- `open_when_ready` — set `false` to stop finished notes opening on screen.
- `mic_voice_processing` — Apple's echo cancellation on the mic (default off).
  Set `true` when recording meetings through the speakers, so playback doesn't
  bleed into the mic track and get transcribed twice as "me". The trade: while
  the voice unit is live, macOS ducks other playback slightly (`.min` ducking
  is configured, but it can't be zeroed). On headphones there's no echo to
  cancel, so raw capture is the better default.
- `on_stop` — shell command spawned with the session directory as its
  argument, **after the transcript is written** (or right after recording if
  transcription is disabled). Wire it to whatever comes next: summarization,
  filing, indexing.

## CLI

```sh
quill                        # run the menu-bar daemon (^C to quit)
quill run --out <dir>        # custom recordings root (default ~/Recordings)
quill start                  # tell the running daemon to start recording
quill stop                   # ...and to stop
quill status                 # is it recording? (JSON)
quill record --seconds 30    # headless one-shot capture, no menu bar
quill summarize <session>    # re-run the summary over a transcribed session
quill doctor                 # check permissions, recordings folder, models
quill install --launch-at-login
quill install --uninstall
```

`start` / `stop` / `status` exist so something other than a human clicking the
feather can drive a recording — a voice assistant, a calendar trigger, a
script. They signal the running daemon (which publishes its state to
`~/.config/quill/state.json`) rather than opening a port, and they're
idempotent: asking to start while already recording does nothing, so a caller
that can't see the menu bar can't stop a meeting by asking to start one. Every
start records what triggered it — `menu` or `signal` — in the log.

## Stack

- **Swift** — single SPM executable target
- **Core Audio process tap** (`AudioHardwareCreateProcessTap`, macOS 14.2+) —
  system audio capture via a private aggregate device
- **AVAudioEngine** — mic capture
- **AVAudioFile** — streaming AAC encode into CAF
- **FluidAudio / Parakeet** — on-device Core ML transcription
- **NSStatusItem** — the whole UI

## Gotchas

- A global tap records *everything* the Mac plays — notification dings,
  music, all of it. Don't play Spotify during meetings (or ask for a
  per-process picker if it bothers you).
- If recordings come out silent, check System Settings → Privacy & Security →
  Screen & System Audio Recording.
- Parakeet v2 is English-only. Other languages will come with the Whisper
  engine.
- The binary embeds its Info.plist (`__TEXT,__info_plist`) so TCC can
  attribute permissions to quill itself when running as a LaunchAgent.
