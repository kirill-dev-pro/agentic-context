// Agentic Context in a call in the browser: what every calling service has in common.
// A service's script (meet.js, telemost.js, teams.js) runs right after this one and calls
// start(adapter) with what only it knows: how its messages name the participants, which
// audio stream or which flag says who speaks, when this device is in the call, and where a
// shared screen's video is.
//
// This part watches the browser's side of the call, the same in every service:
// - the peer connections (found when the page first uses them; the constructor is not
//   replaced), their data channels, their video tracks;
// - who speaks by audio stream: the contributing sources (CSRC) of the packets, from
//   RTCRtpReceiver.getContributingSources() when the browser decodes the audio, from each
//   encoded frame's getMetadata() when the page reads it, or from what an AudioWorklet
//   that decodes the audio itself tells the page (Google Meet's way);
// - sockets and responses, handed to the service's script to read;
// - a shared screen's video, a frame of it every two seconds, kept when it changed.
// Every hook calls through to the original and returns what it returned: nothing the
// service gets changes. The service's page is never read (its class names change).
(() => {
  'use strict';
  const KEY = Symbol.for('agentic-context:core');
  if (window[KEY]) return;

  const VERSION = '0.3.0';
  const OUT = 'agentic-context:page';

  // Speech by audio stream: a stream speaks while it delivers at least VOICED_FRAMES frames
  // in VOICED_WINDOW ms that look like speech (frames come 50 a second), or while a reading
  // of its sources (10 a second) heard it less than 250 ms ago; a turn ends after QUIET ms
  // without. A frame or reading looks like speech when its audio level (when there is one)
  // is at least MIN_LEVEL, else when its Opus payload is at least MIN_BYTES.
  const VOICED_WINDOW = 200;
  const VOICED_FRAMES = 3;
  const QUIET = 700;
  const MIN_LEVEL = 0.01;
  const MIN_BYTES = 20;
  // A shared screen: looked at every SHARE_EVERY ms, kept when it changed by SHARE_CHANGE
  // (mean difference of a 32x18 grey thumbnail, 0...1), at most every SHARE_MIN ms.
  const SHARE_EVERY = 2000;
  const SHARE_CHANGE = 0.03;
  const SHARE_MIN = 5000;
  const SHARE_STALE = 60000;
  const SHOT_WIDTH = 1920;

  const send = (message) => {
    try {
      document.dispatchEvent(new CustomEvent(OUT, { detail: JSON.stringify(message) }));
    } catch {}
  };
  const epoch = (now) => Math.round(performance.timeOrigin + now);

  // ---------------------------------------------------------------- bytes

  async function inflate(bytes, format = 'deflate') {
    const stream = new Blob([bytes]).stream().pipeThrough(new DecompressionStream(format));
    return new Uint8Array(await new Response(stream).arrayBuffer());
  }
  async function deflate(bytes, format = 'deflate') {
    const stream = new Blob([bytes]).stream().pipeThrough(new CompressionStream(format));
    return new Uint8Array(await new Response(stream).arrayBuffer());
  }
  const isBase64 = (bytes) => {
    if (bytes.length < 4) return false;
    for (let i = 0; i < Math.min(bytes.length, 256); i++) {
      const c = bytes[i];
      if (!((c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c === 43 || c === 47 || c === 61 || c === 45 || c === 95 || c === 10 || c === 13)) return false;
    }
    return true;
  };
  const fromBase64 = (input) => {
    const text = (typeof input === 'string' ? input : new TextDecoder().decode(input)).replace(/\s+/g, '').replace(/-/g, '+').replace(/_/g, '/');
    const binary = atob(text);
    const out = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) out[i] = binary.charCodeAt(i);
    return out;
  };
  const toBase64 = (bytes) => {
    let binary = '';
    for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
    return btoa(binary);
  };
  const bytesOf = async (data) => data instanceof ArrayBuffer ? new Uint8Array(data)
    : ArrayBuffer.isView(data) ? new Uint8Array(data.buffer, data.byteOffset, data.byteLength)
    : data instanceof Blob ? new Uint8Array(await data.arrayBuffer())
    : typeof data === 'string' ? new TextEncoder().encode(data) : null;

  // ---------------------------------------------------------------- state

  let adapter = null;
  const people = new Map();      // person id -> { id, name, me, host, parent, present, ... }
  const outputs = new Map();     // `${person}/${media}` -> { person, media, streamId, mid, disabled }
  const byStream = new Map();    // audio streamId (CSRC) -> person id
  const connections = new Set();
  const everConnected = new WeakSet();
  const videoTracks = new Map(); // MediaStream id -> its video track
  const sources = new Map();     // CSRC (or SSRC) -> recent activity
  const flags = new Map();       // person id -> { on, since, off, via }: the service says who speaks
  const spoken = new Map();      // speaker -> the end of their last recorded turn
  const speaking = new Map();    // person id or "stream:N" -> { start, last, via, id }
  const talk = new Map();        // person id -> milliseconds spoken
  const shares = new Map();      // share's person id -> { presenter, thumb, saved, via, tried, since }
  const counters = {
    people: { path: 0, shape: 0 }, outputs: 0, connections: 0,
    encodedStreams: { audio: 0, video: 0 }, metaFrames: 0, metaWithCsrc: 0, classicPolls: 0, classicSources: 0,
    worklets: 0, workletMessages: 0, workletSources: 0, flags: 0, flagsOn: 0, otherSources: new Set(),
    speech: 0, speechNamed: 0, unresolved: new Set(), resolved: new Set(), shots: 0,
  };
  let metaKeys = null;
  let selfTest = { state: 'wait', detail: 'running' };
  let session = null;
  const pending = [];
  let lastSecond = 0;

  function emit(event) {
    event.t ??= Date.now();
    if (session) send({ kind: 'event', session, event });
    else {
      pending.push(event);
      if (pending.length > 400) pending.shift();
    }
  }

  const stamp = (date) => {
    const pad = (n) => String(n).padStart(2, '0');
    return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} ${pad(date.getHours())}-${pad(date.getMinutes())}-${pad(date.getSeconds())}`;
  };
  const present = () => [...people.values()].filter((person) => !person.parent && person.present !== false);
  const me = () => [...people.values()].find((person) => person.me);
  const inCall = () => [...connections].some((pc) => pc.connectionState === 'connected');

  /// The call starts when the service says this device is in it (before, in a green room,
  /// it may already be connected), or after a minute connected when the service's script
  /// cannot tell and found nobody (so the failure is on record). It ends when the service
  /// says this device left, or when no connection has been up for 10 s: leaving closes
  /// them, which fires no event.
  let connectedSince = 0, lastConnected = 0;
  function followCall() {
    if (!adapter) return;
    const now = Date.now();
    if (inCall()) {
      lastConnected = now;
      connectedSince ||= now;
    } else connectedSince = 0;
    let state = 'unknown';
    try { state = adapter.joined?.() || 'unknown'; } catch {}
    if (!session) {
      if (connectedSince && (state === 'joined' || (state === 'unknown' && !people.size && now - connectedSince > 60000))) startSession();
    } else if (now - lastConnected > 10000) endSession('no connection for 10 s');
    else if (state === 'left') endSession('left the call');
  }
  function startSession() {
    if (session) return;
    const date = new Date();
    let code = null;
    try { code = adapter.code?.() || null; } catch {}
    session = { id: `${stamp(date)} ${adapter.service} ${code || 'call'}`, service: adapter.service, code, started: date.getTime(), url: location.origin + location.pathname, probe: VERSION };
    send({ kind: 'event', session, event: { type: 'session', t: date.getTime(), url: session.url, userAgent: navigator.userAgent, selfTest } });
    for (const event of pending.splice(0)) send({ kind: 'event', session, event });
    for (const person of people.values()) emit({ type: 'person', ...person, source: 'known' });
    for (const output of outputs.values()) emit({ type: 'output', ...output });
  }
  function endSession(reason) {
    if (!session) return;
    for (const [key, speech] of speaking) endSpeech(key, speech);
    speaking.clear();
    for (const id of [...shares.keys()]) endShare(id);
    emit({ type: 'end', reason, status: checks() });
    send({ kind: 'event', session, event: { type: 'flush', t: Date.now() } });
    session = null;
  }

  // ---------------------------------------------------------------- what the service says

  /// A participant, or a shared screen (a participant whose parent is its presenter).
  /// `present: false` is someone who left or waits outside. `via`: 'path' when found where
  /// the service's messages keep them, 'shape' when found by looking for their shape.
  function person(update, source, via = 'path') {
    counters.people[via] = (counters.people[via] || 0) + 1;
    const old = people.get(update.id);
    const next = { ...old, ...update, seen: Date.now() };
    people.set(update.id, next);
    if (!old || old.name !== next.name || old.present !== next.present || old.parent !== next.parent || old.me !== next.me) {
      emit({ type: 'person', ...update, source, via });
    }
    return next;
  }
  function removePerson(id, source) {
    const old = people.get(id);
    if (!old || old.present === false) return;
    people.set(id, { ...old, present: false, seen: Date.now() });
    emit({ type: 'person', id, name: old.name, present: false, source });
    flags.delete(id);
  }
  /// A participant's audio or video stream: streamId is what the packets name (the CSRC),
  /// mid the receiver's transceiver, when the service says that instead.
  const outputsSaid = new Set(); // what the log was told already (a person may have a stream per device)
  function output(update) {
    counters.outputs++;
    const key = `${update.person}/${update.media}`;
    const next = { ...update };
    outputs.set(key, next);
    if (next.media === 'audio' && next.streamId != null) byStream.set(String(next.streamId), next.person);
    const said = `${key}/${next.streamId ?? ''}/${next.mid ?? ''}/${!!next.disabled}`;
    if (!outputsSaid.has(said)) {
      outputsSaid.add(said);
      emit({ type: 'output', ...next });
    }
  }
  /// The service's own word on who speaks (its voice activity flag).
  function setFlag(id, on, via) {
    counters.flags++;
    if (on) counters.flagsOn++;
    const old = flags.get(id);
    const now = performance.now();
    if (on) flags.set(id, { on: true, since: old?.on ? old.since : now, off: 0, via });
    else if (old?.on) flags.set(id, { ...old, on: false, off: now });
    else if (!old) flags.set(id, { on: false, since: 0, off: 0, via });
  }

  // ---------------------------------------------------------------- hooks: connections

  const channelWatchers = [], socketWatchers = [], responseWatchers = [];
  function watchConnection(pc) {
    if (connections.has(pc)) return;
    connections.add(pc);
    counters.connections++;
    pc.addEventListener('datachannel', (event) => watchChannel(event.channel));
    pc.addEventListener('track', (event) => {
      if (event.track.kind !== 'video') return;
      for (const stream of event.streams) videoTracks.set(stream.id, event.track);
    });
    pc.addEventListener('connectionstatechange', () => {
      if (pc.connectionState === 'connected') everConnected.add(pc);
      if (pc.connectionState === 'closed') connections.delete(pc);
      followCall();
    });
  }
  const pcProto = RTCPeerConnection.prototype;
  for (const name of ['createOffer', 'createAnswer', 'setLocalDescription', 'setRemoteDescription', 'addTransceiver', 'addTrack', 'getReceivers']) {
    const original = pcProto[name];
    if (typeof original !== 'function') continue;
    pcProto[name] = function () {
      try { watchConnection(this); } catch {}
      return original.apply(this, arguments);
    };
  }
  const seenChannels = new WeakSet();
  function watchChannel(channel) {
    if (!channel || seenChannels.has(channel)) return;
    seenChannels.add(channel);
    emit({ type: 'channel', label: channel.label });
    for (const watcher of channelWatchers) {
      try { watcher(channel); } catch {}
    }
  }
  const originalCreateDataChannel = pcProto.createDataChannel;
  pcProto.createDataChannel = function () {
    const channel = originalCreateDataChannel.apply(this, arguments);
    try { watchConnection(this); watchChannel(channel); } catch {}
    return channel;
  };

  /// A receiver's video track by its transceiver's mid (how Telemost names its slots).
  function trackByMid(mid) {
    for (const pc of connections) {
      try {
        const transceiver = pc.getTransceivers().find((candidate) => candidate.mid === mid);
        if (transceiver?.receiver?.track) return transceiver.receiver.track;
      } catch {}
    }
    return null;
  }

  // ---------------------------------------------------------------- hooks: sockets, responses

  // A socket is found when the page first sends on it; listening to it as well changes
  // nothing for the page.
  const seenSockets = new WeakSet();
  const originalSend = WebSocket.prototype.send;
  WebSocket.prototype.send = function (data) {
    try {
      if (!seenSockets.has(this)) {
        seenSockets.add(this);
        for (const watcher of socketWatchers) watcher(this, String(this.url));
      }
      for (const watcher of socketWatchers) watcher.sent?.(this, data);
    } catch {}
    return originalSend.apply(this, arguments);
  };

  const originalFetch = window.fetch;
  window.fetch = function (input) {
    const result = originalFetch.apply(this, arguments);
    try {
      const url = typeof input === 'string' ? input : input?.url || String(input);
      const watchers = responseWatchers.filter((watcher) => watcher.match(url));
      if (watchers.length) {
        result.then((response) => {
          if (!response.ok) return;
          response.clone().arrayBuffer().then((buffer) => {
            for (const watcher of watchers) watcher.read(url, buffer);
          }).catch(() => {});
        }, () => {});
      }
    } catch {}
    return result;
  };
  const originalOpen = XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open = function (method, url) {
    try {
      const target = String(url);
      const watchers = responseWatchers.filter((watcher) => watcher.match(target));
      if (watchers.length) {
        this.addEventListener('load', () => {
          try {
            if (this.status !== 200) return;
            let buffer = null;
            if (this.responseType === 'arraybuffer') buffer = this.response;
            else if (this.responseType === '' || this.responseType === 'text') buffer = new TextEncoder().encode(this.responseText).buffer;
            if (buffer) for (const watcher of watchers) watcher.read(target, buffer);
          } catch {}
        });
      }
    } catch {}
    return originalOpen.apply(this, arguments);
  };

  // ---------------------------------------------------------------- hooks: who speaks

  // How long a pause may be inside a turn: QUIET, or longer while this page's timer is held
  // back (a page's timers in a background tab run once a second), as readings come slower.
  let tickGap = 100, lastTick = 0;
  const quiet = () => Math.max(QUIET, tickGap * 1.5 + 200);

  /// A stream heard at `at` (ms, the page's clock: the reading's own time, not when it is
  /// looked at, so a late look does not move a turn). `since` is when its streak of voice
  /// began, `last` its latest voice.
  function heard(id, at, bytes, level, via) {
    let source = sources.get(id);
    if (!source) {
      source = { voiced: [], since: 0, last: -1e9, via, second: { frames: 0, voiced: 0, bytes: 0, maxBytes: 0, maxLevel: -1 } };
      sources.set(id, source);
    }
    source.via = via;
    const s = source.second;
    s.frames++;
    if (bytes != null) { s.bytes += bytes; s.maxBytes = Math.max(s.maxBytes, bytes); }
    if (level != null) s.maxLevel = Math.max(s.maxLevel, level);
    let voiced = level != null ? level >= MIN_LEVEL : bytes != null ? bytes >= MIN_BYTES : true;
    if (via === 'frames') {
      if (voiced) source.voiced.push(at);
      while (source.voiced.length && at - source.voiced[0] > VOICED_WINDOW) source.voiced.shift();
      voiced = source.voiced.length >= VOICED_FRAMES;
    }
    if (!voiced) return;
    s.voiced++;
    if (at - source.last > quiet()) source.since = via === 'frames' ? source.voiced[0] : at;
    if (at > source.last) source.last = at;
  }

  // Google Meet's audio path since 2026: the encoded frames go to a worker, and NetEq
  // (WebAssembly) plays them in an AudioWorklet, which posts the page { sources: Map(slot ->
  // [{ source, timestamp, audioLevel, ... }]) } ten times a second, what
  // getContributingSources() would say. Listening on the node's port as well changes
  // nothing. A slot's list holds the speaker's streamId and other ids beside it: the known
  // streamIds are taken.
  const watchedPorts = new WeakSet();
  const Worklet = window.AudioWorkletNode;
  const portDescriptor = Worklet && Object.getOwnPropertyDescriptor(Worklet.prototype, 'port');
  if (portDescriptor?.get) {
    Object.defineProperty(Worklet.prototype, 'port', {
      ...portDescriptor,
      get() {
        const port = portDescriptor.get.call(this);
        try {
          if (port && !watchedPorts.has(port)) {
            watchedPorts.add(port);
            counters.worklets++;
            port.addEventListener('message', onWorkletMessage);
          }
        } catch {}
        return port;
      },
    });
  }
  function onWorkletMessage(event) {
    try {
      const all = event.data?.sources;
      const slots = all instanceof Map ? [...all.values()] : all && typeof all === 'object' ? Object.values(all) : null;
      if (!slots) return;
      counters.workletMessages++;
      const wall = Date.now();
      for (const list of slots) {
        if (!Array.isArray(list)) continue;
        const fresh = list.filter((entry) => typeof entry?.source === 'number' && typeof entry.timestamp === 'number'
          && (entry.timestamp > 1e12 ? wall - entry.timestamp : performance.now() - entry.timestamp) < 250);
        if (!fresh.length) continue;
        counters.workletSources++;
        const known = fresh.filter((entry) => byStream.has(String(entry.source)));
        if (known.length) for (const entry of fresh) if (!known.includes(entry)) counters.otherSources.add(entry.source);
        for (const entry of known.length ? known : fresh) {
          const at = entry.timestamp > 1e12 ? entry.timestamp - performance.timeOrigin : entry.timestamp;
          heard(entry.source, at, null, typeof entry.audioLevel === 'number' ? entry.audioLevel : null, 'worklet');
        }
      }
    } catch {}
  }

  // A page that reads each encoded frame's metadata on its own thread.
  const seenFrames = new WeakSet();
  const Frame = window.RTCEncodedAudioFrame;
  if (Frame?.prototype?.getMetadata) {
    const original = Frame.prototype.getMetadata;
    Frame.prototype.getMetadata = function () {
      const meta = original.apply(this, arguments);
      try {
        if (!seenFrames.has(this)) {
          seenFrames.add(this);
          counters.metaFrames++;
          if (!metaKeys) {
            metaKeys = Object.keys(meta);
            emit({ type: 'frame-metadata', keys: metaKeys });
          }
          const csrcs = meta.contributingSources || [];
          if (csrcs.length) counters.metaWithCsrc++;
          const level = typeof meta.audioLevel === 'number' ? meta.audioLevel : null;
          let bytes = null;
          try { bytes = this.data?.byteLength ?? null; } catch {}
          const now = performance.now();
          for (const id of csrcs.length ? csrcs : [meta.synchronizationSource]) heard(id, now, bytes, level, 'frames');
        }
      } catch {}
      return meta;
    };
  }

  const Receiver = window.RTCRtpReceiver;
  if (Receiver?.prototype?.createEncodedStreams) {
    const original = Receiver.prototype.createEncodedStreams;
    Receiver.prototype.createEncodedStreams = function () {
      try {
        const kind = this.track?.kind;
        if (kind === 'audio' || kind === 'video') counters.encodedStreams[kind]++;
      } catch {}
      return original.apply(this, arguments);
    };
  }

  // The browser's own decoding: each audio receiver's contributing sources, with their
  // level when the packets carry one. A source no service named is left out when a named
  // one plays beside it.
  function pollReceivers(now) {
    for (const pc of connections) {
      if (pc.connectionState === 'closed') { connections.delete(pc); continue; }
      let receivers;
      try { receivers = pc.getReceivers(); } catch { continue; }
      for (const receiver of receivers) {
        if (receiver.track?.kind !== 'audio') continue;
        counters.classicPolls++;
        const recent = (source) => (source.timestamp > 1e12 ? Date.now() - source.timestamp : now - source.timestamp) <= 250;
        let fresh;
        try {
          fresh = receiver.getContributingSources().filter(recent);
        } catch { continue; }
        if (!fresh.length) {
          // a call of two goes peer to peer (Meet's does): no server in between, so no CSRC;
          // the packets' own source (SSRC) is the other person's voice
          let direct = [];
          try { direct = receiver.getSynchronizationSources().filter(recent); } catch {}
          for (const source of direct) {
            counters.classicSources++;
            const at = source.timestamp > 1e12 ? source.timestamp - performance.timeOrigin : source.timestamp;
            heard(`ssrc:${source.source}`, at, null, typeof source.audioLevel === 'number' ? source.audioLevel : null, 'direct');
          }
          continue;
        }
        const known = fresh.filter((source) => byStream.has(String(source.source)));
        for (const source of known.length ? known : fresh) {
          counters.classicSources++;
          const at = source.timestamp > 1e12 ? source.timestamp - performance.timeOrigin : source.timestamp;
          heard(source.source, at, null, typeof source.audioLevel === 'number' ? source.audioLevel : null, 'receiver');
        }
      }
    }
  }

  /// Whose voice a stream is: what the service named, else what its script can find out
  /// (asked once a second at most for each unknown stream).
  const asked = new Map();
  function speakerKey(id) {
    let known = byStream.get(String(id));
    if (known == null && Date.now() - (asked.get(id) || 0) > 1000) {
      asked.set(id, Date.now());
      // a peer to peer voice is the one other person in the call (with more, a call is not)
      if (String(id).startsWith('ssrc:')) {
        const others = present().filter((candidate) => !candidate.me);
        if (others.length === 1) known = others[0].id;
      } else if (adapter.resolveStream) {
        try { known = adapter.resolveStream(id) ?? undefined; } catch {}
      }
      if (known != null) {
        byStream.set(String(id), known);
        emit({ type: 'output', person: known, media: 'audio', streamId: String(id), via: 'resolved' });
      }
    }
    return known ?? `stream:${id}`;
  }
  function endSpeech(key, speech) {
    const duration = speech.last - speech.start;
    const who = people.get(key);
    counters.speech++;
    if (who) counters.speechNamed++;
    talk.set(key, (talk.get(key) || 0) + duration);
    spoken.set(key, speech.last);
    emit({ type: 'speech', person: who ? key : null, stream: speech.id ?? null, name: who?.name ?? null, start: epoch(speech.start), end: epoch(speech.last), via: speech.via });
  }

  /// Which unnamed stream is whose voice, learned from a service that flags who speaks but
  /// does not name the streams (Telemost): a stream heard while exactly one participant
  /// without a stream of their own is flagged is a point for them; two seconds' worth, and
  /// four times more than for anyone or no one else, and the stream is theirs.
  const learning = new Map(); // stream id -> Map(person id or '' -> ticks)
  function learnStreams(active) {
    if (!flags.size) return;
    const owners = new Set(byStream.values());
    const flagged = [...flags].filter(([id, flag]) => flag.on && !owners.has(id)).map(([id]) => id);
    for (const [key, info] of active) {
      if (!key.startsWith('stream:') || info.id == null) continue;
      const scores = learning.get(info.id) || new Map();
      learning.set(info.id, scores);
      const who = flagged.length === 1 ? flagged[0] : '';
      scores.set(who, (scores.get(who) || 0) + 1);
      let best = null, top = 0, total = 0;
      for (const [person, count] of scores) {
        total += count;
        if (person && count > top) { best = person; top = count; }
      }
      if (best && top >= 20 && top >= 4 * (total - top)) {
        byStream.set(String(info.id), best);
        learning.delete(info.id);
        emit({ type: 'output', person: best, media: 'audio', streamId: String(info.id), via: 'learned' });
      }
    }
  }

  function tick() {
    const now = performance.now();
    if (lastTick) tickGap = tickGap * 0.8 + Math.min(now - lastTick, 5000) * 0.2;
    lastTick = now;
    pollReceivers(now);
    const q = quiet();
    // each speaker's latest voice: by stream (its owner, or "stream:N"), else the service's flag
    const voices = new Map();    // key -> { since, last, via, id }
    const active = new Map();    // key -> { id, via }: heard just now (what learning looks at)
    const heardLast = new Map(); // person -> when their own stream was last heard
    for (const [id, source] of sources) {
      if (source.last < 0) continue;
      const recent = now - source.last < 250 + tickGap;
      const key = recent ? speakerKey(id) : byStream.get(String(id)) ?? `stream:${id}`;
      if (recent) {
        if (key.startsWith('stream:')) counters.unresolved.add(id);
        else counters.resolved.add(key);
        active.set(key, { id, via: source.via });
      }
      if (!key.startsWith('stream:')) heardLast.set(key, Math.max(heardLast.get(key) ?? -1e9, source.last));
      const voice = voices.get(key);
      if (!voice || source.last > voice.last) voices.set(key, { since: source.since, last: source.last, via: source.via, id });
    }
    learnStreams(active);
    for (const [id, flag] of flags) {
      if (!flag.on && !flag.off) continue;
      const last = flag.on ? now : flag.off;
      if (flag.on) counters.resolved.add(id);
      // a voice heard in its own stream is timed by it: a service's flag starts later, and
      // stays on through pauses (Telemost's, up to seconds). The flag stands in only while
      // their stream has not been heard since it went on (the server did not pass it on).
      if ((heardLast.get(id) ?? -1e9) >= flag.since - 1000) continue;
      const voice = voices.get(id);
      if (!voice || last > voice.last) voices.set(id, { since: flag.since, last, via: flag.via, id: null });
    }
    for (const [key, voice] of voices) {
      let speech = speaking.get(key);
      // a pause longer than a turn's that fell between two looks: that turn had ended
      if (speech && voice.since > speech.last + q) {
        endSpeech(key, speech);
        speaking.delete(key);
        speech = null;
      }
      if (speech) {
        if (voice.last > speech.last) speech.last = voice.last;
        continue;
      }
      if (now - voice.last > q || voice.last <= (spoken.get(key) ?? -1e9)) continue;
      // a turn cut by a stall of this page resumes where the cut one ended, not on top of it
      speaking.set(key, { start: Math.max(Math.min(voice.since, voice.last), spoken.get(key) ?? -1e9), last: voice.last, via: voice.via, id: voice.id });
    }
    for (const [key, speech] of speaking) {
      if (now - speech.last > q) {
        endSpeech(key, speech);
        speaking.delete(key);
      }
    }
    // a second's worth of numbers per stream, to tune the thresholds against the recording
    if (now - lastSecond >= 1000) {
      lastSecond = now;
      const streams = [];
      for (const [id, source] of sources) {
        const s = source.second;
        if (!s.frames) continue;
        streams.push({ id, person: byStream.get(String(id)) ?? null, via: source.via, frames: s.frames, voiced: s.voiced, avgBytes: s.frames ? Math.round(s.bytes / s.frames) : 0, maxBytes: s.maxBytes, maxLevel: s.maxLevel < 0 ? null : Math.round(s.maxLevel * 1000) / 1000 });
        source.second = { frames: 0, voiced: 0, bytes: 0, maxBytes: 0, maxLevel: -1 };
      }
      if (streams.length && session) emit({ type: 'audio', streams });
    }
  }

  // ---------------------------------------------------------------- shared screens

  async function grab(track, streamId) {
    const tried = [];
    if (track && track.readyState === 'live' && typeof ImageCapture === 'function') {
      try {
        const bitmap = await Promise.race([
          new ImageCapture(track).grabFrame(),
          new Promise((_, reject) => setTimeout(() => reject(new Error('no frame in 2.5 s')), 2500)),
        ]);
        return { image: bitmap, width: bitmap.width, height: bitmap.height, via: 'track', done: () => bitmap.close() };
      } catch (error) {
        tried.push(`track: ${error?.message || error}`);
      }
    } else tried.push(track ? `track: ${track.readyState}` : 'track: none for the share');
    const video = [...document.querySelectorAll('video')].find((element) => {
      const stream = element.srcObject;
      return stream && ((streamId && stream.id === streamId) || (track && stream.getVideoTracks?.().includes(track)));
    });
    if (video?.videoWidth) return { image: video, width: video.videoWidth, height: video.videoHeight, via: 'element', done() {} };
    tried.push(video ? 'element: no picture' : 'element: none');
    return { tried };
  }

  function thumbnail(source) {
    const canvas = new OffscreenCanvas(32, 18);
    const context = canvas.getContext('2d', { willReadFrequently: true });
    context.drawImage(source, 0, 0, 32, 18);
    const { data } = context.getImageData(0, 0, 32, 18);
    const grey = new Float32Array(32 * 18);
    for (let i = 0; i < grey.length; i++) grey[i] = (data[i * 4] * 0.299 + data[i * 4 + 1] * 0.587 + data[i * 4 + 2] * 0.114) / 255;
    return grey;
  }
  const difference = (a, b) => {
    if (!a || !b) return 1;
    let sum = 0;
    for (let i = 0; i < a.length; i++) sum += Math.abs(a[i] - b[i]);
    return sum / a.length;
  };

  /// The share's video: what the service's script says, else its video output's stream or mid.
  function shareVideo(share) {
    try {
      const own = adapter.shareTrack?.(share);
      if (own) return own;
    } catch {}
    const output = outputs.get(`${share.id}/video`);
    if (!output) return { track: null, streamId: null };
    return { track: (output.streamId && videoTracks.get(String(output.streamId))) || (output.mid && trackByMid(output.mid)) || null, streamId: output.streamId ?? null };
  }

  async function lookAtShare(device) {
    const share = shares.get(device.id);
    const { track, streamId } = shareVideo(device);
    const frame = await grab(track, streamId);
    if (!frame.image) {
      share.tried = frame.tried;
      return;
    }
    try {
      const scale = Math.min(1, SHOT_WIDTH / frame.width);
      const width = Math.round(frame.width * scale), height = Math.round(frame.height * scale);
      const canvas = new OffscreenCanvas(width, height);
      canvas.getContext('2d').drawImage(frame.image, 0, 0, width, height);
      const thumb = thumbnail(canvas);
      if (Math.max(...thumb) < 0.04) {
        share.tried = [`${frame.via}: black picture`];
        return;
      }
      share.via = frame.via;
      share.tried = null;
      share.lastFrame = Date.now();
      const now = Date.now();
      const changed = difference(thumb, share.thumb);
      const due = !share.saved || (changed >= SHARE_CHANGE && now - share.saved >= SHARE_MIN) || (changed > 0.005 && now - share.saved >= SHARE_STALE);
      if (!due) return;
      const blob = await canvas.convertToBlob({ type: 'image/jpeg', quality: 0.82 });
      const jpeg = toBase64(new Uint8Array(await blob.arrayBuffer()));
      share.thumb = thumb;
      share.saved = now;
      share.count = (share.count || 0) + 1;
      counters.shots++;
      if (session) send({ kind: 'shot', session, shot: { t: now, person: device.id, presenter: share.presenter, presenterId: device.parent, via: frame.via, width, height, change: Math.round(changed * 1000) / 1000, jpeg } });
    } finally {
      frame.done();
    }
  }

  function endShare(id) {
    const share = shares.get(id);
    if (!share) return;
    shares.delete(id);
    emit({ type: 'share-end', person: id, presenter: share.presenter, shots: share.count });
  }

  let looking = false;
  async function lookAtShares() {
    if (looking || !session) return;
    looking = true;
    try {
      const sharing = [...people.values()].filter((device) => device.parent && device.present !== false);
      for (const id of [...shares.keys()]) if (!sharing.some((device) => device.id === id)) endShare(id);
      for (const device of sharing) {
        if (!shares.has(device.id)) {
          const presenter = people.get(device.parent)?.name ?? null;
          shares.set(device.id, { presenter, since: Date.now(), thumb: null, saved: 0, count: 0, via: null, tried: null });
          emit({ type: 'share-start', person: device.id, presenter, presenterId: device.parent });
        }
        try { await lookAtShare(device); } catch (error) { shares.get(device.id).tried = [String(error?.message || error)]; }
      }
    } finally {
      looking = false;
    }
  }

  // ---------------------------------------------------------------- self-test and status

  async function runSelfTest() {
    const missing = [];
    if (!window.RTCRtpReceiver?.prototype?.getContributingSources) missing.push('getContributingSources');
    if (typeof DecompressionStream !== 'function') missing.push('DecompressionStream');
    if (typeof ImageCapture !== 'function') missing.push('ImageCapture');
    if (adapter.needs?.includes('worklet') && !portDescriptor?.get) missing.push('AudioWorkletNode.port');
    try {
      const packed = await deflate(new TextEncoder().encode('{"ok":1}'));
      if (new TextDecoder().decode(await inflate(packed)) !== '{"ok":1}') throw new Error('compression');
      await adapter.selfTest?.();
      selfTest = missing.length
        ? { state: 'warn', detail: `decoder works; the browser lacks ${missing.join(', ')}` }
        : { state: 'ok', detail: 'decoder and browser APIs work' };
    } catch (error) {
      selfTest = { state: 'fail', detail: `self-test failed: ${error?.message || error}` };
    }
  }

  function checks() {
    const list = [];
    const add = (id, label, state, detail) => list.push({ id, label, state, detail });
    const calling = !!session;
    const sinceCall = session ? Date.now() - session.started : 0;
    const context = { calling, sinceCall, counters };
    add('selftest', 'Self-test', selfTest.state, selfTest.detail);

    const here = present();
    const self = here.find((candidate) => candidate.me);
    const shape = counters.people.shape > 0 && counters.people.path === 0;
    const needsMe = adapter.knowsMe !== false;
    if (!people.size) {
      add('people', 'Participants', calling && sinceCall > 20000 ? 'fail' : 'wait',
        calling ? `${adapter.label} has not sent the list` : 'not in a call');
    } else {
      add('people', 'Participants', shape ? 'warn' : self || !needsMe ? 'ok' : 'warn',
        `${here.length} in the call${self || !needsMe ? '' : ', yourself not found'}${shape ? ' (found by shape: the message layout moved)' : ''}`);
    }
    for (const check of adapter.checks?.(context) || []) list.push(check);

    const others = here.filter((candidate) => !candidate.me);
    if (adapter.speech === 'flags') {
      add('streams', 'Voices to names', !others.length ? 'wait' : 'ok',
        others.length ? `${adapter.label} marks who speaks` : 'nobody else in the call');
      const heardFlags = counters.flags;
      add('audio', 'Voice activity', counters.flagsOn ? 'ok' : heardFlags ? 'wait' : calling && others.length && sinceCall > 20000 ? 'fail' : 'wait',
        heardFlags ? `${heardFlags} updates from ${adapter.label}, ${counters.flagsOn} with someone speaking` : 'no voice activity yet');
    } else {
      const mapped = others.filter((candidate) => outputs.has(`${candidate.id}/audio`));
      add('streams', 'Voices to names', !others.length ? 'wait' : mapped.length === others.length ? 'ok' : mapped.length ? 'warn' : calling && sinceCall > 20000 ? 'fail' : 'wait',
        others.length ? `${mapped.length} of ${others.length} others have a known audio stream` : 'nobody else in the call');
      const path = counters.workletSources ? `Meet's audio worklet: ${counters.workletSources} readings`
        : counters.metaFrames ? `encoded frames: ${counters.metaFrames}, ${counters.metaWithCsrc} with a speaker`
        : counters.classicSources ? `the browser's decoder: ${counters.classicSources} readings`
        : counters.workletMessages ? `Meet's audio worklet: ${counters.workletMessages} messages, nobody heard yet`
        : 'no audio seen';
      // a working way in with quiet (or muted) others is not a failure
      const audioState = counters.workletSources || counters.metaWithCsrc || counters.classicSources ? 'ok'
        : counters.workletMessages ? 'wait'
        : calling && others.length && sinceCall > 20000 ? 'fail' : counters.metaFrames ? 'warn' : 'wait';
      add('audio', 'Audio packets', audioState, `${path}${counters.encodedStreams.audio ? ` (encoded streams: ${counters.encodedStreams.audio})` : ''}`);
    }

    for (const id of counters.unresolved) if (byStream.has(String(id))) { counters.unresolved.delete(id); counters.resolved.add(byStream.get(String(id))); }
    const heardCount = counters.resolved.size + counters.unresolved.size;
    add('speakers', 'Who speaks', !heardCount ? 'wait' : counters.unresolved.size === 0 ? 'ok' : counters.resolved.size ? 'warn' : 'fail',
      heardCount ? `${counters.resolved.size} of ${heardCount} voices named, ${counters.speechNamed} of ${counters.speech} turns` : 'nobody has spoken yet');

    const sharing = [...shares.values()];
    if (!sharing.length) add('share', 'Shared screen', counters.shots ? 'ok' : 'wait', counters.shots ? `${counters.shots} screenshots` : 'nobody is sharing');
    else {
      const failing = sharing.find((share) => share.tried && Date.now() - share.since > 6000 && !share.lastFrame);
      add('share', 'Shared screen', failing ? 'fail' : sharing.some((share) => share.via) ? 'ok' : 'wait',
        failing ? `no picture: ${failing.tried.join('; ')}` : `${sharing.map((share) => share.presenter || 'someone').join(', ')} sharing, ${counters.shots} screenshots${sharing[0].via ? ` (${sharing[0].via})` : ''}`);
    }
    return list;
  }

  function overall(list) {
    const state = (id) => list.find((check) => check.id === id)?.state;
    if (!session) return 'idle';
    if (['people', 'audio', 'speakers'].some((id) => state(id) === 'fail') || state('selftest') === 'fail') return 'fallback';
    if (state('people') === 'ok' && state('speakers') === 'ok') return 'ok';
    return state('speakers') === 'warn' || state('people') === 'warn' ? 'partial' : 'wait';
  }

  let lastLogged = 0;
  function report() {
    followCall();
    // a frame without a call in it (a service's chat around its call frame) stays quiet
    let relevant = !!session || counters.connections > 0;
    try { relevant ||= !!adapter.isCallPage?.(); } catch {}
    if (!relevant) return;
    const list = checks();
    const state = overall(list);
    const now = performance.now();
    let code = null, where = null;
    try { code = adapter.code?.() || null; where = adapter.where?.() || null; } catch {}
    const status = {
      version: VERSION,
      service: adapter.service,
      label: adapter.label,
      url: location.origin + location.pathname,
      code,
      where: where || `${location.host}${location.pathname}`,
      session: session?.id ?? null,
      started: session?.started ?? null,
      overall: state,
      checks: list,
      people: present().map((candidate) => ({
        id: candidate.id, name: candidate.name, me: !!candidate.me, host: !!candidate.host,
        speaking: speaking.has(candidate.id), talk: Math.round((talk.get(candidate.id) || 0) + (speaking.has(candidate.id) ? now - speaking.get(candidate.id).start : 0)),
        sharing: [...people.values()].some((device) => device.parent === candidate.id && device.present !== false),
      })),
      unnamed: [...speaking.keys()].filter((key) => key.startsWith('stream:')),
      counters: { ...counters, unresolved: counters.unresolved.size, resolved: counters.resolved.size, otherSources: [...counters.otherSources].slice(0, 10) },
      extra: adapter.status?.() ?? null,
      metaKeys,
    };
    send({ kind: 'status', status });
    if (session && Date.now() - lastLogged > 15000) {
      lastLogged = Date.now();
      emit({ type: 'status', overall: state, checks: list });
    }
  }

  // ---------------------------------------------------------------- the service's script

  /// tick() ten times a second, from a worker when the page lets one start (its CSP and
  /// Trusted Types may not): a page's own timers in a background tab run once a second, a
  /// worker's keep time. The page's timer stands in when the worker does not tick.
  const OriginalWorker = window.Worker, createObjectURL = URL.createObjectURL;
  function startTicker() {
    let ticks = 0;
    setInterval(() => { if (!ticks || performance.now() - lastTick > 1500) tick(); }, 100);
    try {
      const url = createObjectURL.call(URL, new Blob(['setInterval(() => postMessage(0), 100);'], { type: 'text/javascript' }));
      let script = url;
      try { script = window.trustedTypes?.createPolicy('agentic-context', { createScriptURL: (value) => value }).createScriptURL(url) ?? url; } catch {}
      const worker = new OriginalWorker(script);
      worker.onmessage = () => { ticks++; tick(); };
      worker.onerror = () => {};
    } catch {}
  }

  function start(serviceAdapter) {
    if (adapter) return null;
    adapter = serviceAdapter;
    runSelfTest();
    startTicker();
    setInterval(report, 500);
    setInterval(lookAtShares, SHARE_EVERY);
    window.addEventListener('pagehide', () => endSession('page closed'));
    return {
      VERSION, emit, person, removePerson, output, setFlag, people, outputs, me, present,
      watchChannels: (watcher) => channelWatchers.push(watcher),
      watchSockets: (watcher) => socketWatchers.push(watcher),
      watchResponses: (match, read) => responseWatchers.push({ match, read }),
      trackByMid, videoTracks, followCall, connections: () => [...connections],
      util: { inflate, deflate, isBase64, fromBase64, toBase64, bytesOf },
      get session() { return session; },
    };
  }

  Object.defineProperty(window, KEY, { value: { start, VERSION, selfTest: () => selfTest }, enumerable: false });
})();
