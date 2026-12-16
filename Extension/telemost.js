// Agentic Context in Yandex Telemost (runs after core.js, which does what every service shares).
//
// Telemost's call runs in a frame of its own (telemost.yandex.ru/private-join/<id>), which
// talks to its media server over a WebSocket (wss://goloom.strm.yandex.net/join) in JSON:
// - this device: the "hello" it sends, with its participantId and name;
// - the others: "updateDescription" (all of them), "upsertDescription" (some, new or
//   changed), "removeDescription", each { id, meta: { name } };
// - who speaks: "slotsConfig", the tiles the server lays out, each naming its participant
//   (participantVideoByMid, participantScreenSharingByMid, ...) with "vad": the server's
//   voice activity for that participant. It turns on about 0.2 s after a voice starts and
//   off about 1.2 s after it stops;
// - a shared screen: a tile "participantScreenSharingByMid" { participantId, mid }, mid
//   being the receiver whose video it is.
(() => {
  'use strict';
  const core = window[Symbol.for('agentic-context:core')];
  if (!core || window[Symbol.for('agentic-context:telemost')]) return;
  Object.defineProperty(window, Symbol.for('agentic-context:telemost'), { value: true });

  const counters = { sockets: 0, messages: 0, kinds: {}, unreadable: 0, descriptions: 0, slots: 0 };
  const sockets = new Set();     // open media server sockets
  const answered = new WeakSet(); // the sockets the server said hello on: in the call
  let joinedOnce = false, closedAt = 0;
  let self = null;               // { id, name, roomId }
  const others = new Set();      // participant ids Telemost listed
  let probe = null;

  const isMediaSocket = (url) => /goloom|\/join\b/.test(url) && /^wss?:/.test(url);

  /// What one of Telemost's messages says, without acting on it (the self-test reads its
  /// fixtures with it too).
  function read(message) {
    const found = { kind: null, people: [], replace: false, removed: [], slots: null, hello: null };
    const kind = Object.keys(message).find((key) => key !== 'uid');
    found.kind = kind;
    const body = message[kind];
    if (!body || typeof body !== 'object') return found;
    const toPerson = (entry) => entry && typeof entry.id === 'string' && (entry.meta?.name || entry.participantAttributes?.name)
      ? { id: entry.id, name: entry.meta?.name || entry.participantAttributes?.name, role: entry.meta?.role ?? null, sharing: !!entry.sendSharing, hidden: !!entry.hideFromParticipantsList }
      : null;
    if (kind === 'updateDescription' || kind === 'upsertDescription') {
      found.people = (body.description || []).map(toPerson).filter(Boolean);
      found.replace = kind === 'updateDescription';
    } else if (kind === 'removeDescription') {
      // its layout was not seen yet: every id in it
      const ids = [];
      const walk = (value) => {
        if (typeof value === 'string' && /^[0-9a-f-]{36}$/.test(value)) ids.push(value);
        else if (Array.isArray(value)) value.forEach(walk);
        else if (value && typeof value === 'object') Object.values(value).forEach(walk);
      };
      walk(body);
      found.removed = ids;
    } else if (kind === 'slotsConfig') {
      const speaking = new Map(), shares = new Map();
      for (const list of [body.slots, body.videoSlots, body.audioSlots]) {
        for (const slot of list || []) {
          if (!slot || typeof slot !== 'object') continue;
          for (const [key, value] of Object.entries(slot)) {
            const id = value?.participantId;
            if (typeof id !== 'string') continue;
            if (typeof slot.vad === 'boolean') speaking.set(id, (speaking.get(id) || false) || slot.vad);
            if (/sharing/i.test(key) && value.mid) shares.set(id, value.mid);
          }
        }
      }
      found.slots = { speaking, shares };
    } else if (kind === 'hello' && typeof body.participantId === 'string') {
      found.hello = { id: body.participantId, name: body.participantMeta?.name || body.participantAttributes?.name || null, roomId: body.roomId || null };
    }
    return found;
  }

  function apply(found, ws) {
    counters.kinds[found.kind] = (counters.kinds[found.kind] || 0) + 1;
    if (found.kind === 'serverHello' && ws) {
      answered.add(ws);
      joinedOnce = true;
    }
    if (found.hello) {
      self = found.hello;
      probe.person({ id: self.id, name: self.name, me: true, present: true }, 'hello');
    }
    if (found.people.length || found.replace) {
      counters.descriptions++;
      const listed = new Set(found.people.map((entry) => entry.id));
      for (const entry of found.people) {
        others.add(entry.id);
        probe.person({ id: entry.id, name: entry.name, role: entry.role, present: !entry.hidden, me: entry.id === self?.id }, found.kind);
      }
      if (found.replace) for (const id of [...others]) if (!listed.has(id)) { others.delete(id); probe.removePerson(id, found.kind); }
    }
    for (const id of found.removed) { others.delete(id); probe.removePerson(id, found.kind); probe.removePerson(`${id}/screen`, found.kind); }
    if (found.slots) {
      counters.slots++;
      // a participant out of every tile (or off the page of tiles) is not heard from: quiet
      for (const id of others) if (!found.slots.speaking.has(id)) probe.setFlag(id, false, 'slots');
      for (const [id, on] of found.slots.speaking) if (id !== self?.id) probe.setFlag(id, on, 'slots');
      const sharing = new Set();
      for (const [id, mid] of found.slots.shares) {
        const shareId = `${id}/screen`;
        sharing.add(shareId);
        const presenter = probe.people.get(id);
        probe.person({ id: shareId, name: `${presenter?.name || 'someone'}: screen`, parent: id, present: true }, 'slots');
        probe.output({ person: shareId, media: 'video', mid });
      }
      for (const [id, known] of probe.people) if (known.parent && known.present !== false && !sharing.has(id)) probe.removePerson(id, 'slots');
    }
  }

  function onMessage(event) {
    if (typeof event.data !== 'string') return;
    counters.messages++;
    let message;
    try { message = JSON.parse(event.data); } catch { counters.unreadable++; return; }
    try { apply(read(message), event.target); } catch { counters.unreadable++; }
  }
  const watcher = (ws, url) => {
    if (!isMediaSocket(url)) return;
    counters.sockets++;
    sockets.add(ws);
    ws.addEventListener('message', onMessage);
    ws.addEventListener('close', () => {
      sockets.delete(ws);
      closedAt = Date.now();
    });
  };
  // this device's hello is the first thing sent on the socket
  watcher.sent = (ws, data) => {
    if (self || !sockets.has(ws) || typeof data !== 'string' || !data.includes('"hello"')) return;
    try {
      const found = read(JSON.parse(data));
      if (found.hello) apply(found);
    } catch {}
  };

  const conference = () => (location.pathname.match(/\/(?:j|private-join)\/(\d+)/) || [])[1] || null;

  probe = core.start({
    service: 'telemost',
    label: 'Telemost',
    speech: 'flags',
    code: conference,
    where: () => `telemost.yandex.ru/j/${conference() || ''}`,
    // the call's own frame; the chat around it has no call
    isCallPage: () => /\/private-join\//.test(location.pathname),
    /// In the call while a socket the server said hello on is open; left when none has been
    /// for 3 s (a reconnect opens a new one sooner).
    joined() {
      if ([...sockets].some((ws) => answered.has(ws))) return 'joined';
      if (joinedOnce && !sockets.size && Date.now() - closedAt > 3000) return 'left';
      return 'waiting';
    },
    checks({ calling, sinceCall }) {
      const state = counters.unreadable > counters.messages / 2 ? 'fail'
        : counters.descriptions || counters.slots ? 'ok'
        : calling && sinceCall > 20000 ? 'fail' : 'wait';
      return [{ id: 'channel', label: 'Telemost\'s updates', state,
        detail: counters.sockets ? `${counters.messages} messages, ${counters.descriptions} with participants, ${counters.slots} with tiles${counters.unreadable ? `, ${counters.unreadable} unreadable` : ''}` : 'no media server socket yet' }];
    },
    status: () => ({ kinds: counters.kinds, room: self?.roomId ?? null }),
    /// The reader on messages in Telemost's shape.
    async selfTest() {
      const a = '11111111-1111-4111-8111-111111111111', b = '22222222-2222-4222-8222-222222222222';
      const people = read({ uid: 'x', upsertDescription: { description: [{ id: a, meta: { name: 'Test Person' }, sendSharing: true }] } });
      if (people.people[0]?.name !== 'Test Person' || people.replace) throw new Error('participants');
      const slots = read({ uid: 'x', slotsConfig: { audioSlots: [], videoSlots: [], slots: [
        { participantScreenSharingByMid: { participantId: a, mid: 'video_AB' }, vad: false },
        { selfView: {}, vad: false },
        { participantVideoByMid: { participantId: a, mid: 'video_AA' }, vad: true },
        { participantVideoByMid: { participantId: b, mid: 'video_AC' }, vad: false },
      ] } }).slots;
      if (slots.speaking.get(a) !== true || slots.speaking.get(b) !== false || slots.shares.get(a) !== 'video_AB') throw new Error('tiles');
      const me = read({ uid: 'x', hello: { participantId: b, participantMeta: { name: 'Me' }, roomId: 'r' } }).hello;
      if (me?.id !== b || me.name !== 'Me') throw new Error('hello');
    },
  });
  if (!probe) return;
  probe.watchSockets(watcher);
})();
