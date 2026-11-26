// Standalone design specimens. Dates, counts and clipped paths below are fixtures.
const icon = (name, size = '') =>
  `<svg aria-hidden="true" class="i ${size}"><use href="#i-${name}"/></svg>`;

const specimens = {
  map: ['Map', 'Tap Route speed to read the five bands.'],
  badge: ['Map', 'Same camera and routes. Open badged Settings to find the cause.'],
  key: ['Map', 'Expanded key. Tap the heading to collapse it.'],
  miles: ['Map', 'UK system units. Boundaries are rounded for display.'],
  'key-ax5': ['Map', 'AX5 and Reduce Transparency. Scroll the key to read each band.'],
  unpaired: ['Map', 'Set up later opens Map with a way back to pairing.'],
  sample: ['Map', 'Fictional history. Settings offers Connect your own hub.'],
  'sample-days': ['Days', 'Fictional dates and routes from sample data.'],
  'sample-settings': ['Settings', 'Leave sample history and return to hub setup.'],
  choose: ['Settings', 'Choosing a date opens Day. Deletion requires separate confirmation.'],
  export: ['Settings', 'The same index serves the export chooser.'],
  watch: ['Settings', 'The last report is the last state update. Any inbound contact updates Last heard from watch.'],
  days: ['Days', 'Scroll the list for earlier months. Records cover all recorded days.'],
  empty: ['Days', 'The hub has returned an empty history.'],
  offline: ['Days', 'Known disconnection. The saved summary and day rows remain readable.'],
  unreachable: ['Days', 'The hub could not be reached and this iPhone has no saved days.'],
  loading: ['Days', 'First read. Counts and records appear when the history is available.'],
  settings: ['Settings', 'Scroll for Data and About.'],
  sleeping: ['Settings', 'A zone sleep is healthy. Recording resumes on exit.'],
  stopped: ['Settings', 'Location access needs attention. Scroll for the independent held-back upload.'],
  ax5: ['Settings', 'AX5 specimen. Scroll through the wrapped cause, full-width Fix and stacked row values.']
};

// Each path is one visible fragment in a synthetic local drawing space.
const days = [
  { date: 'Tuesday 24 November', month: 'November 2026', km: 18.4, duration: '47 min', speed: 38,
    segments: [['M8 37L14 33L20 35L24 29L20 24', 2], ['M23 20L29 14L35 17L43 11', 3]] },
  { date: 'Monday 23 November', month: 'November 2026', km: 32.6, duration: '1 h 12 min', speed: 62,
    segments: [['M9 33L16 29L20 34L28 28L37 30L44 22', 3], ['M39 17L33 11L24 14', 1]] },
  { date: 'Friday 30 October', month: 'October 2026', km: 47.8, duration: '1 h 8 min', speed: 86,
    segments: [['M8 39L14 32L19 29L24 21L33 20', 3], ['M37 17L42 11', 2]] },
  { date: 'Thursday 29 October', month: 'October 2026', km: 12.3, duration: '55 min', speed: 24,
    segments: [['M8 24L14 16L23 18L27 28L33 25L37 35L44 32', 2]] },
  { date: 'Wednesday 28 October', month: 'October 2026', km: 6.9, duration: '1 h 4 min', speed: 12,
    segments: [['M13 37L17 29L14 20L20 13L31 17L36 25L32 34L26 36', 1]] }
];

function dayRow(day) {
  const path = day.segments.map(([d, band]) =>
    `<path d="${d}" fill="none" stroke="var(--speedRamp${band})" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/>`).join('');
  return `<div class="day-row"><svg class="thumb" aria-hidden="true" viewBox="0 0 52 52">${path}</svg>
    <div class="day-copy"><span class="t-cardTitle">${day.date}</span>
    <div class="day-metrics t-caption"><span>${day.km} km</span><span>${day.duration}</span><span>Max ${day.speed} km/h</span></div></div>
    ${icon('chev-r', 'sm')}</div>`;
}

function summary() {
  const total = (title, rows) => `<div><span class="t-label c-secondary">${title}</span>
    <strong class="t-metricValue">${rows.reduce((sum, day) => sum + day.km, 0).toFixed(1)} km</strong>
    <span class="t-caption c-secondary">${rows.length} days</span></div>`;
  const record = (label, value, date = '') => `<div class="record t-label"><span class="c-secondary">${label}</span>
    <span>${value} <small class="t-caption c-secondary">${date}</small></span></div>`;
  return `<section class="summary-card" aria-label="Summary"><div class="period-totals">
    ${total('This month', days.filter(day => day.month === 'November 2026'))}${total('This year', days)}</div>
    <h3 class="record-title t-cardTitle">Records</h3>${record('Longest day', '47.8 km', '30 Oct')}
    ${record('Fastest', '86 km/h', '30 Oct')}${record('Most days in a row', '3 days')}</section>`;
}

function daysBody(state) {
  const messages = {
    empty: ['calendar', 'No days yet', 'Recorded days will appear here.'],
    loading: ['sync', 'Loading days', ''],
    unreachable: ['wifi-slash', 'Hub unreachable', 'Days could not be loaded.']
  };
  if (messages[state]) {
    const [glyph, title, body] = messages[state];
    return `<div class="message">${icon(glyph, 'lg')}<h3 class="t-section">${title}</h3>
      <p class="t-bodyText c-secondary">${body}</p>${state === 'unreachable' ? '<span class="retry t-label">Try again</span>' : ''}</div>`;
  }
  const saved = state === 'offline' ? `<section class="saved-note"><div class="state-title t-cardTitle">
    <span class="c-pending">${icon('wifi-slash')}</span>Offline</div>
    <p class="t-footnote c-secondary">Showing saved days · Updated 09:18</p></section>` : '';
  const months = [...new Set(days.map(day => day.month))];
  return saved + summary() + months.map(month => `<section><h3 class="t-cardTitle">${month}</h3>
    <div class="group">${days.filter(day => day.month === month).map(dayRow).join('')}</div></section>`).join('');
}

const rowLinks = { Watch: '#watch', Licences: 'licences.html', 'Delete a day': '#choose', 'Export GPX': '#export',
  'Connect your own hub': 'onboarding.html#setup' };

function settingRow(label, glyph, value = '', link = true, tint = '') {
  const dest = rowLinks[label];
  const tag = dest ? 'a' : 'div';
  return `<${tag} class="setting-row" ${dest ? `href="${dest}"` : ''}><span class="icon-column"><span class="tile ${tint}">${icon(glyph)}</span></span>
    <div class="row-copy t-rowTitle"><span>${label}</span><span class="setting-value t-label">${value}</span></div>
    ${link ? icon('chev-r', 'sm') : ''}</${tag}>`;
}

function settingsBody(state) {
  const stop = state === 'stopped' || state === 'ax5';
  const sleep = state === 'sleeping';
  const [stateGlyph, stateTitle, cause, tone] = stop
    ? ['loc-slash', 'Stopped', 'Location is set to While Using', 'c-error']
    : sleep ? ['moon', 'Sleeping in a zone', 'Recording resumes when you leave.', 'c-accent']
            : ['loc-fill', 'Recording', 'Location tracking is on.', 'c-ok'];
  const card = `<section class="tracking-card"><span class="${tone}">${icon(stateGlyph, 'lg')}</span>
    <div class="track-copy"><h3 class="t-section">${stateTitle}</h3><p class="t-footnote">${cause}</p></div>
    ${stop ? '<span class="fix-label t-cardTitle">Fix</span>' : ''}</section>`;
  if (state === 'sample-settings') {
    return `<section class="tracking-card">${icon('map','lg')}<div class="track-copy"><h3 class="t-section">Sample data</h3>
      <p class="t-footnote">Explore fictional routes. Recording and uploads are off.</p></div></section>
      <section><h3 class="t-cardTitle">Hub</h3><div class="group">${settingRow('Connect your own hub', 'hub')}</div></section>
      <section><h3 class="t-cardTitle">About</h3><div class="group">${settingRow('Licences','doc')}</div></section>`;
  }
  const groups = [
    ['Tracking', [['Watch', 'watch', 'Armed'], ['Zones', 'zones', '2 zones'], ...(stop ? [['Stop alerts', 'bell-slash', 'Off']] : sleep ? [['Stop alerts', 'bell', 'Not requested']] : [])]],
    ['Sync and hub', [['Waiting', 'up-circle', '0 points', false], ['Held back', 'warn', stop ? '3 points' : '0 points', false, stop ? 'fault' : ''],
      ['Deletions', 'trash', '0 pending', false], ['Last upload', 'clock', '09:36', false],
      ['Hub', 'link', 'Paired until 24 Dec'], ['Upload details', stop ? 'warn' : 'check-circle',
        stop ? 'Held back' : 'Up to date', true, stop ? 'fault' : 'healthy']]],
    ['Data', [['Import Health', 'heart'], ['Import GPX', 'import'], ['Export GPX', 'share'], ['Delete a day', 'trash', '', true, 'neutral']]],
    ['About', [['Build', 'number', '1.0', false], ['Licences', 'doc'], ['Privacy', 'lock'], ['Support', 'link'], ['Source code', 'doc']]]
  ];
  return card + groups.map(([heading, rows]) => `<section><h3 class="t-cardTitle">${heading}</h3>
    <div class="group">${rows.map(row => settingRow(...row)).join('')}</div></section>`).join('');
}

function speedKey(state) {
  const miles = state === 'miles';
  const expanded = ['key', 'key-ax5', 'miles'].includes(state);
  return `<details class="map-key floating" ${expanded ? 'open' : ''}>
    <summary aria-label="Route speed, ${miles ? 'miles' : 'kilometres'} per hour">
      <span class="key-heading t-mapPill">Route speed <small class="t-caption">${miles ? 'mph' : 'km/h'}</small>${icon('chev-up', 'sm')}</span>
      ${Trackex.scale(miles)}
    </summary><div class="key-scroll"><p class="t-footnote c-secondary">Typical speeds</p>${Trackex.bandList(miles)}
      <div class="key-row t-label"><b class="unknown-line"></b>No speed recorded</div>
      <p class="t-footnote c-secondary">Brighter routes have more visits.</p></div></details>`;
}

function chooser(state) {
  return `<a class="back-link t-label" href="#settings">${icon('chev-l')} Settings</a>
    <h2 class="t-pageTitle">${state === 'choose' ? 'Delete' : 'Export'} a day</h2>` +
    [...new Set(days.map(day => day.month))].map(month => `<h3 class="t-cardTitle">${month}</h3><div class="group">` +
      days.filter(day => day.month === month).map(day => {
        const params = new URLSearchParams({ from:state, date:day.date+' 2026', km:day.km, duration:day.duration, max:day.speed });
        return `<a href="day.html?${params}#details" class="choose-row t-rowTitle">
        <span>${day.date}</span><span class="t-label">${day.km} km</span>${icon('chev-r','sm')}</a>`;
      }).join('') + '</div>').join('');
}

function renderSpecimen() {
  const key = location.hash.slice(1);
  const state = Object.hasOwn(specimens, key) ? key : key === 'days-badge' ? 'days' : 'map';
  const [tab, caption] = specimens[state];
  const badged = ['badge', 'stopped', 'ax5', 'days-badge'].includes(key);
  document.querySelectorAll('.states a').forEach(a => {
    if (a.hash === '#' + state) a.setAttribute('aria-current', 'true');
    else a.removeAttribute('aria-current');
  });
  document.querySelector('#caption').textContent = caption;
  document.querySelector('#device').classList.toggle('ax5', state === 'ax5' || state === 'key-ax5');
  const scene = document.querySelector('#scene');
  if (tab === 'Map') {
    scene.innerHTML = `<canvas class="map" data-mode="speed" data-period="${state === 'unpaired' ? 'none' : 'all'}" aria-label="All-time route map"></canvas><span class="map-credit t-stripLabel">Maps · Legal</span>${speedKey(state)}
      ${state === 'sample' ? '<div class="sample-chip t-caption">Sample data</div>' : ''}
      ${state === 'unpaired' ? '<div class="pair-card group"><h3 class="t-cardTitle">Pair with your hub</h3><p class="t-label">Connect to see your history here.</p><a href="onboarding.html#setup">Set up hub</a></div>' : ''}`;
    Trackex.renderAll();
  } else if (['choose', 'export', 'watch'].includes(state)) {
    const watch = state === 'watch';
    scene.innerHTML = `<section class="list-window">${watch ? `<a class="back-link" href="#settings">${icon('chev-l')} Settings</a>
      <h2 class="t-pageTitle">Watch</h2><div class="group">${settingRow('State','watch','Armed',false)}
      ${settingRow('Last report','clock','Yesterday, 17:21',false)}${settingRow('Last heard from watch','link','09:32',false)}
      ${settingRow('Sent, not yet saved','up-circle','0 groups',false)}</div>` : chooser(state)}</section>`;
  } else {
    scene.innerHTML = `<section tabindex="0" class="list-window" aria-label="${tab}">
      <h2 class="t-pageTitle">${tab}</h2>${tab === 'Days' ? daysBody(state) : settingsBody(state)}</section>`;
  }
  const destinations = [['Map', 'map', state.startsWith('sample') ? 'sample' : badged ? 'badge' : 'map'], ['Days', 'calendar', state.startsWith('sample') ? 'sample-days' : badged ? 'days-badge' : 'days'],
    ['Settings', 'gear', state.startsWith('sample') ? 'sample-settings' : badged ? 'stopped' : 'settings']];
  document.querySelector('#tabs').innerHTML = destinations.map(([title, glyph, dest]) => {
    const badge = title === 'Settings' && badged;
    return `<a href="#${dest}" ${tab === title ? 'aria-current="page"' : ''} ${badge ? 'aria-label="Settings, tracking stopped"' : ''}>
      <span class="tab-symbol">${icon(glyph, 'lg')}${badge ? '<span class="badge t-caption" aria-hidden="true">1</span>' : ''}</span>
      <span class="t-caption">${title}</span></a>`;
  }).join('');
}
document.addEventListener('DOMContentLoaded', renderSpecimen);
window.addEventListener('hashchange', renderSpecimen);
