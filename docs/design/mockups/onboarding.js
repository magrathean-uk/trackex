// Archived walkthrough: the page order and install text no longer follow the app (see onboarding.html).
// Each hash is a reviewable state. No hardware, network or Health access.
const glyph = (name, tone = '') => `<svg class="i ${tone}" aria-hidden="true"><use href="#i-${name}"/></svg>`;
const group = (...rows) => `<div class="group">${rows.join('')}</div>`;
const fact = (icon, title, body = '', tone = '') => `<div class="fact">${glyph(icon, tone)}<div class="t-cardTitle">${title}
  ${body ? `<small class="t-footnote">${body}</small>` : ''}</div></div>`;
const action = (title, href) => [title, href];
const next = href => action('Continue', href);
const later = action('Set up later', '#later-places');
const sample = action('Try with sample data', 'tabs.html#sample');
const note = text => `<div class="fixture-note t-label">${text}</div>`;
const install = (title, instruction) => `<div class="fact"><div class="t-cardTitle">${title}<small class="t-code">${instruction}</small></div>
  <button type="button" class="t-footnote" data-copy="${instruction}" aria-label="Copy ${title} instructions">Copy</button></div>`;
const stages = (failed = false) => group(fact('check-circle', 'History read', '', 'good'),
  failed ? fact('warn', 'Health import paused', 'You can retry in Settings > Import Health.', 'bad') :
    fact('sync', 'Importing Health routes', '12 of 40 workouts', 'good'),
  fact('clock', 'Send waiting points', 'Queued', 'pending'), fact('clock', 'Refresh map tiles', 'Queued', 'pending'));
const testing = (failed = -1, message = '') => group(...['Hub reachable · fingerprint matches', 'Pairing accepted', 'History readable'].map((title, i) => {
  if (i === failed) return fact('warn', title.split(' · ')[0], message, 'bad');
  if (failed >= 0 && i > failed) return fact('clock', title, 'Waiting', 'pending');
  return fact('check-circle', title, '', 'good');
}));

// Page, back destination, hero, title, introduction, content, pinned actions.
const pages = {
  welcome: [1, null, 'brand', 'Welcome to Trackex', 'See where you have been, from the streets you walk to the roads you travel.',
    group(fact('map','A map of your routes'), fact('speed','Distance and speed by day'), fact('hub','History on your own hub')),
    action('Get started','#tracking'), sample],
  tracking: [2,'welcome','loc-fill','Track your movement','Trackex records your location and speed as you move, even with your iPhone locked.',
    group(fact('loc','Background location','Choose While Using first, then Always. Keep Precise Location on.'),
      fact('watch','Apple Watch','Your watch can record when you leave your phone behind.'),
      fact('heart','Apple Health','You can import routes from past workouts later.')),
    action('Allow location','#privacy'), action('Continue anyway','#privacy')],
  location: [2,'welcome','loc','Allow background tracking','Location is set to While Using. In Settings, choose Always and turn on Precise Location.',
    note('You can explore your map with your current settings.'), action('Open Settings','#privacy'),action('Continue anyway','#privacy')],
  privacy: [3,'tracking','lock','Your history is yours','Your iPhone sends route history to a hub that you run. Only you choose where it lives.',
    group(fact('hub','Your own storage','Trackex has no account to create. Anonymous crash reports and usage counts go to Magrathean, never your location or routes.'),fact('zones','Places to leave out','Exclude places such as home before importing.'),
      fact('lock','Zone backup','Your zone circles can sync through iCloud Keychain.')),next('#setup')],
  setup: [4,'privacy','hub','Set up your hub','Start on a computer on the same network as your iPhone.',
    '<h3 class="t-cardTitle">1. Install Trackex Hub</h3>' + group(install('Mac','Install and open Trackex Hub.app'),install('Linux','Install the Debian package')) +
    '<a class="inline-action t-label" href="#guide">Hub setup guide</a><h3 class="t-cardTitle">2. Create an invitation</h3>' +
    group(install('Mac menu bar','Pair a phone'),install('Linux terminal','trackex-hub invite --qr')),
    action('My invitation is ready','#scan'),later],
  guide: [4,'setup','doc','Hub setup guide','Choose the install route for your computer.',
    group(fact('hub','macOS','Open the downloaded disk image, move Trackex Hub to Applications and open it. Start the hub from its menu.'),
    fact('hub','Linux','Install the Debian package or follow the container instructions in the hub guide. Start the configured service.'),
    fact('link','Away from home','Use your private Tailscale or WireGuard connection to reach the hub.')),action('Back to setup','#setup')],
  scan: [5,'setup','qr','Connect to your hub','Point the camera at the invitation shown on your hub.',
    '<a class="finder" href="#confirm" aria-label="Preview a scanned invitation">'+glyph('qr')+'</a><div class="fallbacks"><a class="inline-action t-label" href="#confirm">Paste invitation</a><a class="inline-action t-label" href="#confirm">Choose photo</a></div>',
    action('Scan QR code','#confirm'),later],
  confirm: [5,'scan','link','Confirm your hub','Compare the host and the start of its certificate fingerprint with your hub.',
    group(fact('hub','hub.example','Host'),fact('lock','6B 2F 91 C4 …','Certificate fingerprint')),action('Pair with this hub','#test'),later],
  expired: [5,'setup','clock','Invitation expired','Create a new invitation on your hub and scan its QR code.', '',action('Scan new invitation','#scan'),later],
  paired: [5,'setup','check-circle','Already paired','This iPhone is paired with hub.example. Continue to check the connection.',
    group(fact('lock','6B 2F 91 C4 …','Certificate fingerprint')),next('#test')],
  test: [6,'paired','check-circle','Connection test','Your iPhone can read history from hub.example.',testing(),next('#places')],
  pin: [6,null,'lock','Certificate changed','The fingerprint differs from the one you confirmed.',testing(0,'Fingerprint mismatch'),action('Back to pairing','#scan')],
  network: [6,'paired','wifi-slash','Local Network is off','Allow Trackex in Settings > Privacy & Security > Local Network, then try again.',testing(0,'Local Network access denied'),action('Try again','#test')],
  offline: [6,'paired','wifi-slash','Hub unreachable','Check that the hub is awake and this iPhone can reach its network.',testing(0,'No response from hub'),action('Try again','#test')],
  rejected: [6,'paired','warn','Pairing was rejected','Create a new invitation on your hub.',testing(1,'Pairing expired or revoked'),action('Back to pairing','#scan')],
  read: [6,'paired','warn','History unavailable','The hub responded but could not open your history.',testing(2,'History read failed'),action('Try again','#test')],
  places: [7,'test','zones','Places to leave out','Choose places such as home or work before you import. Points inside those zones are left out.',
    group(fact('zones','Excluded zones','Restore your saved zones or add one on the map.')),action('Choose places','#zones'),action('Start without zones','#health')],
  zones: [7,'places','zones','Your excluded places','Review the zones to use for this import.',
    group(fact('zones','Home','150 m')),action('Done adding zones','#health')],
  health: [7,'places','heart','Import from Health','Add workout routes you already have in Apple Health to your map.',
    group(fact('heart','Workout routes','Choose which Health data Trackex can read.'),fact('zones','Excluded places stay hidden','Zone exclusions also apply to imported routes.')),
    action('Allow Health and import','#loading'),action('Skip for now','#loading-no-health')],
  loading: [8,null,'sync','Preparing your map','You can keep using Trackex while the rest of your history arrives.',
    stages()+'<p class="t-caption c-secondary">Elapsed 00:24</p><progress value="12" max="40" aria-label="Workouts imported"></progress>',
    action('Continue in the background','#alerts')],
  'loading-no-health': [8,null,'sync','Preparing your map','Reading history from your hub.',
    group(fact('sync','Reading history'),fact('clock','Send waiting points','Queued'),fact('clock','Refresh map tiles','Queued')),
    action('Continue in the background','#alerts')],
  'load-failed': [8,null,'warn','Import interrupted','Your saved routes are available. Try again now or finish importing later.',stages(true),
    action('Try again','#loading'), action('Continue in the background','#alerts')],
  alerts: [8,null,'bell','Know if tracking stops','Allow a notification if Trackex stops recording and needs your attention.', '',
    action('Allow notifications','tabs.html#map'),action('Not now','tabs.html#map')],
  // "Set up later" still asks about the zones: nothing is recorded until they are settled.
  'later-places': [7,'setup','zones','Places to leave out','Choose places such as home or work. Nothing inside a zone is recorded or imported.',
    group(fact('zones','Excluded zones','Restore your saved zones or add one on the map.')),action('Choose places','#later-zones'),action('Start without zones','#later-alerts')],
  'later-zones': [7,'later-places','zones','Your excluded places','Review the zones to leave out.',
    group(fact('zones','Home','150 m')),action('Done adding zones','#later-alerts')],
  'later-alerts': [8,null,'bell','Know if tracking stops','Allow a notification if Trackex stops recording and needs your attention.', '',
    action('Allow notifications','tabs.html#unpaired'),action('Not now','tabs.html#unpaired')]
};

let readyPreview;
function render() {
  clearTimeout(readyPreview);
  const key = Object.hasOwn(pages, location.hash.slice(1)) ? location.hash.slice(1) : 'welcome';
  const [step, back, symbol, title, intro, content, ...actions] = pages[key];
  const progress = Array.from({length:8}, (_,i) => `<i class="${i < step ? 'done' : ''}"></i>`).join('');
  const hero = symbol === 'brand' ? '<div class="welcome-art"><canvas class="map" data-mode="speed" data-period="month"></canvas><img src="../icon/trackex-icon.svg" alt="Trackex"></div>' :
    `<div class="hero-tile">${glyph(symbol)}</div>`;
  document.querySelector('#flow').innerHTML = `<header class="release-top">${back ? `<a href="#${back}" aria-label="Back">${glyph('chev-l')}</a>` : ''}
    <div class="step-track" role="img" aria-label="Step ${step} of 8">${progress}</div></header>
    <section class="release-body">${hero}<h2 class="t-pageTitle">${title}</h2><p class="t-bodyText c-secondary">${intro}</p>${content}</section>
    <footer class="release-bottom">${actions.map(([label,url],i) => `<a class="${i ? 't-label' : 'primary t-cardTitle'}" href="${url}">${label}</a>`).join('')}</footer>`;
  document.querySelectorAll('.states a').forEach(a => a.toggleAttribute('aria-current',a.hash === '#'+key));
  Trackex.renderAll();
  // A delayed synthetic readiness event lets reviewers try the automatic hand-off
  // or leave early. The app advances on the real loader's readiness signal.
  if (key === 'loading' || key === 'loading-no-health') {
    readyPreview = setTimeout(() => location.replace('#alerts'), 12000);
  }
}
document.addEventListener('click', async event => {
  const b = event.target.closest('[data-copy]');
  if (!b) return;
  try { await navigator.clipboard.writeText(b.dataset.copy); b.textContent = 'Copied'; }
  catch { b.parentElement.querySelector('small').setAttribute('tabindex','0'); window.getSelection().selectAllChildren(b.parentElement.querySelector('small')); }
});
window.addEventListener('hashchange',render);
document.addEventListener('DOMContentLoaded',render);
