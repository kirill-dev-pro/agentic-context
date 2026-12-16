// Agentic Context in Microsoft Teams on the web (runs after core.js, which does what every
// service shares). Built on what attendee-labs/attendee found, tried on 2026-12-16 in a
// Teams (free) meeting with a second device of the same account.
//
// - Participants: Teams' notification socket (Trouter) carries frames "3:::{json}"; one
//   whose url ends in "rosterUpdate" has a body (base64 of zlib-compressed JSON, or JSON)
//   (gzip in 2026; zlib before) with { participants: { <id>: { details: { id, displayName }, state, meetingRole, endpoints: { <e>:
//   { call: { mediaStreams: [{ type, sourceId, direction }] } } } } } }. An "audio" stream's
//   sourceId is what the server's audio packets name as their CSRC; an active
//   "applicationsharing-video" stream is a shared screen. "conversationEnd": the call ended.
//   A participant is a person, with an endpoint (and streams) per device they joined from.
// - Who speaks: Teams decodes its audio with the browser's WebRTC, so the receivers'
//   contributing sources say it (core.js reads them).
// - Teams' own call object (window.msteamscalling or window.callingDebug), when it is
//   there, is read too, without changing it: who this user is (callerMri), its participants,
//   and participant.hasAudioSource(csrc) for a voice the roster did not name.
(() => {
  'use strict';
  const core = window[Symbol.for('agentic-context:core')];
  if (!core || window[Symbol.for('agentic-context:teams')]) return;
  Object.defineProperty(window, Symbol.for('agentic-context:teams'), { value: true });

  const counters = { sockets: 0, frames: 0, rosters: 0, rosterPeople: 0, unreadable: 0, internal: 0, ends: 0 };
  let ended = false;
  const shareStreams = new Map(); // share's person id -> sourceId of its video
  let probe = null;

  function activeCall() {
    try {
      const debug = window.callingDebug?.observableCall;
      if (debug) return debug;
    } catch {}
    try {
      return window.msteamscalling?.deref?.()?.callingService?.getActiveCall?.() || null;
    } catch { return null; }
  }
  const myId = () => {
    try { return activeCall()?.callerMri || null; } catch { return null; }
  };

  /// A body: JSON, or base64 of compressed JSON (gzip, as Teams sends it in 2026; zlib
  /// as attendee found before).
  async function decodeBody(body, inflate, fromBase64) {
    if (body && typeof body === 'object') return body;
    if (typeof body !== 'string') return null;
    try { return JSON.parse(body); } catch {}
    const bytes = fromBase64(body);
    const format = bytes[0] === 0x1f && bytes[1] === 0x8b ? 'gzip' : 'deflate';
    return JSON.parse(new TextDecoder().decode(await inflate(bytes, format)));
  }

  /// What a roster says: participants, their audio sourceIds, their shared screens.
  function readRoster(roster) {
    const found = { people: [], audio: [], shares: [] };
    for (const [key, entry] of Object.entries(roster?.participants || {})) {
      const details = entry?.details || entry || {};
      const id = details.id || key;
      const name = details.displayName || entry?.displayName;
      if (!id || !name) continue; // Teams lists a participant without a name too
      const state = String(entry.state || '').toLowerCase();
      found.people.push({ id, name, present: state !== 'inactive' && !state.includes('lobby'), host: /organizer/i.test(String(entry.meetingRole || entry.role || details.role || '')) });
      // a participant is a person, with an endpoint per device they joined from: their
      // screen is shared when one of them sends it (the others only receive)
      let share = null;
      for (const endpoint of Object.values(entry.endpoints || {})) {
        for (const stream of endpoint?.call?.mediaStreams || []) {
          if (stream?.sourceId == null) continue;
          const active = stream.direction === 'sendrecv' || stream.direction === 'sendonly';
          if (stream.type === 'audio') found.audio.push({ id, streamId: String(stream.sourceId) });
          if (stream.type === 'applicationsharing-video' && (!share || (active && !share.active))) share = { id, streamId: String(stream.sourceId), active };
        }
      }
      if (share) found.shares.push(share);
    }
    return found;
  }

  function applyRoster(found, source) {
    counters.rosters++;
    counters.rosterPeople += found.people.length;
    const self = myId();
    for (const entry of found.people) probe.person({ ...entry, me: !!self && entry.id === self }, source);
    for (const audio of found.audio) probe.output({ person: audio.id, media: 'audio', streamId: audio.streamId });
    for (const share of found.shares) {
      const shareId = `${share.id}/screen`;
      if (share.active) {
        shareStreams.set(shareId, share.streamId);
        probe.person({ id: shareId, name: `${probe.people.get(share.id)?.name || 'someone'}: screen`, parent: share.id, present: true }, source);
      } else probe.removePerson(shareId, source);
    }
  }

  async function onFrame(event) {
    if (typeof event.data !== 'string' || !event.data.startsWith('3:::')) return;
    counters.frames++;
    try {
      const envelope = JSON.parse(event.data.slice(4));
      const url = String(envelope?.url || '');
      if (/rosterUpdate\/?$/.test(url)) {
        const roster = await decodeBody(envelope.body, probe.util.inflate, probe.util.fromBase64);
        applyRoster(readRoster(roster), 'roster');
      } else if (/conversationEnd\/?$/.test(url)) {
        counters.ends++;
        ended = true;
      }
    } catch {
      counters.unreadable++;
    }
  }

  // Teams' own call object, a second source: read once in two seconds, never changed.
  function readInternal() {
    const call = activeCall();
    if (!call) return;
    counters.internal++;
    const self = call.callerMri;
    let list = [];
    try { list = Array.from(call.participants || []); } catch {}
    for (const participant of list) {
      if (!participant?.id || !participant.displayName) continue;
      const known = probe.people.get(participant.id);
      if (!known || known.name !== participant.displayName) probe.person({ id: participant.id, name: participant.displayName, present: true }, 'teams');
    }
    if (self && !probe.people.get(self)?.me) {
      const known = probe.people.get(self);
      probe.person({ id: self, name: known?.name || call.currentUserSkypeIdentity?.displayName || 'me', me: true, present: true }, 'teams');
    }
  }

  /// A shared screen's video: the track Teams streams as "applicationsharingVideo-<n>" (its
  /// cameras are "mainVideo-<n>"), else the receiver whose SDP section names the share's
  /// sourceId (x-source-streamid, as attendee found) or application sharing, else the
  /// largest live video.
  function shareTrack(share) {
    for (const [streamId, track] of probe.videoTracks) {
      if (/^applicationsharing/i.test(streamId) && track.readyState === 'live') return { track, streamId };
    }
    const sourceId = shareStreams.get(share.id);
    let best = null;
    for (const pc of probe.connections()) {
      let sdp = '';
      try { sdp = pc.remoteDescription?.sdp || ''; } catch {}
      for (const section of sdp.split(/\r?\nm=/).slice(1)) {
        const mid = (section.match(/\r?\na=mid:(\S+)/) || [])[1];
        if (!mid) continue;
        const named = sourceId && new RegExp(`a=x-source-streamid:${sourceId}\\b`).test(section);
        const sharing = /applicationsharing|a=content:slides/i.test(section);
        if (named || (sharing && !best)) {
          const track = probe.trackByMid(mid);
          if (track?.readyState === 'live') {
            if (named) return { track, streamId: null };
            best = { track, streamId: null };
          }
        }
      }
    }
    if (best) return best;
    let largest = null, size = 0;
    for (const pc of probe.connections()) {
      try {
        for (const receiver of pc.getReceivers()) {
          const track = receiver.track;
          if (track?.kind !== 'video' || track.readyState !== 'live' || track.muted) continue;
          const settings = track.getSettings();
          const area = (settings.width || 0) * (settings.height || 0);
          if (area > size) { size = area; largest = track; }
        }
      } catch {}
    }
    return size >= 1000 * 560 ? { track: largest, streamId: null } : null;
  }

  const meetingCode = () => {
    try {
      const code = activeCall()?.meetingData?.meetingCode;
      if (code) return String(code);
    } catch {}
    const live = location.pathname.match(/\/meet\/(\d+)/);
    if (live) return live[1];
    let text = '';
    try { text = decodeURIComponent(location.href); } catch { text = location.href; }
    let thread = text.match(/19:meeting_([A-Za-z0-9_-]{6,})@thread/);
    if (!thread) {
      try { thread = String(activeCall()?.threadId || '').match(/19:meeting_([A-Za-z0-9_-]{6,})@thread/); } catch {}
    }
    return thread ? `meeting_${thread[1].slice(0, 10)}` : null;
  };

  probe = core.start({
    service: 'teams',
    label: 'Teams',
    speech: 'streams',
    knowsMe: false,
    code: meetingCode,
    where: () => `${location.host} ${meetingCode() || ''}`.trim(),
    isCallPage: () => !!activeCall(),
    joined() {
      if (ended) return 'left';
      return counters.rosterPeople || activeCall() ? 'joined' : 'unknown';
    },
    shareTrack,
    resolveStream(csrc) {
      const call = activeCall();
      if (!call) return null;
      for (const participant of Array.from(call.participants || [])) {
        if (typeof participant?.hasAudioSource === 'function' && participant.hasAudioSource(csrc) && participant.id) return participant.id;
      }
      return null;
    },
    checks({ calling, sinceCall }) {
      const state = counters.rosters ? 'ok' : counters.internal ? 'warn' : calling && sinceCall > 20000 ? 'fail' : 'wait';
      return [{ id: 'channel', label: 'Teams\' updates', state,
        detail: counters.rosters ? `${counters.rosters} roster updates, ${counters.rosterPeople} participants in them${counters.unreadable ? `, ${counters.unreadable} unreadable` : ''}`
          : counters.internal ? 'no roster updates; reading Teams\' call object' : counters.frames ? `${counters.frames} notifications, no roster yet` : 'no notification socket yet' }];
    },
    status: () => ({ ...counters }),
    /// The reader on a roster in Teams' shape, compressed the way Teams sends it.
    async selfTest() {
      const roster = { participants: {
        '8:orgid:a': { details: { id: '8:orgid:a', displayName: 'Test Person' }, state: 'active', role: 'organizer',
          endpoints: { e1: { call: { mediaStreams: [{ type: 'audio', sourceId: 414, direction: 'sendrecv' }, { type: 'applicationsharing-video', sourceId: 3396, direction: 'sendonly' }] } },
            e2: { call: { mediaStreams: [{ type: 'audio', sourceId: 627, direction: 'sendrecv' }, { type: 'applicationsharing-video', sourceId: 640, direction: 'recvonly' }] } } } },
        '8:orgid:b': { details: { id: '8:orgid:b' }, state: 'active' },
      } };
      for (const format of ['gzip', 'deflate']) {
        const packed = probe.util.toBase64(await probe.util.deflate(new TextEncoder().encode(JSON.stringify(roster)), format));
        const found = readRoster(await decodeBody(packed, probe.util.inflate, probe.util.fromBase64));
        if (found.people.length !== 1 || found.people[0].name !== 'Test Person' || !found.people[0].host) throw new Error(`roster (${format})`);
        if (found.audio[0]?.streamId !== '414' || found.shares.length !== 1 || !found.shares[0].active || found.shares[0].streamId !== '3396') throw new Error(`streams (${format})`);
      }
    },
  });
  if (!probe) return;
  const watcher = (ws) => {
    counters.sockets++;
    ws.addEventListener('message', onFrame);
  };
  probe.watchSockets(watcher);
  setInterval(() => { try { readInternal(); } catch {} }, 2000);
})();
