// The extension's background: keeps each call tab's latest status for the popup and the
// toolbar badge, and passes the calls' events and screenshots to the Agentic Context app
// through native messaging (the app registers itself as the host when it starts). A tab
// can have several frames that report (Telemost's call runs in a frame of its own): the
// one in a call speaks for the tab.
const HOST = 'dev.kcrz.agentic_context';

const tabs = new Map(); // tabId -> { frames: { frameId: { status, at } }, status, at, title, shot }

/// The frame that speaks for a tab: one in a call, else the latest that is not idle.
function choose(frames) {
  const now = Date.now();
  const live = Object.values(frames).filter((frame) => now - frame.at < 5000);
  return live.find((frame) => frame.status.session)
    || live.filter((frame) => frame.status.overall !== 'idle').sort((a, b) => b.at - a.at)[0]
    || live.sort((a, b) => b.at - a.at)[0] || null;
}
const host = { state: 'idle', error: null, app: null, folder: null, sent: 0, shots: 0, lastTry: 0 };
const queue = [];
let port = null;

function connect() {
  if (port || Date.now() - host.lastTry < 5000) return;
  host.lastTry = Date.now();
  try {
    port = chrome.runtime.connectNative(HOST);
  } catch (error) {
    host.state = 'missing';
    host.error = String(error?.message || error);
    return;
  }
  host.state = 'connecting';
  port.onMessage.addListener((message) => {
    if (message.type === 'hello') {
      host.state = 'ok';
      host.error = null;
      host.app = message.app;
      host.folder = message.folder;
    } else if (message.type === 'saved') {
      host.shots++;
    } else if (message.type === 'error') {
      host.error = message.message;
    }
  });
  port.onDisconnect.addListener(() => {
    const reason = chrome.runtime.lastError?.message || 'the app closed the connection';
    host.state = /not found|forbidden/i.test(reason) ? 'missing' : 'down';
    host.error = reason;
    port = null;
  });
  port.postMessage({ type: 'hello', extension: chrome.runtime.getManifest().version, browser: navigator.userAgent });
  while (queue.length && port) post(queue.shift());
}

function post(message) {
  try {
    port.postMessage(message);
    host.sent++;
  } catch (error) {
    host.state = 'down';
    host.error = String(error?.message || error);
    port = null;
    queue.unshift(message);
  }
}

function toApp(message) {
  if (!port) {
    queue.push(message);
    // a screenshot is large: keep the events, drop the oldest pictures first
    while (queue.length > 3000) {
      const shot = queue.findIndex((m) => m.type === 'shot');
      queue.splice(shot >= 0 ? shot : 0, 1);
    }
    connect();
    return;
  }
  post(message);
}

const BADGE = {
  ok: { text: '●', color: '#1e8e3e' },
  partial: { text: '◐', color: '#b06000' },
  fallback: { text: '!', color: '#c5221f' },
  wait: { text: '…', color: '#5f6368' },
  idle: { text: '', color: '#5f6368' },
};

chrome.runtime.onMessage.addListener((message, sender, reply) => {
  if (message.kind === 'popup') {
    reply({
      host,
      queued: queue.length,
      tabs: [...tabs.entries()].map(([id, { frames, ...tab }]) => ({ id, ...tab })),
    });
    return;
  }
  const tabId = sender.tab?.id;
  if (tabId == null) return;
  if (message.kind === 'status') {
    const tab = tabs.get(tabId) || { frames: {} };
    const previous = tab.status?.overall;
    const frames = { ...tab.frames, [sender.frameId ?? 0]: { status: message.status, at: Date.now() } };
    const chosen = choose(frames);
    tabs.set(tabId, { ...tab, frames, status: chosen?.status ?? message.status, at: Date.now(), title: sender.tab.title });
    const overall = chosen?.status.overall ?? message.status.overall;
    if (previous !== overall) {
      const badge = BADGE[overall] || BADGE.idle;
      chrome.action.setBadgeText({ tabId, text: badge.text });
      chrome.action.setBadgeBackgroundColor({ tabId, color: badge.color });
    }
    if (message.status.session) connect();
  } else if (message.kind === 'event') {
    if (message.event?.type === 'flush') ended.add(message.session?.id);
    toApp({ type: 'event', session: message.session, event: message.event });
  } else if (message.kind === 'shot') {
    const tab = tabs.get(tabId) || {};
    const { jpeg, ...about } = message.shot;
    tabs.set(tabId, { ...tab, shot: { ...about, image: `data:image/jpeg;base64,${jpeg}` } });
    toApp({ type: 'shot', session: message.session, shot: message.shot });
  }
});

/// A page can go away in a call without its last words reaching here (a reload, a closed
/// tab): the app is told the call ended, at the last status it sent.
const ended = new Set(); // sessions whose end reached the app
function closeStale(onlyTab) {
  const now = Date.now();
  for (const [tabId, tab] of tabs) {
    for (const [frameId, frame] of Object.entries(tab.frames || {})) {
      const id = frame.status.session;
      if (!id || ended.has(id) || (onlyTab !== tabId && now - frame.at < 15000)) continue;
      const session = { id, service: frame.status.service, code: frame.status.code, started: frame.status.started };
      toApp({ type: 'event', session, event: { type: 'end', reason: 'the page went away', t: frame.at } });
      toApp({ type: 'event', session, event: { type: 'flush', t: now } });
      ended.add(id);
      delete tab.frames[frameId];
    }
  }
}
setInterval(closeStale, 5000);

chrome.tabs.onRemoved.addListener((tabId) => {
  closeStale(tabId);
  tabs.delete(tabId);
});
