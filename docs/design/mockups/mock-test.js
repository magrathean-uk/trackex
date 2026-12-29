// Regression tests for the design mocks, against a stand-in DOM. Run: node docs/design/mockups/mock-test.js
"use strict";
const assert = require("node:assert/strict");
const crypto = require("node:crypto");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const read = (name) => fs.readFileSync(path.join(__dirname, name), "utf8");

// ---------- A stand-in page for mock.js ----------
const recorder = (log) => new Proxy({}, {
  get: (_, name) => (...args) => { log.push([name, ...args]); },
  set: (_, name, value) => { log.push([`${String(name)}=`, value]); return true; },
});

function canvas(dataset, screen = null) {
  const log = [];
  return { log, dataset, clientWidth: 360, clientHeight: 640, closest: () => screen, getContext: () => recorder(log) };
}

function page(elements = {}) {
  const listeners = {};
  const listen = (type, run) => { listeners[type] = run; };
  const context = {
    searches: 0,
    devicePixelRatio: 1,
    addEventListener: listen,
    getComputedStyle: () => ({ getPropertyValue: (name) => (name === "--mapVeil" ? "0.5" : name) }),
    document: {
      documentElement: {},
      body: { prepend() {} },
      createElement: () => ({ style: {} }),
      addEventListener: listen,
      querySelectorAll: (selector) => elements[selector] || [],
    },
  };
  context.window = context;
  vm.createContext(context);
  const marker = "function route(city, from, to, mode, avoid) {";
  const source = read("mock.js");
  assert.ok(source.includes(marker), "the route search to count has moved");
  vm.runInContext(source.replace(marker, `${marker} window.searches++;`), context);
  return { context, listeners };
}

// ---------- Day and city caching ----------
const rounded = (_, value) => (typeof value === "number" ? Math.round(value * 1e6) / 1e6 : value);
const digest = (value) => crypto.createHash("sha256").update(JSON.stringify(value, rounded)).digest("hex").slice(0, 16);

// Loads a page, then resizes it. Returns what was drawn and how many route searches each pass made.
function loadAndResize(canvases, charts = 0) {
  const svgs = Array.from({ length: charts }, () => ({ setAttribute() {}, innerHTML: "" }));
  const keys = Array.from({ length: charts }, () => ({ innerHTML: "" }));
  const maps = canvases.map((dataset) => canvas(dataset));
  const { context, listeners } = page({ "canvas.map": maps, "svg.speedchart": svgs, ".day-key": keys });
  const output = () => ({
    canvas: digest(maps.map((map) => map.log)),
    chart: digest(svgs.map((svg) => svg.innerHTML)),
    key: digest(keys.map((key) => key.innerHTML)),
  });
  listeners.DOMContentLoaded();
  const cold = { searches: context.searches, output: output() };
  maps.forEach((map) => { map.log.length = 0; });
  context.searches = 0;
  listeners.resize();
  return { cold, resize: { searches: context.searches, output: output() } };
}

// Digests of what the eager, uncached mock drew. Change them only when a drawing changes on purpose.
const drawn = {
  day: { canvas: "4a595ef60caf6979", chart: "b5a8ffa978999a55", key: "1ad43ebb01fee05d" },
  city: { canvas: "e22eaad1d75a3ddc", chart: "4f53cda18c2baa0c", key: "4f53cda18c2baa0c" },
};

function testCaching() {
  const day = loadAndResize([{ view: "day", mode: "speed" }], 1);
  const city = loadAndResize([{ period: "all" }, { period: "year", mode: "speed" }, { period: "month" }]);
  for (const [name, run] of Object.entries({ day, city })) {
    assert.deepEqual(run.cold.output, drawn[name], `${name}: cold output changed`);
    assert.deepEqual(run.resize.output, drawn[name], `${name}: output after resize changed`);
    assert.equal(run.resize.searches, 0, `${name}: resize searched for routes again`);
  }
  assert.equal(day.cold.searches, 9, "a cold Day must search only for its own legs");
  assert.ok(city.cold.searches > 100, "the city routes must still be built when asked for");
  const both = loadAndResize([{ period: "all" }, { view: "day" }, { view: "day" }], 1);
  assert.equal(both.cold.searches, city.cold.searches + day.cold.searches, "day legs or city routes were built twice");
}

// ---------- Route colour study ----------
function testSpeedStudy() {
  const html = read("speed-study.html");
  assert.equal(html.match(/<h1\b/g).length, 1, "speed study: one page heading");
  assert.equal(html.match(/<\/html>/g)?.length, 1, "speed study: one closed document");
  const ids = [...html.matchAll(/\sid="([^"]+)"/g)].map((m) => m[1]);
  assert.equal(new Set(ids).size, ids.length, `speed study: repeated IDs in ${ids}`);

  const targets = {};
  const context = vm.createContext({ document: { querySelector: (s) => (targets[s] ||= { innerHTML: "" }) } });
  // One shared context, as in a browser: a second `const views` throws here.
  for (const [, script] of html.matchAll(/<script>([\s\S]*?)<\/script>/g)) vm.runInContext(script, context);
  const count = (selector, pattern) => (targets[selector]?.innerHTML.match(pattern) || []).length;
  assert.equal(count("#samples", /<canvas\b/g), 4, "speed study: four colour views");
  assert.equal(count("#crossings", /<svg class="crossing"/g), 4, "speed study: four crossing examples");
}

// ---------- Zone radius sliders ----------
function testZoneSliders() {
  const editor = fs.readFileSync(path.join(__dirname, "../../../App/iOS/Zones/ZoneEditorModel.swift"), "utf8");
  const minimum = Number(editor.match(/radiusRange: ClosedRange<Double> = (\d+)\.\.\./)[1]);
  const step = Number(editor.match(/radiusStep: Double = (\d+)/)[1]);

  const html = read("zones.html");
  const inputs = [...html.matchAll(/<input class="zone-slider"[^>]*>/g)].map((m) =>
    Object.fromEntries([...m[0].matchAll(/([\w-]+)="([^"]*)"/g)].map((a) => [a[1], a[2]])));
  assert.equal(inputs.length, 2, "zones: two sliders");
  const captions = [...html.matchAll(/<span>(\d+ k?m)<\/span><span>(\d+ k?m)<\/span>/g)].map((m) => m.slice(1));
  assert.deepEqual(captions, [[`${minimum} m`, "5 km"], [`${minimum} m`, "5 km"]], "zones: captions");

  for (const attributes of inputs) {
    assert.deepEqual([attributes.min, attributes.max, attributes.step].map(Number), [minimum, 5000, step],
      "zones: range differs from the editor");
    assert.equal(attributes["aria-label"], "Radius");
    assert.equal(attributes["aria-valuetext"], "150 metres");
    for (const radius of [25, 30, 150]) {
      // What a range input keeps: clamped, then on the step grid that starts at `min`.
      const clamped = Math.max(Number(attributes.min), radius);
      const kept = Number(attributes.min) +
        Math.round((clamped - Number(attributes.min)) / Number(attributes.step)) * Number(attributes.step);
      assert.equal(kept, radius, `zones: ${radius} m became ${kept} m`);
    }
  }

  const visible = { textContent: "" };
  const spoken = {};
  const listeners = {};
  const map = canvas({ view: "zones", selected: "0", empty: "true" });
  const slider = {
    value: "150",
    previousElementSibling: { lastElementChild: visible },
    setAttribute: (name, value) => { spoken[name] = value; },
    addEventListener: (type, run) => { listeners[type] = run; },
    closest: () => ({ querySelector: () => map }),
  };
  page({ ".zone-slider": [slider] }).listeners.DOMContentLoaded();
  for (const [value, text, words] of [
    ["25", "25 m", "25 metres"], ["30", "30 m", "30 metres"], ["150", "150 m", "150 metres"],
    ["1000", "1 km", "1 kilometre"], ["1255", "1.26 km", "1.26 kilometres"], ["5000", "5 km", "5 kilometres"],
  ]) {
    slider.value = value;
    listeners.input();
    assert.equal(visible.textContent, text);
    assert.equal(spoken["aria-valuetext"], words);
  }
}

// ---------- Archived first-run walkthrough ----------
function testOnboarding() {
  const flow = { innerHTML: "" };
  const listeners = {};
  const location = { hash: "" };
  const context = vm.createContext({
    location,
    clearTimeout() {},
    setTimeout() {},
    Trackex: { renderAll() {} },
    window: { addEventListener: (type, run) => { listeners[type] = run; } },
    document: {
      addEventListener: (type, run) => { listeners[type] = run; },
      querySelector: () => flow,
      querySelectorAll: () => [],
    },
  });
  vm.runInContext(read("onboarding.js"), context);
  // The pinned actions of one page: where a reviewer walking the flow can go next.
  const exits = (key) => {
    location.hash = `#${key}`;
    listeners.hashchange();
    const footer = flow.innerHTML.split('<footer class="release-bottom">')[1];
    return [...footer.matchAll(/href="([^"]+)"/g)].map((m) => m[1]);
  };

  // Every walk from Welcome to the map, sample data apart, must pass the zones question.
  const seen = new Set();
  const queue = [["welcome", false]];
  const reached = new Set();
  while (queue.length) {
    const [key, asked] = queue.shift();
    if (seen.has(`${key} ${asked}`)) continue;
    seen.add(`${key} ${asked}`);
    for (const href of exits(key)) {
      if (href === "tabs.html#sample") continue;
      if (href.startsWith("tabs.html")) {
        assert.ok(asked, `onboarding: ${key} reaches ${href} without the zones question`);
        reached.add(href);
      } else {
        const next = href.slice(1);
        exits(next); // renders `next`, so its title can be read
        queue.push([next, asked || flow.innerHTML.includes(">Places to leave out</h2>")]);
      }
    }
  }
  assert.deepEqual([...reached].sort(), ["tabs.html#map", "tabs.html#unpaired"]);

  assert.match(read("onboarding.html"), /<strong>Archived\.<\/strong>/, "onboarding: not marked archived");
  assert.doesNotMatch(read("../DESIGN.md"), /\]\(mockups\/onboarding\.html/, "onboarding: still linked");
}

// ---------- Links on the current pages ----------
// Every relative link must open a current file, and its fragment a state or element of that file.
function specimenPage() {
  const nodes = {};
  const node = () => ({ innerHTML: "", textContent: "", classList: { toggle() {} } });
  const location = { hash: "" };
  const context = vm.createContext({
    location,
    URLSearchParams,
    Trackex: { renderAll() {}, scale: () => "", bandList: () => "" },
    window: { addEventListener() {} },
    document: {
      addEventListener() {},
      querySelector: (selector) => (nodes[selector] ||= node()),
      querySelectorAll: () => [],
    },
  });
  vm.runInContext(read("tabs.js"), context);
  const states = [...vm.runInContext("Object.keys(specimens)", context), "days-badge"];
  const render = (state) => {
    location.hash = `#${state}`;
    vm.runInContext("renderSpecimen()", context);
    return nodes["#scene"].innerHTML + nodes["#tabs"].innerHTML;
  };
  return { states, render };
}

function testLinks() {
  const specimens = specimenPage();
  const check = (from, href) => {
    if (/^[a-z]+:/i.test(href) || href.startsWith("#i-")) return;
    const [target, fragment] = href.split("#");
    const file = path.join(__dirname, from === "DESIGN.md" ? ".." : ".", target.split("?")[0] || from);
    assert.ok(fs.existsSync(file), `${from}: ${href} opens a missing file`);
    assert.notEqual(path.basename(file), "onboarding.html", `${from}: ${href} opens the archived walkthrough`);
    if (!fragment) return;
    if (path.basename(file) === "tabs.html") {
      assert.ok(specimens.states.includes(fragment), `${from}: ${href} names no tab state`);
    } else {
      assert.ok(fs.readFileSync(file, "utf8").includes(`id="${fragment}"`), `${from}: ${href} names no element`);
    }
  };
  for (const name of ["index.html", "screens.html", "day.html", "map.html", "status.html", "tabs.html",
    "watch.html", "zones.html"]) {
    for (const [, href, body] of read(name).matchAll(/<a\b[^>]*?\shref="([^"]*)"[^>]*>([\s\S]*?)<\/a>/g)) {
      check(name, href);
      // The walkthrough is archived, so no link to the import and pairing frames may still promise it.
      if (href.split("#")[0] === "screens.html") {
        assert.doesNotMatch(body, /onboarding/i, `${name}: the link to ${href} still names onboarding`);
      }
    }
  }
  for (const [, href] of read("../DESIGN.md").matchAll(/\]\(([^)]+)\)/g)) check("DESIGN.md", href);
  const rendered = new Set();
  for (const state of specimens.states) {
    for (const [, href] of specimens.render(state).matchAll(/<a\b[^>]*?\shref="([^"]*)"/g)) {
      check("tabs.html", href);
      rendered.add(href);
    }
  }
  // The two ways back to pairing stay links, to the pairing frame.
  for (const state of ["unpaired", "sample-settings"]) {
    assert.match(specimens.render(state), /href="screens\.html#pairing"/, `tabs.js: ${state} has no way to pairing`);
  }
  assert.ok(rendered.size > 10, "tabs.js: the rendered links were not read");
}

// ---------- The design guide against the app ----------
function testDesignGuide() {
  const source = (file) => fs.readFileSync(path.join(__dirname, "../../..", file), "utf8");
  const guide = read("../DESIGN.md");
  const section = (from, to) => guide.slice(guide.indexOf(from), guide.indexOf(to));
  const day = section("### Day view", "### Settings");
  const settings = section("### Settings", "#### Licences");
  const quoted = (text, file, pattern) => {
    const found = source(file).match(pattern);
    assert.ok(found, `${file}: ${pattern} has moved`);
    assert.ok(text.includes(found[1]), `design guide: does not say ${JSON.stringify(found[1])}`);
  };
  const sheet = "App/iOS/Day/DayDetailsSheet.swift";
  quoted(section("### Pure Map", "**On-map speed key**"), "App/iOS/Map/MapRoot.swift",
    /return "(Routes waiting for the hub[^"]*)"/);
  quoted(day, sheet, /Label\("(Delete This Day)"/);
  quoted(day, sheet, /"(Export this day as GPX)"/);
  quoted(day, "App/iOS/Day/DaySpeedChart.swift", /ProgressView\("([^"]+)"\)/);
  quoted(day, "App/iOS/Day/DayFigureGrid.swift", /item\.value == "-" \? "([^"]+)"/);
  quoted(settings, "App/iOS/Shell/SettingsParts.swift", /static let restoring = "([^"]+)"/);
  quoted(settings, "App/iOS/Shell/StatusText.swift", /return "(Renews while in use\. Current term ends)/);
  quoted(settings, "App/iOS/Shell/StatusDetails.swift", /Button\("(Test Connection)"\)/);
  quoted(settings, "App/iOS/Shell/SettingsRoot.swift", /accessibilityAction\(named: "([^"]+)"\)/);
  quoted(settings, "App/iOS/Shell/SettingsRoot.swift", /symbol: "(calendar\.badge\.minus)"/);
  for (const [, title] of source("Sources/TrackexCore/Status/TrackingEvidence.swift")
    .matchAll(/case \.\w+: "([^"]+)"/g)) {
    assert.ok(settings.includes(`“${title}”`), `design guide: tracking state ${title} is missing`);
  }
  assert.doesNotMatch(day, /titled "Day details"|Delete this day"|Date row/, "design guide: old Day details");
  assert.doesNotMatch(settings, /Stays paired|arrow\.up\.right|no fill/, "design guide: old Settings");
}

let failed = 0;
for (const test of [testCaching, testSpeedStudy, testZoneSliders, testOnboarding, testLinks, testDesignGuide]) {
  try {
    test();
    console.log(`ok   ${test.name}`);
  } catch (error) {
    failed++;
    console.log(`FAIL ${test.name}: ${error.message}`);
  }
}
process.exitCode = failed ? 1 : 0;
