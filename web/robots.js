// Which robot a build is for. The web app and the relay both use this file, and the Windows and Mac apps
// follow the same rule and are checked against the same cases (test/fixtures/robots.json).

export const ROBOTS = ['Meteor', 'Chronos', 'Fireball'];
export const DEFAULT_ROBOT = 'Meteor';

// The first robot's builds are tagged build-925-ad50dc5. The others carry their name in front
// (fireball-build-12-abc1234): their run numbers can't be mistaken for the first robot's, and uploaders from
// before the robot picker skip them. Four Chronos builds from before this rule have plain tags.
const TAG = /^(?:(chronos|fireball)-)?build-(\d{1,9})-[0-9a-f]{7}$/;

export const isBuildTag = (tag) => typeof tag === 'string' && TAG.test(tag);

export const knownRobot = (name) => ROBOTS.find((r) => r.toLowerCase() === String(name ?? '').trim().toLowerCase()) || null;

const str = (v) => (typeof v === 'string' ? v : '');
const tagRobot = (tag) => knownRobot((TAG.exec(str(tag)) || [])[1]);

// "Build 925" is the first robot; a robot's name as a whole word ("RED Chronos") is that robot.
function robotInName(name) {
  if (/^Build \d+$/i.test(name)) return DEFAULT_ROBOT;
  const words = name.split(/[^A-Za-z0-9]+/).map(knownRobot).filter(Boolean);
  return new Set(words).size === 1 ? words[0] : null;
}

function robotInText(notes, title) {
  const lines = str(notes).split('\n').map((l) => l.trim());
  // Builds made since the picker say it outright.
  const said = lines.map((l) => /^Robot:(.*)$/i.exec(l)).filter(Boolean).map((m) => knownRobot(m[1]));
  if (said.length) return new Set(said).size === 1 ? said[0] : null;
  if (str(notes).trim()) {
    if (/^Built from robot code commit [0-9a-f]{7,40}$/i.test(lines[0])) return DEFAULT_ROBOT;
    const m = /^Built from [0-9a-f]+:\s*(.*)$/i.exec(lines[0]);
    return m ? robotInName(m[1].trim()) : null;
  }
  const t = str(title).trim();
  const m = /^(.*?)\s*\(Build \d+\)$/i.exec(t) || /^(Build \d+)(?:\s*\([0-9a-f]+\))?$/i.exec(t);
  return m ? robotInName(m[1]) : null;
}

// The robot a release is for, or null when it doesn't say, or says two different things.
export function robotOf(release) {
  const { tag, notes, title } = release || {};
  if (!isBuildTag(tag)) return null;
  const byTag = tagRobot(tag);
  if (byTag && !str(notes).trim() && !str(title).trim()) return byTag;
  const byText = robotInText(notes, title);
  return byTag && byTag !== byText ? null : byText;
}

// Whose list a build shows in. One that doesn't say goes by its tag, so it is seen (with the reason it
// can't be uploaded) and not lost. Never use this to decide an upload.
export const listedRobot = (release) => robotOf(release) || tagRobot(release && release.tag) || DEFAULT_ROBOT;

const numberName = (tag) => { const m = TAG.exec(str(tag)); return m ? `Build ${m[2]}` : str(tag) || 'This build'; };

// '' when this release may go on the picked robot, else why not, in plain words.
export function uploadStop(release, robot) {
  const name = numberName(release && release.tag);
  const own = robotOf(release);
  if (!own) return `${name} doesn't say which robot it is for, so it can't be uploaded.`;
  if (own !== robot) return `${name} is for ${own}, but ${robot || 'no robot'} is picked. Pick ${own} to upload it.`;
  return '';
}

export const nothingPublished = (robot) => `No ${robot} build is published yet, so there is nothing to upload.`;

// The line on top of the Route Map tab. '' for the robot whose routes it draws.
export const mapRobotNote = (robot) => (robot === DEFAULT_ROBOT ? '' : `These routes are ${DEFAULT_ROBOT}'s. ${robot} has none here yet.`);
