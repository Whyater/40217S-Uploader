// The robots' looks (look.css) and the switch in Details that turns them off. A plain script in the page's head, so a
// remembered robot or a remembered "off" is there before anything is drawn. Nothing in the app needs any of this:
// blocked storage, a missing picture or a missing font only means a plainer page.
(function () {
  const ROBOTS = ['Meteor', 'Chronos', 'Fireball'];
  const PICTURES = ['meteor', 'chronos', 'fireball'].map((r) => `look/${r}.jpg`);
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
    } catch { /* the map keeps the phone's setting */ }
  }

  // Pictures and font, all at once so nothing pops in one by one.
  async function art() {
    if (!on || !works || root.dataset.art) return;
    await Promise.allSettled([
      ...PICTURES.map(async (src) => { const i = new Image(); i.src = src; await i.decode(); }),
      (async () => { await document.fonts.load('600 14px "Archivo"'); })(),
    ]);
    if (on) root.dataset.art = 'on';
  }

  const remembered = read('scourge-look-robot');
  root.dataset.robot = ROBOTS.includes(remembered) ? remembered : ROBOTS[0];
  show();

  globalThis.scourgeLook = {
    get on() { return on; },
    set(value) { on = !!value; write('scourge-look', on ? 'on' : 'off'); show(); return art(); },
    robot(name) { if (read('scourge-look-robot') !== name) write('scourge-look-robot', name); root.dataset.robot = name; },
    ready() { works = true; return art(); },
    map,
  };
}());
