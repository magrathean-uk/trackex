// Standalone design specimens. Dates, counts and clipped paths below are fixtures.
const icon = (name, size = '') =>
  `<svg aria-hidden="true" class="i ${size}"><use href="#i-${name}"/></svg>`;

const specimens = {
  map: ['Map', 'All-time history. The speed ramp is always on.'],
  badge: ['Map', 'Same camera and routes. Open badged Settings to find the cause.'],
  days: ['Days', 'Scroll the list for earlier months. Records cover all recorded days.'],
  empty: ['Days', 'The hub has returned an empty history.'],
  offline: ['Days', 'Known disconnection. The saved summary and day rows remain readable.'],
  unreachable: ['Days', 'The hub could not be reached and this iPhone has no saved days.'],
  loading: ['Days', 'First read. Counts and records appear when the history is available.'],
  settings: ['Settings', 'Scroll for Data, Units, Advanced and About.'],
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
    segments: [['M8 39L14 32L19 29L24 21L33 20', 4], ['M37 17L42 11', 2]] },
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

function settingRow(label, glyph, value = '', link = true, tint = '') {
  return `<div class="setting-row"><span class="icon-column"><span class="tile ${tint}">${icon(glyph)}</span></span>
    <div class="row-copy t-rowTitle"><span>${label}</span><span class="setting-value t-label">${value}</span></div>
    ${link ? icon(link === 'picker' ? 'chev-down' : 'chev-r', 'sm') : ''}</div>`;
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
  const groups = [
    ['Tracking', [['Watch', 'watch', 'Armed · 09:32'], ['Zones', 'zones', '2 zones'], ['Stop alerts', 'bell', 'Allowed']]],
    ['Sync and hub', [['Waiting', 'up-circle', '0 points', false], ['Held back', 'warn', stop ? '3 points' : '0 points', false, stop ? 'fault' : ''],
      ['Deletions', 'trash', '0 pending', false], ['Last upload', 'clock', '09:36', false],
      ['Hub', 'link', 'Paired until 24 Dec'], ['Upload details', stop ? 'warn' : 'check-circle',
        stop ? '3 points held back' : 'Everything is on the hub', true, stop ? 'fault' : 'healthy']]],
    ['Data', [['Import Health', 'heart'], ['Import GPX', 'import'], ['Export GPX', 'share'], ['Delete a day', 'trash', '', true, 'neutral']]],
    ['Units', [['Distance units', 'ruler', 'System', 'picker']]],
    ['Advanced', [['Diagnostics', 'chart']]],
    ['About', [['Build', 'number', '13', false], ['Licences', 'doc'], ['About the map', 'map']]]
  ];
  return card + groups.map(([heading, rows]) => `<section><h3 class="t-cardTitle">${heading}</h3>
    <div class="group">${rows.map(row => settingRow(...row)).join('')}</div></section>`).join('');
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
  document.querySelector('#device').classList.toggle('ax5', state === 'ax5');
  const scene = document.querySelector('#scene');
  if (tab === 'Map') {
    scene.innerHTML = '<canvas class="map" data-mode="speed" aria-label="All-time route map"></canvas><span class="map-credit t-stripLabel">Maps · Legal</span>';
    Trackex.renderAll();
  } else {
    scene.innerHTML = `<section tabindex="0" class="list-window" aria-label="${tab}">
      <h2 class="t-pageTitle">${tab}</h2>${tab === 'Days' ? daysBody(state) : settingsBody(state)}</section>`;
  }
  const destinations = [['Map', 'map', badged ? 'badge' : 'map'], ['Days', 'calendar', badged ? 'days-badge' : 'days'],
    ['Settings', 'gear', badged ? 'stopped' : 'settings']];
  document.querySelector('#tabs').innerHTML = destinations.map(([title, glyph, dest]) => {
    const badge = title === 'Settings' && badged;
    return `<a href="#${dest}" ${tab === title ? 'aria-current="page"' : ''} ${badge ? 'aria-label="Settings, tracking stopped"' : ''}>
      <span class="tab-symbol">${icon(glyph, 'lg')}${badge ? '<span class="badge t-caption" aria-hidden="true">1</span>' : ''}</span>
      <span class="t-caption">${title}</span></a>`;
  }).join('');
}
document.addEventListener('DOMContentLoaded', renderSpecimen);
window.addEventListener('hashchange', renderSpecimen);
