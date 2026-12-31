// The sheet behind More: one for all three tabs, showing the parts of the tab that is open. And "Show Log" next to a
// failure. It stands on its own: the app knows nothing of it.
const $ = (id) => document.getElementById(id);
const [sheet, page, status, why, details] = [$('more'), $('page'), $('status'), $('why'), $('details')];

function open(part) {
  sheet.dataset.tab = page.dataset.tab;
  if (!sheet.open) sheet.showModal();
  sheet.scrollTop = 0;
  if (part) part.scrollIntoView({ block: 'start' });
}
const close = () => { if (sheet.open) sheet.close(); };

$('more-btn').addEventListener('click', () => open());
$('more-close').addEventListener('click', close);
// A tap beside the sheet lands on the dialog itself, above what it holds.
sheet.addEventListener('click', (e) => { if (e.target === sheet && e.clientY < sheet.getBoundingClientRect().top) close(); });
// The tester goes on the robot like any upload: its progress is on the page.
$('put-tester').addEventListener('click', close);
why.addEventListener('click', () => { details.open = true; open(details); });

// The app opens the log by itself when something failed that the log explains.
let explained = false;
details.addEventListener('toggle', () => { if (!sheet.open) { explained = details.open; paint(); } });
function paint() {
  if (status.dataset.kind !== 'bad') explained = false;
  why.hidden = !explained;
}
new MutationObserver(paint).observe(status, { attributes: true, attributeFilter: ['data-kind'] });

// Pull it down to close it.
let from = null;
sheet.addEventListener('touchstart', (e) => { from = sheet.scrollTop <= 0 ? e.touches[0].clientY : null; }, { passive: true });
sheet.addEventListener('touchmove', (e) => {
  if (from === null) return;
  const by = Math.max(0, e.touches[0].clientY - from);
  sheet.style.transform = by ? `translateY(${by}px)` : '';
}, { passive: true });
sheet.addEventListener('touchend', (e) => {
  if (from !== null && e.changedTouches[0].clientY - from > 90) close();
  sheet.style.transform = '';
  from = null;
});
