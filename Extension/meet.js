// Agentic Context in Google Meet (runs after core.js, which does what every service shares).
//
// - Participants come in Meet's own messages: the SyncMeetingSpaceCollections answer
//   (protobuf in base64) and the "collections" data channel (protobuf, gzipped inside a
//   wrapper; zlib before), which also says which audio stream (streamId) belongs to which
//   participant (deviceId). A participant's status is 2 in the green room, 1 in the call.
// - Who speaks: every audio packet the server forwards carries the speaker's streamId as
//   its CSRC; Meet's audio worklet tells the page which sources play (core.js listens).
// - A shared screen is a participant with a parent device (the presenter); its video
//   stream is one of its outputs.
(() => {
  'use strict';
  const core = window[Symbol.for('agentic-context:core')];
  if (!core || window[Symbol.for('agentic-context:meet')]) return;
  Object.defineProperty(window, Symbol.for('agentic-context:meet'), { value: true });

  // ---------------------------------------------------------------- protobuf, by number

  function varint(bytes, at) {
    let value = 0, scale = 1, byte;
    do {
      if (at >= bytes.length || scale > 2 ** 63) throw new Error('varint');
      byte = bytes[at++];
      value += (byte & 0x7f) * scale;
      scale *= 128;
    } while (byte & 0x80);
    return [value, at];
  }

  /// A protobuf message as Map(field number -> [values]): varints as numbers, everything
  /// length-delimited as bytes (a string, bytes or a message: the reader decides). Throws
  /// when the bytes are not a well-formed message.
  function parse(bytes) {
    const fields = new Map();
    let at = 0;
    while (at < bytes.length) {
      let key, value;
      [key, at] = varint(bytes, at);
      const field = Math.floor(key / 8), wire = key % 8;
      if (field < 1 || field > 536870911) throw new Error('field');
      if (wire === 0) [value, at] = varint(bytes, at);
      else if (wire === 2) {
        let length;
        [length, at] = varint(bytes, at);
        if (at + length > bytes.length) throw new Error('length');
        value = bytes.subarray(at, at + length);
        at += length;
      } else if (wire === 1 || wire === 5) {
        const length = wire === 1 ? 8 : 4;
        if (at + length > bytes.length) throw new Error('length');
        value = bytes.subarray(at, at + length);
        at += length;
      } else throw new Error('wire');
      if (!fields.has(field)) fields.set(field, []);
      fields.get(field).push(value);
    }
    return fields;
  }
  const tryParse = (bytes) => {
    if (!(bytes instanceof Uint8Array) || bytes.length === 0) return null;
    try { return parse(bytes); } catch { return null; }
  };
  const utf8 = new TextDecoder('utf-8', { fatal: true });
  const str = (message, field) => {
    const value = message?.get(field)?.[0];
    if (!(value instanceof Uint8Array)) return undefined;
    try { return utf8.decode(value); } catch { return undefined; }
  };
  const num = (message, field) => {
    const value = message?.get(field)?.[0];
    return typeof value === 'number' ? value : undefined;
  };
  const sub = (message, field) => tryParse(message?.get(field)?.[0]);
  const subs = (message, field) => (message?.get(field) || []).map(tryParse).filter(Boolean);
  const path = (message, ...fields) => fields.reduce((at, field) => at && sub(at, field), message);

  /// A protobuf message from fields ([[number, value]]: a number is a varint, a string or
  /// bytes length-delimited, an array a message). For the self-test.
  function encode(fields) {
    const out = [];
    const put = (n) => { while (n > 127) { out.push((n % 128) | 128); n = Math.floor(n / 128); } out.push(n); };
    for (const [field, value] of fields) {
      if (typeof value === 'number') { put(field * 8); put(value); continue; }
      const bytes = typeof value === 'string' ? new TextEncoder().encode(value) : Array.isArray(value) ? encode(value) : value;
      put(field * 8 + 2);
      put(bytes.length);
      for (const byte of bytes) out.push(byte);
    }
    return new Uint8Array(out);
  }

  // The messages Meet sends, by field number (as found by attendee-labs/attendee):
  //   participant: 1 deviceId, 2 full name, 4 status (1 in the call, 2 green room, 6 left),
  //                7 present on this device, 21 parent deviceId (a shared screen),
  //                29 display name, 34 present on hosts
  //   output:      2 media (1 audio, 2 video), 4 streamId, 6 deviceId, 10.1 disabled (muted)
  //   SyncMeetingSpaceCollections answer: 2.2.2[] participants
  //   collections message: 1[] bodies; body 2.3.2[] outputs, 2.13.1.2[] participants
  function toPerson(message) {
    const deviceId = str(message, 1);
    const fullName = str(message, 2), displayName = str(message, 29);
    if (!deviceId || !(fullName || displayName)) return null;
    return {
      deviceId,
      name: fullName || displayName,
      displayName: displayName || null,
      status: num(message, 4) ?? null,
      me: message.has(7),
      parent: str(message, 21) || null,
      host: message.has(34),
    };
  }
  function toOutput(message) {
    const deviceId = str(message, 6), streamId = str(message, 4), type = num(message, 2);
    if (!deviceId || !streamId || (type !== 1 && type !== 2)) return null;
    return { deviceId, streamId, media: type === 1 ? 'audio' : 'video', disabled: num(sub(message, 10), 1) === 1 };
  }

  /// Participants and outputs in a message, by the known paths; when those find nothing,
  /// by shape anywhere in it (a message with a deviceId, a name and a status), so a new
  /// wrapper around the same messages does not lose them. `via` says which found them.
  function extract(root, kind) {
    const found = { people: [], outputs: [], via: 'path' };
    if (kind === 'rpc') {
      found.people = subs(path(root, 2, 2), 2).map(toPerson).filter(Boolean);
    } else {
      for (const body of subs(root, 1)) {
        const wrapper = sub(body, 2);
        found.outputs.push(...subs(path(wrapper, 3), 2).map(toOutput).filter(Boolean));
        found.people.push(...subs(path(wrapper, 13, 1), 2).map(toPerson).filter(Boolean));
      }
    }
    if (found.people.length || found.outputs.length) return found;
    found.via = 'shape';
    const walk = (message, depth) => {
      if (!message || depth > 8) return;
      const status = num(message, 4);
      if (message.get(1)?.[0] instanceof Uint8Array && (message.has(2) || message.has(29)) && status >= 1 && status <= 10) {
        const person = toPerson(message);
        if (person) { found.people.push(person); return; }
      }
      if (/^\d+$/.test(str(message, 4) || '') && str(message, 6)) {
        const output = toOutput(message);
        if (output) { found.outputs.push(output); return; }
      }
      for (const values of message.values()) {
        for (const value of values) if (value instanceof Uint8Array && value.length > 2) walk(tryParse(value), depth + 1);
      }
    };
    walk(root, 0);
    return found;
  }

  const isGzip = (bytes) => bytes instanceof Uint8Array && bytes[0] === 0x1f && bytes[1] === 0x8b;
  let inflate = null;
  /// A data channel message as protobuf bytes. Meet has sent them compressed whole (zlib, as
  /// attendee found) and, since, as a message whose one field holds them gzipped.
  async function unpack(bytes) {
    if (isGzip(bytes)) return inflate(bytes, 'gzip');
    if (bytes[0] === 0x78) {
      try { return await inflate(bytes); } catch {}
    }
    const root = tryParse(bytes);
    if (root?.size === 1) {
      const [values] = root.values();
      if (values.length === 1 && isGzip(values[0])) return inflate(values[0], 'gzip');
    }
    return bytes;
  }

  // ---------------------------------------------------------------- what Meet says

  const counters = { rpc: {}, rpcPeople: 0, rpcMisses: 0 };
  const channels = new Map(); // label -> { messages, bytes, decoded, useful, errors, samples }
  let probe = null;

  function addPeople(list, source, via) {
    for (const found of list) {
      probe.person({
        id: found.deviceId, name: found.name, displayName: found.displayName, status: found.status,
        present: found.status == null || found.status === 1, me: found.me, host: found.host, parent: found.parent,
      }, source, via);
    }
  }
  function addOutputs(list) {
    for (const found of list) probe.output({ person: found.deviceId, media: found.media, streamId: found.streamId, disabled: found.disabled });
  }

  const RPC = '/$rpc/google.rtc.meetings.v1.';
  function onRpc(url, buffer) {
    const method = url.split('?')[0].split('/').pop();
    counters.rpc[method] = (counters.rpc[method] || 0) + 1;
    if (method !== 'SyncMeetingSpaceCollections') return;
    let bytes = new Uint8Array(buffer);
    if (probe.util.isBase64(bytes)) bytes = probe.util.fromBase64(bytes);
    const found = extract(tryParse(bytes), 'rpc');
    counters.rpcPeople += found.people.length;
    if (found.people.length) addPeople(found.people, 'sync', found.via);
    // most answers only say what changed (a few dozen bytes): a handful is enough to look at
    else if (++counters.rpcMisses <= 5) {
      probe.emit({ type: 'decode-miss', what: method, bytes: bytes.length, sample: probe.util.toBase64(bytes.subarray(0, 2048)) });
    }
  }

  function watchChannel(channel) {
    const label = channel.label;
    if (!channels.has(label)) channels.set(label, { messages: 0, bytes: 0, decoded: 0, useful: 0, errors: 0, samples: 0 });
    const stat = channels.get(label);
    let queue = Promise.resolve();
    channel.addEventListener('message', (event) => {
      stat.messages++;
      const data = event.data;
      queue = queue.then(() => onChannelMessage(label, stat, data)).catch(() => { stat.errors++; });
    });
  }

  async function onChannelMessage(label, stat, data) {
    let bytes = await probe.util.bytesOf(data);
    if (!bytes) return;
    stat.bytes += bytes.length;
    const raw = bytes;
    try { bytes = await unpack(bytes); } catch {}
    if (label !== 'collections') {
      // other channels are not understood yet: a few samples go to the log, to look at
      if (stat.samples < 5) {
        stat.samples++;
        probe.emit({ type: 'sample', label, bytes: bytes.length, data: probe.util.toBase64(bytes.subarray(0, 4096)) });
      }
      return;
    }
    const root = tryParse(bytes);
    if (!root) {
      stat.errors++;
      if (stat.samples < 10) {
        stat.samples++;
        probe.emit({ type: 'decode-miss', what: label, bytes: raw.length, sample: probe.util.toBase64(raw.subarray(0, 2048)) });
      }
      return;
    }
    stat.decoded++;
    const found = extract(root, 'collections');
    if (found.outputs.length) addOutputs(found.outputs);
    if (found.people.length) addPeople(found.people, 'collections', found.via);
    if (found.people.length || found.outputs.length) stat.useful++;
    else if (stat.samples < 10) {
      stat.samples++;
      probe.emit({ type: 'sample', label, bytes: bytes.length, data: probe.util.toBase64(bytes.subarray(0, 4096)) });
    }
  }

  const meetingCode = () => (location.pathname.match(/^\/([a-z]{3,4}-[a-z]{4}-[a-z]{3,4})(?:$|[/?])/) || [])[1] || null;

  probe = core.start({
    service: 'meet',
    label: 'Meet',
    speech: 'streams',
    needs: ['worklet'],
    code: meetingCode,
    where: () => `meet.google.com/${meetingCode() || ''}`,
    isCallPage: () => true,
    /// Meet says where this device is: 2 in the green room (where Meet is already
    /// connected), 1 in the call, anything else after it.
    joined() {
      const self = probe.me();
      if (!self || self.status == null) return 'unknown';
      return self.status === 1 ? 'joined' : self.status === 2 ? 'waiting' : 'left';
    },
    checks({ calling, sinceCall }) {
      const collections = channels.get('collections');
      if (!collections) return [{ id: 'channel', label: 'Meet\'s updates', state: calling && sinceCall > 20000 ? 'fail' : 'wait', detail: calling ? 'no "collections" channel yet' : 'not in a call' }];
      return [{ id: 'channel', label: 'Meet\'s updates', state: collections.errors > collections.decoded ? 'fail' : collections.useful ? 'ok' : 'wait',
        detail: `${collections.messages} messages, ${collections.useful} with participants or streams${collections.errors ? `, ${collections.errors} unreadable` : ''}` }];
    },
    status: () => ({ rpc: counters.rpc, channels: Object.fromEntries(channels) }),
    /// The decoder on messages made here in Meet's shape.
    async selfTest() {
      const person = [[1, 'spaces/test/devices/1'], [2, 'Test Person'], [4, 1], [7, 'x'], [29, 'Test']];
      const rpc = extract(parse(encode([[2, [[2, [[1, [[1, 7]]], [2, person]]]]]])), 'rpc');
      if (rpc.people[0]?.name !== 'Test Person' || !rpc.people[0].me) throw new Error('participants');
      const output = [[2, 1], [4, '4242'], [6, 'spaces/test/devices/2'], [10, [[1, 1]]]];
      const plain = encode([[1, [[2, [[3, [[2, output]]], [13, [[1, [[2, person]]]]]]]]]]);
      const collections = extract(parse(await unpack(await probe.util.deflate(plain))), 'collections');
      if (collections.outputs[0]?.streamId !== '4242' || !collections.outputs[0].disabled || collections.people.length !== 1) throw new Error('collections');
      const inGzip = extract(parse(await unpack(encode([[2, await probe.util.deflate(plain, 'gzip')]]))), 'collections');
      if (inGzip.outputs[0]?.streamId !== '4242' || inGzip.people.length !== 1) throw new Error('collections in gzip');
      const wrapped = extract(parse(encode([[5, [[9, [[3, person]]]]]])), 'rpc');
      if (wrapped.via !== 'shape' || wrapped.people.length !== 1) throw new Error('shape search');
    },
  });
  if (!probe) return;
  inflate = probe.util.inflate;
  probe.watchResponses((url) => url.includes(RPC), onRpc);
  probe.watchChannels(watchChannel);
})();
