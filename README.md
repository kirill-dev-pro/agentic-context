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
- **Transcribes on the Mac,** with the speech model you choose, on Core ML: OpenAI's
  Whisper (WhisperKit) large-v3 turbo, large-v3 or small, 99 languages; or NVIDIA's
  Parakeet (FluidAudio): TDT v3 or Ultra, 25 European languages, or TDT v2, English only.
  Transcription Model in the menu; a model not on disk is downloaded when it is chosen.
  Without a choice, Whisper's turbo, or the Whisper model MacWhisper has downloaded.
  Because the sides are apart, the transcript says who spoke: "Me" and "Others".
- **Says what the call was about.** A language model (Claude Haiku through OpenRouter,
  or one on this Mac: oMLX, LM Studio, Ollama, Apple Intelligence) reads the transcript and writes a title ("S-Pankki core services mockups", not "Call in Slack"), a
  summary of two to four sentences and a few tags, in the call's language.
- **Files it into a project.** A project is a folder; the model also says which one the
  call belongs to and how sure it is. Sure, the call is moved there and a notification
  says where, with buttons to move it. Not sure, a notification asks: one of the projects it
  thought of, a new project under the name it proposes or one you type, Choose… (a window
  with every project), or Don't File. The same choices are in the menu under Needs a Project.
- **Stays out of the way.** No timers while idle (0% CPU); the speech model is loaded for
  a transcription and freed after it.

## Download

[Agentic-Context-macOS.dmg](https://github.com/kirill-dev-pro/agentic-context/releases/latest/download/Agentic-Context-macOS.dmg)
in the latest release is the app for macOS 15 or later on Apple Silicon, signed with a
Developer ID and notarized: open it, drag Agentic Context into Applications and start it.
The first start is a window with six steps: what the app does, the permissions (macOS asks
when you click Allow…), the speech model to download, where titles and summaries are made,
the browser extension, and starting with the Mac. Any step can wait: the last one lists what
is missing, and Settings has all of it (Step by Step… there opens the steps again). The
extension (below) comes inside the app: Install… copies
it to `~/Library/Application Support/Agentic Context/Extension` and opens the browser's
extensions page; `Agentic-Context-Extension.zip` next to the disk image is the same folder.

From 0.1.2 on, the app updates itself from these releases. A few times a day it asks GitHub
for the latest one; a newer disk image is downloaded in the background and checked before
anything is offered: the file is the one GitHub lists (its sha256), and the app in it is
this app, in the version the release names, signed with the same team's Developer ID and
notarized. Then the menu has Restart to Update (and a notification its Restart Now): the app
is replaced where it is, so the permissions macOS gave it stay, and starts again. Never
during a call or while one is being transcribed or summarized: a click then waits for it. A
copy that cannot replace itself (run from the disk image, or from a folder it may not write
to) offers the release's page instead. Check for Updates… is in the menu; Settings shows the
version and can turn the checks off. After an update, the extension's copy in Application
Support is brought up to date too; the browser reads it when it starts.

`./release.sh` makes both, in `build/release/`, signed with the first Developer ID
Application certificate in the keychain; with `NOTARY_PROFILE=<profile>` (made once with
`xcrun notarytool store-credentials`) it also notarizes the app and the disk image and
staples them. The file names carry no version, so `releases/latest/download/<name>` always
points at the newest; the app finds its update by the disk image's name too, so it stays
`Agentic-Context-macOS.dmg`.

## Build and run

Needs macOS 15 or later on Apple Silicon and Xcode's command line tools. The speech model
is chosen in the menu and downloaded then (0.5 to 3 GB), or a Whisper model MacWhisper has
already downloaded is used.

A model can also be downloaded by hand, for one the list does not have or a Mac where the
download in the app does not work: Choose Model Folder… (the menu's Transcription Model, or
Settings) takes a WhisperKit model's folder, or a folder with one inside, and uses it where
it is (`modelFolder`). How to Get a Model by Hand… links the recommended one, Whisper
large-v3 turbo, on Hugging Face, and copies the command that downloads its whole folder:

```sh
hf download argmaxinc/whisperkit-coreml --include 'openai_whisper-large-v3-v20240930/*' --local-dir ~/Downloads/whisperkit
```

(`hf` comes with `brew install huggingface-cli`.) Its tokenizer, a few MB, comes from Hugging
Face on the first call unless `tokenizer.json` is in the folder too.

```sh
./build.sh        # build/Agentic Context.app, signed with your Apple Development certificate
./build.sh run    # the same, then restart the app from build/
```

Titles, summaries and projects need a language model: OpenRouter with an API key
(openrouter.ai/settings/keys, kept in the Keychain), a local server (oMLX, LM Studio,
Ollama), or Apple's on-device model. All of it is set in **Settings…** (⌘,): a checklist
with a green mark for every part that is ready for a call (microphone, system audio,
notifications, the speech model, the summaries, the browser extension, automatic
recording, launch at login) and a button for what is not, then the choices: recording,
the speech model and its language, the summaries' model, key and language. Calls that
could not be summarized are summarized again when the model changes.

In the first start's Permissions step macOS asks for three permissions: **Microphone**, **System Audio
Recording** (Privacy & Security > Screen & System Audio Recording) and **Notifications**.
The first two are tied to the app's signature, which is why `build.sh` signs with a
certificate and not ad hoc. The notifications are alerts (they stay until answered);
System Settings > Notifications > Agentic Context makes them banners.

The menu: the state (waiting, recording with a clock, transcribing, summarizing),
Start/Stop Recording by hand, the calls waiting for a project (each with its choices), the
recent calls with their titles (a click opens the transcript; the folder button at the
end of the row, or a click with Option, opens the call's folder; the summary is the
tooltip), the Calls and Projects folders, Record Calls Automatically, Ignored Apps,
Transcription Model (the one in use is checked; one not on disk says it will be downloaded,
and while it is the status line says how far along), Settings… (⌘,), Launch at Login.

## Where things are

`~/Library/Application Support/Agentic Context/`

| | |
| --- | --- |
| `Calls/<date time app>/` | a call not filed in a project; once the model has read it, `<date time title>` |
| `Projects/<project>/<date time title>/` | a call filed in a project: the same files |
| `Projects/<project>/about.md` | optional: what the project is, in your words; the model reads it when it files a call |
| `Models/` | speech models downloaded from the menu: Whisper's in `models/argmaxinc/whisperkit-coreml/`, Parakeet's in a folder each |
| `…/meta.json` | the app, the times (`clock`: the first sample, to the millisecond), the state (`recording`, `recorded`, `transcribing`, `transcribed`, `failed`), each track's peak level; `meeting` and `participants` when the browser extension saw the call; then the model's `title`, `summary`, `tags`, `filing` (below), `project`, `suggestions`, `newProject`, `confidence` |
| `Calls/…/audio.m4a` | AAC, stereo: left is the microphone, right is the system's audio |
| `Calls/…/transcript.md` | the conversation in turns, for reading |
| `Calls/…/transcript.json` | the same as segments: `speaker` (`me` or `others`), `name` (who of the others, when known), `start`, `end`, `text`; `shots` (`at`, `file`, `presenter`) |
| `Calls/…/shots/` | a shared screen, one picture each time it changed, named by when in the call (`12-03.jpg`); transcript.md shows them where they were shown |
| `Browser/<date time> <service> <code>/` | what the browser extension saw in a call in Meet, Telemost or Teams: `events.jsonl`, `shots/*.jpg` (below) |
| `settings.json` | see below |
| `app.log` | every decision: who took the microphone, what was recorded or thrown away and why |

### settings.json

| Key | Default | |
| --- | --- | --- |
| `autoRecord` | `true` | start and stop by itself |
| `ignoredApps` | dictation tools, voice assistants, recorders | bundle identifiers whose use of the microphone is not a call; edited from the menu |
| `language` | `"auto"` | `auto` detects one language per call; or a Whisper code (`ru`, `en`) |
| `transcriptionModel` | none | the speech model, set from the menu: `whisper-large-v3-turbo`, `whisper-large-v3`, `whisper-small`, `parakeet-v3`, `parakeet-ultra`, `parakeet-v2`; none: Whisper's turbo, or the Whisper model MacWhisper has |
| `modelFolder` | none | a WhisperKit model folder, which wins over `transcriptionModel`; set by Choose Model Folder… |
| `minimumCallSeconds` | `15` | shorter automatic recordings are thrown away |
| `keepRawTracks` | `false` | keep `mic.caf` and `system.caf` beside `audio.m4a` |
| `setupDone` | `false` | the first start's steps were gone through, or closed; `false` opens them at the next launch |
| `checkForUpdates` | `true` | look for new versions on GitHub by itself (Settings › Updates) |
| `summarize` | `true` | title, summarize and file each call after its transcript |
| `projectsFolder` | none | the projects' folder; without it `Projects/` here |
| `summaryProvider` | `"openrouter"` | where the language model runs: `openrouter`, `local` (a server that speaks OpenAI's API) or `apple` (Apple's on-device model) |
| `model` | `"anthropic/claude-haiku-5.5"` | the model on OpenRouter (any id from openrouter.ai/models that takes structured outputs) |
| `localServer` | `""` | the local server's address (`127.0.0.1:8000`); `""`: the first that answers of oMLX (`127.0.0.1:8000`), LM Studio (`localhost:1234`), Ollama (`localhost:11434`) |
| `localModel` | `""` | the local server's model; `""`: the biggest it offers (by the size in its name), speech and embedding models left out |
| `localContext` | `16384` | the tokens the local model is loaded with; a call longer than that is read in parts |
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

Each call is one request: the transcript, the projects, and a JSON schema for the answer.
Three places it can run (`summaryProvider`, chosen in Settings):

- **OpenRouter** (`openrouter`): `model`, Claude Haiku 5.5 by default, about a tenth of a
  cent for an hour of talk, some ten seconds an answer. Two things are asked of OpenRouter's
  routing: `data_collection: "deny"` (only providers that do not keep or train on what
  they are sent) and `require_parameters` (only providers that take the schema; when none
  does, the answer is asked for as plain JSON). The key is read from the Keychain, or from
  `OPENROUTER_API_KEY` (for the command line).
- **A local server** (`local`): anything that speaks OpenAI's chat completions, found by
  itself (oMLX, LM Studio, Ollama) or at `localServer`. Its key, when it wants one, is set
  in Settings (Keychain); for oMLX on this Mac, its own key from `~/.omlx/settings.json`
  is used, and only sent back to it. Nothing leaves the Mac. A 50-minute call took 36 s
  with Qwen4 35B-A3B in oMLX.
- **Apple Intelligence** (`apple`, macOS 26 and later): Apple's on-device model, free and
  private, answering in the schema (guided generation). Its context is a few thousand
  tokens and it does not speak every language (not Russian): a call in a language it does
  not speak is not summarized, and says why.

A call longer than the model reads at once (the local model's `localContext`, Apple's
context, a cloud model's four hours) is read in parts first: the model writes notes on
each part, then titles, summarizes and files the call from its notes. A server that says
the request is too long gets parts half as big.

### Meet, Telemost and Teams in the browser: who speaks, and the shared screen (trial)

`Extension/` is a browser extension for Chrome and the browsers built on it (Ardia, Arc,
Brave, Edge). In a call in Google Meet, Yandex Telemost or Microsoft Teams on the web it
finds who is in the call, who speaks when, and takes a screenshot of a shared screen
whenever the picture changes. Once the call is transcribed, `BrowserContext` names the
others' segments and puts the screenshots into the call (below).

It does not read the services' pages, whose class names change with every release. It
reads what the service itself receives. `core.js` does what every service shares: it finds
the peer connections, their data channels, sockets and video tracks, hears who speaks by
audio stream (the RTP CSRC each packet names), times the turns, grabs a shared screen's
video every two seconds (at its full size), checks itself and reports. A script per
service (`meet.js`, `telemost.js`, `teams.js`) knows its messages:

- **Google Meet**: participants in its `SyncMeetingSpaceCollections` answer and its
  `collections` data channel (protobuf, read by field number; gzipped inside a wrapper),
  which also say whose voice is which audio stream. A participant's status is 2 in the
  green room and 1 in the call. Meet decodes its audio itself, in a worker and an
  AudioWorklet (NetEq in WebAssembly), and the worklet tells the page ten times a second
  which sources each of its three slots plays, with their level: the extension listens. A
  call of two often goes peer to peer, past the server: then there is no CSRC, and the
  voice is the packets' own source (`getSynchronizationSources()`), the one other person.
  A shared screen is a participant whose parent is the presenter.
- **Yandex Telemost**: the call runs in a frame of its own (`/private-join/<id>`) that
  talks to its media server over a WebSocket in JSON: this device's `hello` (its id and
  name), `updateDescription` / `upsertDescription` / `removeDescription` (the others), and
  `slotsConfig`, the tiles, each naming its participant with `vad`, the server's voice
  activity, and a shared screen's tile (`participantScreenSharingByMid`) with the receiver
  whose video it is. The server's flag starts about 0.2-3 s late and stays on through
  pauses, so the voice is timed by its audio stream, as in Meet; Telemost does not say
  whose stream is whose, so the extension learns it: a stream heard while only one
  participant is flagged, for two seconds, is theirs (an `output` event with `via:
  learned` names it, and so the stream's earlier turns too).
- **Microsoft Teams** (after attendee-labs/attendee): the participants come over Teams'
  notification socket in `rosterUpdate` messages (base64 of gzipped JSON; zlib before),
  each a person with an endpoint per device and its streams; an audio stream's `sourceId`
  is the CSRC its voice arrives with, which WebRTC's `getContributingSources()` gives (Teams
  decodes its audio the usual way). Teams' own call object, when it is there, is read too:
  who this user is (`callerMri`), the meeting's code, and `participant.hasAudioSource()`
  for a voice the roster did not name. A shared screen is an endpoint sending
  `applicationsharing-video`; its video track is the stream Teams names
  `applicationsharingVideo-<n>` (the cameras are `mainVideo-<n>`).

Every hook calls through to the original and changes nothing the service gets. The
extension tests its readers on messages in each service's shape when a page opens, and
checks each source during the call; the toolbar badge and the popup say what works (●
names work, ◐ some, ! falls back to Others). A turn is timed by its audio packets' own
times, and the extension's clock ticks in a worker, so a call in a background tab (whose
timers the browser slows to once a second) is timed the same.

Tried on 2026-12-16 in all three, with a second tab as the other participant (the same
account joined again; its voice a `say` recording, its screen a canvas of slides): in Meet
and Teams every turn was found with its name, 0.1-0.35 s off the voice, the pauses between
sentences inside one turn; in Telemost too, once the stream was learned (during the first
seconds of a person's speech, their turns are the server's flag: named, but a second or
more off); one screenshot per slide, 0.1-3 s after it changed; the share's end and the
call's end recorded. Not tried yet: another person (another name), several people talking
at once, a long call.

To install: Install… in the app's Settings (it copies the extension out of the app and opens
the browser's extensions page), then Developer mode and Load unpacked, that folder; or the
`Extension` folder of this repository, or the folder in a release's
`Agentic-Context-Extension.zip`. In Ardia it can
be done from the shell too (and so can an update, which needs the uninstall first: Ardia's
own `extensions.reload` leaves it switched off):

```sh
ardia browse cdp Extensions.uninstall --target browser --params '{"id": "omkmombmgjcackpgngibbgpgbghjckim"}'
ardia browse cdp Extensions.loadUnpacked --target browser --params '{"path": "'"$PWD/Extension"'"}'
```

The app, started once, registers itself as the extension's native messaging host (in each
browser's `NativeMessagingHosts`); the extension's id is fixed by the key in its manifest.
Each call gets a folder in `Browser/`:

| | |
| --- | --- |
| `events.jsonl` | one event a line, `t` in ms since 1970: `person` (`present: false` when they left), `output` (a participant's audio or video stream; `via: learned` or `resolved` when found during the call), `speech` (`person`, `name`, `stream`, `start`, `end`, `via`: `worklet`, `receiver` or `frames` by stream, `slots` by the service's flag), `share-start`, `shot`, `share-end`, `audio` (per stream and second: frames, bytes, level, to tune what counts as speech), `status` (the checks), `end` and `flush` (the call ended; a page that went away without saying so gets them from the extension's background, or none when the extension itself was reloaded), `sample` (messages not understood yet) |
| `shots/*.jpg` | the shared screen, named by the time it was taken |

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
   silence, and each side is silent about half of a call), gives them to the speech model
   in pieces of at most 28 seconds, and merges the two channels' segments by time. Three things make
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
     rises above that, and a microphone segment whose words are mostly the ones the others
     said at that moment is dropped. With headphones the microphone does not follow the
     system at all and nothing is left out: the same words on both sides are then a
     conversation ("…the URL" and "Yes, the URL.").
   Whisper writes words over sounds that are not speech ("Thank you." over a breath or a
   key): a segment whose loudest moment is 18 dB or more below its channel's speech is
   dropped. So are descriptions of sounds ("ТЕЛЕФОННЫЙ ЗВОНОК", "[music]"), lone letters,
   the credits it invents for silence, and segments of a piece Whisper itself doubts (mean
   log probability under -1) unless they hold a second of speech: the doubt is the whole
   piece's, and one mumbled word would take 28 seconds of plain speech with it. A piece of
   plain speech Whisper gives no words for is read once more. Parakeet, a transducer,
   seldom writes words that were not said; it gives a time for every word, and its words
   are made into sentences at their full stops and at pauses longer than 0.8 s. It does not
   say the language: one it finds itself as it goes, and the transcript's is read from the
   text (Apple's NaturalLanguage).
6. `Summarizer` gives the transcript, the projects (names, `about.md`, the titles of their
   recent calls) and the call's app and time to the language model, which answers with a
   title, a summary, tags, a project with how sure it is (0 to 1), other projects it could
   be, and a name for a new one. Its project must be one that exists; at `fileConfidence`
   or more the call's folder moves there, else the app asks (`Notifier`). The folder is
   renamed to the date and the title, and transcript.md gets the title, the project and
   the summary at the top.

Between 5 and 6, when the browser extension saw the call (a session in `Browser/` that
overlaps the recording), `BrowserContext` reads it: an "others" segment takes the name of
the person whose turns cover most of it (a quarter of it at least, or three quarters of
a second of a longer one, since Whisper gives a short "Here we go." four seconds; and most
of what any turn covers; a turn timed only by the service's voice flag counts less), the screenshots
are copied into the call's `shots/` at their times, and meta.json gets `meeting` and
`participants` (the most heard first), which the language model reads too. The turns are
put on the recording's clock (`clock` in meta.json; older calls have whole seconds, so a
constant shift of up to 1.5 s that lines them up best with the voices is looked for). Two
sessions at once (the call open in two tabs) give the one that fits the voices best. When
the others spoke for a quarter of a minute or more and the turns cover less than 30% of
it, the clock or the extension went wrong, and the transcript keeps "Others".

## Checking it without a call

The binary inside the bundle takes a few arguments. `AGENTIC_CONTEXT_HOME=<folder>` moves
everything the app keeps, so tests never touch the real calls; pass it with `open --env`.

| | |
| --- | --- |
| `--list` | every audio process, who reads the microphone, the app each resolves to |
| `--transcribe DIR [--model ID]` | transcribe a call's folder again (`audio.m4a`, or the two `.caf` tracks), with the settings' model or `ID` (one of `transcriptionModel`'s); `AGENTIC_CONTEXT_DEBUG=1` logs every segment with the model's scores |
| `--summarize DIR…` | have the model read transcribed calls (again, or older ones): it prints each call's folder and meta.json; a call it is sure of is filed, the others wait in the running app's menu |
| `--file DIR [NAME]` | file a call into project NAME (made if there is none); without NAME, out of the projects |
| `--context DIR…` | read the browser extension's sessions (`Browser/`) into transcribed calls again: names, screenshots, participants; transcript.md is written anew |
| `--openrouter-key` | read the OpenRouter API key from stdin into the Keychain (`… --openrouter-key < key.txt`) |
| `--self-test N` | record N seconds by hand, transcribe, quit |
| `--hold-mic N` | read the microphone for N seconds: a second copy of the app standing in for a calling app |
| `--tap-test` | read the system audio tap for three seconds in each of its two modes |
| `--menu` | print the menu as text |
| `--setup-snapshot FOLDER [--dark]` | the first start's steps as PNGs, without showing a window |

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
- **"Others" is one voice** outside the browser. In Meet, Telemost and Teams in a
  browser with the extension the transcript names who spoke; in a calling app (Telegram,
  Slack, Zoom) and where the extension heard nobody, "Others" is everyone else on the call.
- **Everything playing is recorded,** not only the call: music or a video during a call
  ends up in the system track.
- **Browsers.** A site that takes the microphone for something other than a call (voice
  input) is recorded like a call.
- **One language per call.**
- **The model is a guess.** A title can miss the point of a long call, and a project is
  filed by its name, its `about.md` and its calls' titles: a project with nothing in it yet
  is filed by its name alone. Notifications say what was filed where, with a way to move it.
- **The transcript leaves the Mac** for the summary through OpenRouter, to the model's
  provider; with the browser extension, the participants' names in it too (the
  screenshots stay on the Mac). A local server or Apple Intelligence keeps it all on the
  Mac; so does `summarize: false` (no titles, summaries or projects then).
- **The last six seconds** of an automatic recording are the wait for the microphone to
  stay free.
- **FaceTime and iPhone calls** go through a system service; their detection is written
  but was not tried on a real call.
- **Consent.** Nobody in the call sees that it is recorded. Telling them is up to you, and
  in some places the law requires it.
