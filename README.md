# Agentic Context

A menu bar app for macOS that records every call on this Mac, transcribes it with a
local Whisper model, gives it a title and a summary with a language model (through
OpenRouter), and files it into one of your projects (or asks which one). The audio and the
transcription stay on the Mac; only the transcript's text goes to OpenRouter.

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
- **Says what the call was about.** A language model (Claude Haiku through OpenRouter)
  reads the transcript and writes a title ("S-Pankki core services mockups", not "Call in Slack"), a
  summary of two to four sentences and a few tags, in the call's language.
- **Files it into a project.** A project is a folder; the model also says which one the
  call belongs to and how sure it is. Sure, the call is moved there and a notification
  says where, with buttons to move it. Not sure, a notification asks: one of the projects it
  thought of, a new project under the name it proposes or one you type, Choose… (a window
  with every project), or Don't File. The same choices are in the menu under Needs a Project.
- **Stays out of the way.** No timers while idle (0% CPU); Whisper is loaded for a
  transcription and freed after it.

## Build and run

Needs macOS 15 or later on Apple Silicon, Xcode's command line tools, and a WhisperKit
model on disk (see below).

```sh
./build.sh        # build/Agentic Context.app, signed with your Apple Development certificate
./build.sh run    # the same, then restart the app from build/
```

Titles, summaries and projects need an OpenRouter API key (openrouter.ai/settings/keys):
the menu's Set OpenRouter API Key… keeps it in the Keychain. Without one, calls are
recorded and transcribed, and summarized once a key is set.

On the first launch macOS asks for three permissions: **Microphone**, **System Audio
Recording** (Privacy & Security > Screen & System Audio Recording) and **Notifications**.
The first two are tied to the app's signature, which is why `build.sh` signs with a
certificate and not ad hoc. The notifications are alerts (they stay until answered);
System Settings > Notifications > Agentic Context makes them banners.

The menu: the state (waiting, recording with a clock, transcribing, summarizing),
Start/Stop Recording by hand, the calls waiting for a project (each with its choices), the
recent calls with their titles (a click opens the transcript, with Option the folder; the
summary is the tooltip), the Calls and Projects folders, Record Calls Automatically,
Ignored Apps, Launch at Login.

## Where things are

`~/Library/Application Support/Agentic Context/`

| | |
| --- | --- |
| `Calls/<date time app>/` | a call not filed in a project; once the model has read it, `<date time title>` |
| `Projects/<project>/<date time title>/` | a call filed in a project: the same files |
| `Projects/<project>/about.md` | optional: what the project is, in your words; the model reads it when it files a call |
| `…/meta.json` | the app, the times, the state (`recording`, `recorded`, `transcribing`, `transcribed`, `failed`), each track's peak level; then the model's `title`, `summary`, `tags`, `filing` (below), `project`, `suggestions`, `newProject`, `confidence` |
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
| `summarize` | `true` | title, summarize and file each call after its transcript |
| `projectsFolder` | none | the projects' folder; without it `Projects/` here |
| `model` | `"anthropic/claude-haiku-5.5"` | the model on OpenRouter (any id from openrouter.ai/models that takes structured outputs) |
| `summaryLanguage` | `"auto"` | the language of titles and summaries: the call's own, or a code (`ru`) |
| `fileConfidence` | `0.8` | how sure (0 to 1) the model must be of a project to file a call without asking |

The app reads the file at launch.

### Projects

A project is a folder in `Projects/`, nothing more: make one in the Finder and the model
offers it; move a call's folder from one to another by hand and the app takes it as filed
there. To file a call the model sees every project's name, its `about.md` and the titles
of the last calls in it, so it files better as the projects fill up. `filing` in meta.json:

| | |
| --- | --- |
| `pending` | transcribed, the model is to read it |
| `asking` | the model was not sure: waiting for you (notification, menu) |
| `auto` | filed by the model |
| `chosen` | filed by you |
| `skipped` | in no project: you said so, or the call had under 30 words (nobody is asked) |
| `failed` | the model could not be reached (`summaryError` says why); tried again at the next launch, and when a key is set |

Calls from before the model (no `filing`) are left as they are; `--summarize` reads them.

### The language model

OpenRouter's chat completions API, with `model` (Claude Haiku 5.5 by default: about a
tenth of a cent for an hour of talk, some ten seconds an answer). Each call is one request:
the transcript, the projects, and a JSON schema for the answer. Two things are asked of
OpenRouter's routing: `data_collection: "deny"` (only providers that do not keep or train
on what they are sent) and `require_parameters` (only providers that take the schema; when
none does, the answer is asked for as plain JSON). The key is read from the Keychain, or
from `OPENROUTER_API_KEY` (for the command line).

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
6. `Summarizer` gives the transcript, the projects (names, `about.md`, the titles of their
   recent calls) and the call's app and time to the language model, which answers with a
   title, a summary, tags, a project with how sure it is (0 to 1), other projects it could
   be, and a name for a new one. Its project must be one that exists; at `fileConfidence`
   or more the call's folder moves there, else the app asks (`Notifier`). The folder is
   renamed to the date and the title, and transcript.md gets the title, the project and
   the summary at the top.

## Checking it without a call

The binary inside the bundle takes a few arguments. `AGENTIC_CONTEXT_HOME=<folder>` moves
everything the app keeps, so tests never touch the real calls; pass it with `open --env`.

| | |
| --- | --- |
| `--list` | every audio process, who reads the microphone, the app each resolves to |
| `--transcribe DIR` | transcribe a call's folder again (`audio.m4a`, or the two `.caf` tracks); `AGENTIC_CONTEXT_DEBUG=1` logs every segment with Whisper's scores |
| `--summarize DIR…` | have the model read transcribed calls (again, or older ones): it prints each call's folder and meta.json; a call it is sure of is filed, the others wait in the running app's menu |
| `--file DIR [NAME]` | file a call into project NAME (made if there is none); without NAME, out of the projects |
| `--openrouter-key` | read the OpenRouter API key from stdin into the Keychain (`… --openrouter-key < key.txt`) |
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
- **The model is a guess.** A title can miss the point of a long call, and a project is
  filed by its name, its `about.md` and its calls' titles: a project with nothing in it yet
  is filed by its name alone. Notifications say what was filed where, with a way to move it.
- **The transcript leaves the Mac** for the summary: OpenRouter, then the model's
  provider. `summarize: false` keeps everything on the Mac (no titles, summaries or
  projects then).
- **The last six seconds** of an automatic recording are the wait for the microphone to
  stay free.
- **FaceTime and iPhone calls** go through a system service; their detection is written
  but was not tried on a real call.
- **Consent.** Nobody in the call sees that it is recorded. Telling them is up to you, and
  in some places the law requires it.
