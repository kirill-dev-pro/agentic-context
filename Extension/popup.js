// The popup: the status of the call tab in front (or of the call tabs open elsewhere),
// refreshed twice a second while it is open.
const OVERALL = {
  ok: 'Names work',
  partial: 'Some names',
  fallback: 'Falls back to Others',
  wait: 'Listening…',
  idle: 'Not in a call',
};
const HOST = {
  ok: 'connected',
  connecting: 'connecting…',
  idle: 'not needed yet',
  missing: 'not found: start Agentic Context once, it registers itself',
  down: 'not running',
};

const element = (tag, attributes = {}, ...children) => {
  const node = document.createElement(tag);
  for (const [key, value] of Object.entries(attributes)) {
    if (key === 'class') node.className = value;
    else node.setAttribute(key, value);
  }
  for (const child of children.flat()) if (child != null) node.append(child);
  return node;
};
const clock = (ms) => {
  const seconds = Math.round(ms / 1000);
  return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, '0')}`;
};
const dotState = (state) => (state === 'ok' ? 'ok' : state === 'warn' ? 'warn' : state === 'fail' ? 'fail' : '');

async function render() {
  const [active] = await chrome.tabs.query({ active: true, currentWindow: true });
  const state = await chrome.runtime.sendMessage({ kind: 'popup' });
  const main = document.getElementById('main');
  const overall = document.getElementById('overall');
  const where = document.getElementById('where');
  main.replaceChildren();

  const callTabs = state.tabs.filter((tab) => tab.status);
  const tab = callTabs.find((candidate) => candidate.id === active?.id)
    || callTabs.find((candidate) => candidate.status.session)
    || callTabs[0];
  const status = tab?.status;

  overall.className = `pill ${status?.overall || 'idle'}`;
  overall.textContent = OVERALL[status?.overall] || OVERALL.idle;
  where.textContent = status
    ? `${status.where || status.label || ''}${tab.id === active?.id ? '' : ' (another tab)'}`
    : 'Open a call in Google Meet, Yandex Telemost or Microsoft Teams in this browser.';

  if (status) {
    const people = status.people || [];
    main.append(element('section', {},
      element('h2', {}, `In the call (${people.length})`),
      people.length
        ? people.map((person) => element('div', { class: `person${person.speaking ? ' speaking' : ''}` },
            element('span', { class: 'bars' }, element('i'), element('i'), element('i')),
            element('span', { class: 'name' }, person.name),
            person.me ? element('span', { class: 'tag' }, 'you') : null,
            person.host ? element('span', { class: 'tag' }, 'host') : null,
            person.sharing ? element('span', { class: 'tag' }, 'sharing') : null,
            element('span', { class: 'time' }, person.me ? '' : clock(person.talk))))
        : element('div', { class: 'empty' }, 'Nobody yet.'),
      status.unnamed?.length ? element('div', { class: 'row' }, element('span', { class: 'detail' }, `Speaking without a name: ${status.unnamed.join(', ')}`)) : null));

    main.append(element('section', {},
      element('h2', {}, 'Checks'),
      status.checks.map((check) => element('div', { class: 'row' },
        element('span', { class: `dot ${dotState(check.state)}` }),
        element('span', { class: 'label' }, check.label),
        element('span', { class: 'detail' }, check.detail)))));

    if (tab.shot) {
      main.append(element('section', {},
        element('h2', {}, `Last screenshot, ${new Date(tab.shot.t).toLocaleTimeString()}`),
        element('div', { class: 'detail' }, `${tab.shot.presenter || 'Someone'} sharing, ${tab.shot.width}×${tab.shot.height}, ${tab.shot.via}`),
        element('img', { src: tab.shot.image, alt: 'The shared screen' })));
    }
  }

  const others = callTabs.filter((candidate) => candidate !== tab && candidate.status.session);
  if (others.length) {
    main.append(element('section', {},
      element('h2', {}, 'Other call tabs'),
      others.map((other) => element('div', { class: 'row' },
        element('span', { class: `dot ${dotState(other.status.overall === 'ok' ? 'ok' : other.status.overall === 'fallback' ? 'fail' : 'warn')}` }),
        element('span', { class: 'detail' }, `${other.status.label || ''} ${other.status.code || other.title}: ${OVERALL[other.status.overall] || ''}`.trim())))));
  }

  const host = state.host;
  main.append(element('section', {},
    element('h2', {}, 'Agentic Context app'),
    element('div', { class: 'row' },
      element('span', { class: `dot ${host.state === 'ok' ? 'ok' : host.state === 'idle' || host.state === 'connecting' ? '' : 'fail'}` }),
      element('span', { class: 'detail' },
        `${HOST[host.state] || host.state}${host.app ? ` (app ${host.app})` : ''}${host.state === 'ok' ? `, ${host.sent} messages, ${host.shots} screenshots saved` : ''}${state.queued ? `, ${state.queued} waiting` : ''}`)),
    host.folder ? element('div', { class: 'row' }, element('code', {}, host.folder)) : null,
    host.error && host.state !== 'ok' ? element('div', { class: 'row' }, element('span', { class: 'detail' }, host.error)) : null));
}

render();
setInterval(render, 500);
