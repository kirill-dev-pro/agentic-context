# Agentic Context

A menu bar app for macOS that records every call on this Mac and transcribes it with a
local Whisper model. Nothing leaves the computer.

It is the first piece of a local context collector: calls now; chats and an interface for
agents later.

## What it does

- **Finds calls by itself.** A call is an app reading the microphone. Core Audio reports
  which process starts and stops its input, so the app does not poll and does not need to
  know Zoom from Telegram: a recording starts a second after an app takes the microphone
  and ends six seconds after the microphone is free. A recording shorter than 15 seconds
  is thrown away.
- **Records both sides, apart.** The microphone (the device the calling app reads) is one
  track, everything the Mac plays is the other, taken with a Core Audio process tap: no
  virtual audio driver, no bot in the call. They are kept as the left and the right channel
  of one file.
- **Transcribes on the Mac.** WhisperKit (Whisper on Core ML) with a model already on
  disk. Because the sides are apart, the transcript says who spoke: "Me" and "Others".
- **Stays out of the way.** No timers while idle (0% CPU); the model is loaded for a
  transcription and freed after it.

## Build and run

Needs macOS 15 or later on Apple Silicon, Xcode's command line tools, and a WhisperKit
model on disk (see below).

```sh
./build.sh        # build/Agentic Context.app, signed with your Apple Development certificate
./build.sh run    # the same, then restart the app from build/
```

On the first launch macOS asks for two permissions: **Microphone** and **System Audio
Recording** (Privacy & Security > Screen & System Audio Recording). They are tied to the
app's signature, which is why `build.sh` signs with a certificate and not ad hoc.

The menu: the state (waiting, recording with a clock, transcribing), Start/Stop Recording
by hand, the recent calls (a click opens the transcript, with Option the folder), Record
Calls Automatically, Ignored Apps, Launch at Login.

## Where things are

`~/Library/Application Support/Agentic Context/`

| | |
| --- | --- |
| `Calls/<date time app>/meta.json` | the app, the times, the state (`recording`, `recorded`, `transcribing`, `transcribed`, `failed`), each track's peak level |
| `Calls/…/audio.m4a` | AAC, stereo: left is the microphone, right is the system's audio |
| `Calls/…/transcript.md` | the conversation in turns, for reading |
| `Calls/…/transcript.json` | the same as segments: `speaker` (`me` or `others`), `start`, `end`, `text` |
| `settings.json` | see below |
| `app.log` | every decision: who took the microphone, what was recorded or thrown away and why |

### settings.json

| Key | Default | |
| --- | --- | --- |
| `autoRecord` | `true` | start and stop by itself |
| `ignoredApps` | dictation tools, voice assistants, recorders | bundle identifiers whose use of the microphone is not a call; edited from the menu |
| `language` | `"auto"` | `auto` detects one language per call; or a Whisper code (`ru`, `en`) |
| `modelFolder` | none | a WhisperKit model folder; without it the first of: `Models/` here, MacWhisper's models |
| `minimumCallSeconds` | `15` | shorter automatic recordings are thrown away |
| `keepRawTracks` | `false` | keep `mic.caf` and `system.caf` beside `audio.m4a` |

The app reads the file at launch.

Apple's own apps and services (Siri, Control Centre, dictation) are never recorded, except
FaceTime, Phone and Safari.

### The model

The app downloads nothing. It uses a WhisperKit model that is already on the disk; here
that is `openai_whisper-large-v3-v20240930` (large-v3-turbo), which MacWhisper keeps in
`~/Library/Application Support/MacWhisper/models/whisperkit`. To use another one, set
`modelFolder` to the folder that holds `AudioEncoder.mlmodelc`. Without a model calls are
still recorded, and transcribed at the next launch after one appears.

## How a call becomes a transcript

1. `CallDetector` listens to Core Audio's process objects (`kAudioProcessPropertyIsRunningInput`)
   and names the app behind a process: the browser for its helpers, Safari for WebKit's.
2. `Recording` starts a `SystemTap` (a mono tap of all processes, read through a private
   aggregate device) and a `DeviceReader` on the microphone the calling app uses, and gives
   each to a `TrackWriter`: mono, 48 kHz, into `system.caf` and `mic.caf`.
3. Every buffer is placed by its host time, counted from the recording's start. The tap's
   device runs only while something is playing, so the system track arrives in pieces; the
   writer fills the silence between them, and both tracks stay aligned.
4. `CallStore.mixdown` writes the two tracks into `audio.m4a` and removes them.
5. `Transcriber` finds the stretches of speech in each channel (Whisper invents text for
   silence, and each side is silent about half of a call), gives them to Whisper in pieces
   of at most 28 seconds, and merges the two channels' segments by time. Three things make
   a raw microphone track readable:
   - **Speech is looked for in the voice band** (300-3400 Hz), where quiet speech stands
     15-20 dB above a room's noise; over the whole spectrum it stands 5-8 dB above.
   - **A quiet track is amplified** (up to 30 dB) before Whisper. A raw microphone is often
     25 dB below a call's level: the input volume is low, and the calling app's own gain
     control is not in what is recorded.
   - **The loudspeakers' echo is left out.** Without headphones the microphone hears the
     other side from the speakers, often louder than the person at the Mac. What the Mac
     played is known exactly (the other channel): while it plays, the microphone's level
     follows it at a steady distance, and a microphone frame counts as speech only when it
     rises above that. With headphones the microphone does not follow the system at all
     and nothing is left out.
   Segments Whisper itself doubts (mean log probability under -1), descriptions of sounds
   ("ТЕЛЕФОННЫЙ ЗВОНОК", "[music]"), lone letters and the credits it invents for silence
   are dropped.

## Checking it without a call

The binary inside the bundle takes a few arguments. `AGENTIC_CONTEXT_HOME=<folder>` moves
everything the app keeps, so tests never touch the real calls; pass it with `open --env`.

| | |
| --- | --- |
| `--list` | every audio process, who reads the microphone, the app each resolves to |
| `--transcribe DIR` | transcribe a call's folder again (`audio.m4a`, or the two `.caf` tracks); `AGENTIC_CONTEXT_DEBUG=1` logs every segment with Whisper's scores |
| `--self-test N` | record N seconds by hand, transcribe, quit |
| `--hold-mic N` | read the microphone for N seconds: a second copy of the app standing in for a calling app |
| `--tap-test` | read the system audio tap for three seconds in each of its two modes |
| `--menu` | print the menu as text |

An end-to-end check of the automatic path:

```sh
APP="build/Agentic Context.app"
open -n "$APP" --env AGENTIC_CONTEXT_HOME=/tmp/ctx-test                        # the app
open -n "$APP" --env AGENTIC_CONTEXT_HOME=/tmp/ctx-test --args --hold-mic 30   # a "call"
afplay some-speech.aiff                                                        # the other side
tail -f /tmp/ctx-test/app.log
```

## Limits

- **Loudspeakers.** Without headphones the microphone hears the other side too. The
  transcript leaves those stretches of the microphone out, so what you say while the other
  side is talking is lost unless you are clearly louder than the speakers; said in turns,
  both sides are kept. The audio itself is not cleaned (no echo cancellation), and the
  microphone channel of `audio.m4a` stays as quiet as it was recorded. Headphones avoid
  all of this.
- **Calling yourself** from another tab or device on the same desk gives one side only:
  both channels carry the same voice, and the microphone's copy is the echo.
- **"Others" is one voice.** Who exactly spoke among the others is not known.
- **Everything playing is recorded,** not only the call: music or a video during a call
  ends up in the system track.
- **Browsers.** A site that takes the microphone for something other than a call (voice
  input) is recorded like a call.
- **One language per call.**
- **The last six seconds** of an automatic recording are the wait for the microphone to
  stay free.
- **FaceTime and iPhone calls** go through a system service; their detection is written
  but was not tried on a real call.
- **Consent.** Nobody in the call sees that it is recorded. Telling them is up to you, and
  in some places the law requires it.
