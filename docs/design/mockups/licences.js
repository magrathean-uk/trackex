const packages = [
  {name:'CoreGPX', version:'0.9.4', licence:'MIT', copyright:'Copyright (c) 2018 Vincent Neo', repo:'vincentneo/CoreGPX', id:'coregpx'},
  {name:'GRDB.swift', version:'7.9.0', licence:'MIT', copyright:'Copyright (C) 2015-2025 Gwendal Roué', repo:'groue/GRDB.swift', id:'grdb'}
];
const mitParagraphs = [
  "Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the \"Software\"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:",
  "The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.",
  "THE SOFTWARE IS PROVIDED \"AS IS\", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE."
];
const symbol = name => `<svg class="i" aria-hidden="true"><use href="#i-${name}"/></svg>`;
const row = (name, sub, url, icon = 'doc') => `<a class="legal-row" href="${url}">${symbol(icon)}<span class="t-cardTitle">
  ${name}<small class="t-footnote">${sub}</small></span>${symbol('chev-r')}</a>`;
let query = '', family = 'All';
const families = ['All', ...new Set(packages.map(p => p.licence))];
function updateList() {
  document.querySelectorAll('[data-family]').forEach(b => b.setAttribute('aria-pressed', family === b.dataset.family));
  const filtered = packages.filter(p => (family === 'All' || p.licence === family) &&
    [p.name, p.version, p.licence].join(' ').toLowerCase().includes(query.trim().toLowerCase()));
  document.querySelector('#results').innerHTML = filtered.length ?
    filtered.map(p => row(p.name,`Version ${p.version} · ${p.licence}`,'#'+p.id)).join('') :
    '<div class="fact"><div>No matching components<small class="t-footnote">Try another name or clear the search.</small></div></div>';
}
function render() {
  const state = location.hash.slice(1) || 'licences';
  const pkg = packages.find(p => p.id === state);
  const back = pkg ? ['Components','#components'] : state === 'licences' ? ['Settings','tabs.html#settings'] : ['Licences','#licences'];
  document.querySelector('#legal-top').innerHTML = `<a class="t-label" href="${back[1]}">${symbol('chev-l')}${back[0]}</a>`;
  let title, body;
  if (state === 'components') {
    title = 'Open-source components';
    body = `<input type="search" aria-label="Find a component" placeholder="Find a component" class="t-rowTitle">
      <div class="filters" aria-label="Licence family">${families.map(f => `<button class="t-label" data-family="${f}"><span>${f}</span></button>`).join('')}</div>
      <div class="group" id="results" aria-live="polite"></div>`;
  } else if (pkg) {
    title = pkg.name;
    body = `<p class="t-label c-secondary">Version ${pkg.version} · ${pkg.licence}</p><div class="group">
      ${row('Repository',pkg.repo,'https://github.com/'+pkg.repo,'link')}</div>
      <h3 class="t-section">MIT Licence</h3><p class="t-footnote c-secondary">${pkg.copyright}</p>
      ${mitParagraphs.map(text => `<p class="t-rowTitle">${text}</p>`).join('')}`;
  } else if (state === 'unavailable' || state === 'loading') {
    title = 'Open-source components';
    body = state === 'loading' ? '<p class="t-label c-secondary" role="status">Loading components…</p>' :
      '<div class="fixture-note"><h3 class="t-cardTitle">Inventory unavailable</h3><p class="t-label c-secondary">The bundled inventory could not be read.</p><a class="back-link" href="#components">Try again</a></div>';
  } else {
    title = 'Licences';
    body = `<div class="fixture-note"><div class="hero-tile">${symbol('doc')}</div><h3 class="t-section">Trackex</h3>
      <p class="t-label">GNU Affero General Public License, version 3 only.</p><p class="t-code c-secondary">AGPL-3.0-only</p>
      <p class="t-footnote c-secondary">© 2026 Magrathean UK Ltd</p><a class="back-link t-label" href="../../../">Source code</a></div>
      <h3 class="t-cardTitle">Licence documents</h3><div class="group">
      ${row('Trackex licence','Full licence text','../../../LICENSE')}
      ${row('Open-source components','Packages included in the app','#components','number')}
      ${row('Notices and attribution','Credits and retained notices','../../../NOTICE')}</div>`;
  }
  const legal = document.querySelector('#legal');
  legal.innerHTML = `<h2 class="t-pageTitle">${title}</h2>${body}`;
  legal.scrollTop = 0;
  if (state === 'components') {
    const search = legal.querySelector('input');
    search.value = query;
    search.oninput = () => { query = search.value; updateList(); };
    legal.querySelectorAll('[data-family]').forEach(b => { b.onclick = () => { family = b.dataset.family; updateList(); }; });
    updateList();
  }
}
document.addEventListener('DOMContentLoaded', render);
window.addEventListener('hashchange', render);
