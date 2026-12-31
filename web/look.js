// The robots' looks (look.css) and the switch in Details that turns them off. A plain script in the page's head, so a
// remembered robot or a remembered "off" is there before anything is drawn. Nothing in the app needs any of this:
// blocked storage, a missing picture or a missing font only means a plainer page. The app knows nothing of this file
// either: the switch is wired here, and the robot is read off the picker, so any version of the app goes with it.
(function () {
  const ROBOTS = ['Meteor', 'Chronos', 'Supernova'];
  const ground = (robot) => `look/${robot.toLowerCase()}-ground.jpg`;
  const PICTURES = ROBOTS.map((r) => `look/${r.toLowerCase()}.jpg`);
  const DARK = '(prefers-color-scheme: dark)';
  const root = document.documentElement;
  const read = (key) => { try { return localStorage.getItem(key); } catch { return null; } };
  const write = (key, value) => { try { localStorage.setItem(key, value); } catch { /* only for this visit then */ } };
  const bars = [...document.querySelectorAll('meta[name="theme-color"]')];
  const plainBars = bars.map((m) => m.content);
  let on = read('scourge-look') !== 'off';
  let works = false; // the app has started; until then no picture is asked for

  function show() {
    root.dataset.look = on ? 'on' : 'off';
    if (!on) delete root.dataset.art;
    bars.forEach((m, i) => { m.content = on ? '#000000' : plainBars[i]; });
    map();
  }

  // The route map is its own page in a frame and follows the phone's light or dark setting. The looks are dark, so the
  // map is too while they are on. Its colors for red, blue and yellow stay its own.
  function map() {
    try {
      const frame = document.getElementById('map-frame');
      const doc = frame && frame.contentDocument;
      if (!doc) return;
      for (const sheet of doc.styleSheets) {
        for (const rule of sheet.cssRules) {
          if (!rule.media) continue;
          if (on && rule.media.mediaText === DARK) { rule.media.mediaText = 'all'; rule.scourgeDark = true; }
          else if (!on && rule.scourgeDark) { rule.media.mediaText = DARK; rule.scourgeDark = false; }
        }
      }
      doc.documentElement.style.colorScheme = on ? 'dark' : '';
      // Its buttons take the robot's color, its ground the page's.
      const own = getComputedStyle(root);
      for (const [name, from] of [['--accent-fill', '--accent-fill'], ['--on-accent', '--on-fill'], ['--window', '--window']]) {
        if (on) doc.documentElement.style.setProperty(name, own.getPropertyValue(from)); else doc.documentElement.style.removeProperty(name);
      }
    } catch { /* the map keeps the phone's setting */ }
  }

  const load = async (src) => { const i = new Image(); i.src = src; await i.decode(); };

  // Pictures and font, all at once so nothing pops in one by one.
  async function art() {
    if (!on || !works || root.dataset.art) return;
    await Promise.allSettled([
      ...[...PICTURES, ground(root.dataset.robot)].map(load),
      (async () => { await document.fonts.load('600 14px "Archivo"'); })(),
    ]);
    if (!on) return;
    root.dataset.art = 'on';
    // The other two grounds, so a robot picked later, or offline, has its own at once.
    for (const r of ROBOTS) if (r !== root.dataset.robot) load(ground(r)).catch(() => {});
  }

  const remembered = read('scourge-look-robot');
  root.dataset.robot = ROBOTS.includes(remembered) ? remembered : ROBOTS[0];
  show();

  globalThis.scourgeLook = {
    get on() { return on; },
    set(value) { on = !!value; write('scourge-look', on ? 'on' : 'off'); show(); return art(); },
    robot(name) { if (read('scourge-look-robot') !== name) write('scourge-look-robot', name); root.dataset.robot = name; map(); },
    ready() { works = true; return art(); },
    map,
  };

  // The app marks the picked robot on the picker each time it draws itself. The first time says that it works.
  function wire() {
    const look = globalThis.scourgeLook;
    const toggle = document.getElementById('look');
    if (toggle) {
      toggle.checked = on;
      toggle.addEventListener('change', () => look.set(toggle.checked));
    }
    const picker = document.getElementById('robots');
    if (!picker) return;
    new MutationObserver(() => {
      if (ROBOTS.includes(picker.dataset.robot)) look.robot(picker.dataset.robot);
      look.ready();
    }).observe(picker, { attributes: true, attributeFilter: ['data-robot'] });
  }
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', wire);
  else wire();
}());
