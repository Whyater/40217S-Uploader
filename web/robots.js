// Which robot a build is for. The web app and the relay both use this file, and the Windows and Mac apps
// follow the same rule and are checked against the same cases (test/fixtures/robots.json).

export const ROBOTS = ['Meteor', 'Chronos', 'Supernova'];
export const DEFAULT_ROBOT = 'Meteor';
// Robots the team no longer has. The app has no code for them: their builds are on no list, and a Brain that still has their
// programs on it gets no upload.
export const OLD_ROBOTS = ['Fireball'];

// The first robot's builds are tagged build-925-ad50dc5. The others carry their name in front
// (supernova-build-12-abc1234): their run numbers can't be mistaken for the first robot's, and uploaders from
// before the robot picker skip them. Four Chronos builds from before this rule have plain tags.
const TAG = /^(?:(chronos|supernova)-)?build-(\d{1,9})-[0-9a-f]{7}$/;

export const isBuildTag = (tag) => typeof tag === 'string' && TAG.test(tag);

export const knownRobot = (name) => ROBOTS.find((r) => r.toLowerCase() === String(name ?? '').trim().toLowerCase()) || null;

// A build of a robot the team no longer has. One may still be stored on a device from before.
export const isOldTag = (tag) => OLD_ROBOTS.some((r) => str(tag).toLowerCase().startsWith(`${r.toLowerCase()}-build-`));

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

// The list came, but without this robot's builds, because the place they are in did not answer. have: one is on this device.
export const unreachableText = (robot, have) => `${robot}'s builds can't be reached right now. ${have ? 'The one you have may not be the newest.' : 'Try again later.'}`;

// The line on top of the Route Map tab. '' for the robot whose routes it draws.
export const mapRobotNote = (robot) => (robot === DEFAULT_ROBOT ? '' : `These routes are ${DEFAULT_ROBOT}'s. ${robot} has none here yet.`);

/* ---------- which robot the Brain is on ---------- */

// Whether the app looks at the Brain before it uploads to this robot, and says the robot's name on the button.
// false brings back the way it was: "Upload to Robot", and no question.
export const BRAIN_CHECK = { Meteor: true, Chronos: true, Supernova: true };

// The slots each robot's programs go in (slot 8: Meteor's tester), and all of them together.
export const ROBOT_SLOTS = { Meteor: [1, 2, 3, 4, 8], Chronos: [1, 2], Supernova: [1, 2] };
export const NAMED_SLOTS = [1, 2, 3, 4, 8];

// "Scourge Auton Test" is the first robot's, from before the robots had names. Two robots in one name is no answer.
export function robotInProgram(name) {
  const old = (w) => OLD_ROBOTS.find((r) => r.toLowerCase() === w.toLowerCase());
  const words = str(name).split(/[^A-Za-z0-9]+/).map((w) => (/^scourge$/i.test(w) ? DEFAULT_ROBOT : knownRobot(w) || old(w))).filter(Boolean);
  return new Set(words).size === 1 ? words[0] : null;
}

/**
 * What to ask before anything is sent, or null when the Brain is the picked robot's.
 * programs: [{ slot, name }] as read from the Brain, or null when it could not be read. part: then, what was read before
 * it stopped. Another robot's name in there is reason enough to say so.
 * Every slot the picked robot fills has to be its own: after a wrong upload that stopped half way, only some are. Slots it
 * never fills count only when those say nothing, because a Supernova Brain may still have an old program in slot 4.
 * A program of a robot the team no longer has counts in every slot, and there is no going on from it: go is ''.
 */
export function brainQuestion(programs, robot, part = []) {
  const look = 'Look at the robot in front of you before you go on.';
  const yes = `Yes, This Is ${robot}`;
  if (!programs) {
    const seen = part.length ? brainQuestion(part, robot) : null;
    if (seen && (seen.kind === 'other' || seen.kind === 'old')) return seen;
    return { kind: 'unread', title: `Is this ${robot}?`, text: `The app couldn't read what is on this Brain, so it can't tell which robot it is on. ${look}`, go: yes };
  }
  const naming = [...programs].sort((a, b) => a.slot - b.slot).filter((p) => robotInProgram(p.name));
  const old = naming.find((p) => OLD_ROBOTS.includes(robotInProgram(p.name)));
  if (old) {
    const own = robotInProgram(old.name);
    return {
      kind: 'old', robot: own, title: `This Brain still has ${own} on it`,
      text: `Slot ${old.slot} has "${old.name}" on it. ${own} is an old robot, and this app no longer has code for it, so it uploads nothing to this Brain. To use the Brain for another robot, tap Settings on its screen, then Delete programs. That removes every program on it.`,
      go: '',
    };
  }
  const filled = naming.filter((p) => ROBOT_SLOTS[robot].includes(p.slot));
  const counted = filled.length ? filled : naming;
  if (!counted.length) {
    return { kind: 'new', title: `Is this ${robot}?`, text: `Nothing on this Brain says which robot it is on. That is normal for a new or cleared Brain, and the app asks only until ${robot}'s programs are on it. ${look}`, go: yes };
  }
  const wrong = counted.find((p) => robotInProgram(p.name) !== robot);
  if (!wrong) return null;
  const own = robotInProgram(wrong.name);
  return {
    kind: 'other', robot: own, title: `This looks like ${own}, not ${robot}`,
    text: `Slot ${wrong.slot} of this Brain has "${wrong.name}" on it. ${robot}'s programs drive the wrong motors on ${own}. ${look}`,
    go: `Put ${robot} on It Anyway`,
  };
}

export const notUploaded = (question, robot) => (question.kind === 'other'
  ? `Nothing was uploaded. This Brain looks like ${question.robot}'s, and ${robot} is picked.`
  : question.kind === 'old' ? `Nothing was uploaded. This Brain still has ${question.robot} on it, an old robot.`
    : 'Nothing was uploaded. Pick the robot this Brain is on, then upload again.');

// Whose Brain that was: a robot's name, 'new' or 'unread'.
export const brainOwner = (question, robot) => (!question ? robot : question.robot || question.kind);

/**
 * The cable can be moved during an upload, so the Brain is looked at again after a yes and before every later slot.
 * was: brainOwner at the last look or yes. now: brainQuestion of this look. wrote: the last program of this upload, { slot,
 * name }, or null. 'go': the same Brain, or the picked robot's. 'stop': another one. 'ask': it can't be read any more, or it
 * was the picked robot's and is empty before slot 1 is on it (PROS erases the programs of an old library before it sends a
 * new one, and the link can be lost in between).
 */
export function brainAgain(was, now, robot, programs, wrote) {
  const own = brainOwner(now, robot);
  if (now && now.kind === 'old') return 'stop';
  if (own === robot) return 'go';
  if (own === 'unread') return was === 'unread' ? 'go' : 'ask';
  if (own !== 'new') return own === was ? 'go' : 'stop';
  if (wrote) return programs.some((p) => p.slot === wrote.slot && p.name === wrote.name) ? 'go' : 'stop';
  if (was === robot) return 'ask';
  return was === 'new' || was === 'unread' ? 'go' : 'stop';
}

// The status line when an upload stops because the Brain is not the one from before. done and left are slot numbers.
export function brainMoved(now, robot, done, left) {
  const list = (s) => (s.length === 1 ? `Slot ${s[0]}` : `Slots ${s.length === 2 ? s.join(' and ') : `${s.slice(0, -1).join(', ')}, and ${s[s.length - 1]}`}`);
  const why = now.kind === 'other' ? `This Brain looks like ${now.robot}'s, and ${robot} is picked.`
    : now.kind === 'old' ? `This Brain still has ${now.robot} on it, an old robot.`
    : now.kind === 'new' ? 'This is not the Brain the app looked at before.' : "The app couldn't read this Brain again.";
  return `${done.length ? `${list(done)} done. ${list(left)} not uploaded.` : 'Nothing was uploaded.'} ${why} Check which robot is plugged in, then upload again.`;
}

export const uploadLabel = (robot) => (BRAIN_CHECK[robot] ? `Upload to ${robot.toUpperCase()}` : 'Upload to Robot');
