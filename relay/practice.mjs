#!/usr/bin/env node
// Puts the practice page (one .html file) live behind the team password, and checks it.
//
//   node relay/practice.mjs publish <page.html>    check the file, put it live, check it is still behind the password
//   node relay/practice.mjs back                   show the page before this one again (twice: this one again)
//   node relay/practice.mjs off                    show no page at all
//   node relay/practice.mjs status                 which page is showing, and the password check
//   node relay/practice.mjs check <page.html>      only look at the file
//
// The page is private: it never goes into this repository, a release or a log. Needs the private key file (PRACTICE_KEY,
// or ~/ops/secrets/scourge-practice-publish.key). PRACTICE_SITE points it at a "wrangler dev" instead of the real site.
import { createHash, createPrivateKey, sign } from 'node:crypto';
import { existsSync, readFileSync, realpathSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join, sep } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const SITE = process.env.PRACTICE_SITE || 'https://scourge-results.scourge.workers.dev';
const KEY = process.env.PRACTICE_KEY || join(homedir(), 'ops/secrets/scourge-practice-publish.key');
const MAX_BYTES = 20_000_000;
const SHOWN_MS = Number(process.env.PRACTICE_WAIT_MS || 90_000); // the store can take a minute to show a change everywhere
const pause = (ms) => new Promise((r) => setTimeout(r, ms));
class Stop extends Error {}

// What is wrong with the file, as a list of sentences. An address that is only a name (an SVG's namespace) is fine.
export function problems(bytes) {
  const out = [];
  const text = bytes.toString('utf8');
  if (bytes.length > MAX_BYTES) out.push(`It is ${bytes.length} bytes; ${MAX_BYTES} is the most.`);
  if (bytes.length < 10_000) out.push(`It is only ${bytes.length} bytes.`);
  if (!/^\s*<!doctype html/i.test(text)) out.push('It is not a web page.');
  if (!/<script/i.test(text) || !/<\/html>\s*$/i.test(text)) out.push('It has no script, or it is cut off.');
  const hosts = new Set([...text.matchAll(/\b(?:https?|wss?):\/\/([A-Za-z0-9.-]+)/gi)].map((m) => m[1].toLowerCase()));
  hosts.delete('www.w3.org');
  for (const host of hosts) out.push(`It names an outside address: ${host}`);
  // Tags in the page itself, not strings inside its scripts.
  const tags = text.replace(/(<script\b[^>]*>)[\s\S]*?<\/script>/gi, '$1');
  for (const m of tags.matchAll(/<(?:script|link|img|iframe|source|audio|video)\b[^>]*?\s(?:src|href)\s*=\s*["']?([^"'\s>]+)/gi)) {
    if (!/^(data:|blob:|#)/i.test(m[1])) out.push(`It loads another file: ${m[1].slice(0, 80)}`);
  }
  if (/-----BEGIN [A-Z ]*PRIVATE KEY|gh[pousr]_[A-Za-z0-9]{30}|github_pat_/.test(text)) out.push('It holds a key or a token.');
  return out;
}

function readPage(path) {
  if (!path || !existsSync(path)) throw new Stop('usage: node practice.mjs publish <page.html> | back | off | status | check <page.html>');
  const real = realpathSync(path);
  const repo = realpathSync(dirname(dirname(fileURLToPath(import.meta.url))));
  if (existsSync(join(repo, 'relay', 'wrangler.toml')) && real.startsWith(repo + sep)) throw new Stop('Keep the page outside this repository: the repository is public.');
  const bytes = readFileSync(real);
  const wrong = problems(bytes);
  if (wrong.length) throw new Stop(`Not good to publish:\n  ${wrong.join('\n  ')}`);
  return { bytes, sha256: createHash('sha256').update(bytes).digest('hex') };
}

async function ask(action, sha256 = '', body = undefined) {
  if (!existsSync(KEY)) throw new Stop(`The key file is not on this computer: ${KEY}`);
  const time = String(Math.floor(Date.now() / 1000));
  const signature = sign(null, Buffer.from(`scourge-practice-v1\n${action}\n${time}\n${sha256}`), createPrivateKey(readFileSync(KEY)));
  const res = await fetch(`${SITE}/practice`, {
    method: 'POST',
    body,
    redirect: 'error',
    headers: { 'X-Practice-Action': action, 'X-Practice-Time': time, 'X-Practice-Sha256': sha256, 'X-Practice-Signature': signature.toString('hex') },
  });
  const said = await res.json().catch(() => ({}));
  if (!res.ok || !said.ok) throw new Stop(`The site refused (${res.status}): ${said.error ?? 'no reason given'}. If this never worked here before, the practice tab may not be deployed yet.`);
  return said.current;
}

// What a visitor without a session could try. Returns what went wrong.
async function leaks() {
  const out = [];
  const tries = [
    ['a visitor', {}],
    ['a browser', { Accept: 'text/html' }],
    ['a partner password', { 'X-Partner-Code': 'not-a-real-one' }],
    ['a made-up session', { 'X-Scourge-Session': `v1.9999999999.${'A'.repeat(43)}` }],
  ];
  for (const [who, headers] of tries) {
    for (const method of ['GET', 'HEAD']) {
      const res = await fetch(`${SITE}/practice`, { method, headers, redirect: 'manual', cache: 'no-store' });
      const size = (await res.arrayBuffer()).byteLength;
      if (res.status !== 401 || size > 500) out.push(`${who}, ${method}: ${res.status} with ${size} bytes`);
    }
  }
  return out;
}

async function guard() {
  const out = await leaks();
  if (!out.length) { console.log('Behind the password: yes (8 tries without a session, 8 times refused)'); return; }
  if (out.every((l) => /: (404|5\d\d) with/.test(l))) throw new Stop(`The site is not answering as it should, but it hands nothing out:\n  ${out.join('\n  ')}`);
  await ask('off');
  throw new Stop(`THE PAGE WAS OPEN WITHOUT THE PASSWORD, so it was turned off. Tell Abyan.\n  ${out.join('\n  ')}`);
}

async function shown(sha256) {
  const end = Date.now() + SHOWN_MS;
  for (;;) {
    const now = await ask('status');
    if ((now?.sha256 ?? null) === sha256) return now;
    if (Date.now() > end) throw new Stop('The site does not show the change yet. Run "status" in a minute.');
    await pause(2000);
  }
}

const line = (what, p) => (p ? `${what}: ${p.sha256.slice(0, 12)}, ${(p.bytes / 1e6).toFixed(1)} MB, published ${p.updated}` : `${what}: none`);

async function main([command, path]) {
  if (command === 'publish') {
    const { bytes, sha256 } = readPage(path);
    await guard(); // nothing new goes up while something is already wrong
    await ask('publish', sha256, bytes);
    const now = await shown(sha256);
    await guard();
    console.log(line('Live', now));
    console.log(line('Before it', now.previous));
  } else if (command === 'back') {
    const now = await ask('status');
    if (!now?.previous) throw new Stop('There is no page before this one.');
    await ask('back', now.previous.sha256);
    const then = await shown(now.previous.sha256);
    await guard();
    console.log(line('Live again', then));
    console.log(line('Before it', then.previous));
  } else if (command === 'off') {
    await ask('off');
    await shown(null);
    console.log('No page is showing. "publish" shows one again.');
  } else if (command === 'status') {
    const now = await ask('status');
    await guard();
    console.log(line('Live', now));
    console.log(line('Before it', now?.previous));
  } else if (command === 'check') {
    const { bytes, sha256 } = readPage(path);
    console.log(`Fine: ${sha256.slice(0, 12)}, ${(bytes.length / 1e6).toFixed(1)} MB, loads nothing from outside`);
  } else readPage();
}

if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) {
  main(process.argv.slice(2)).catch((e) => { console.error(e instanceof Stop ? e.message : `Failed: ${e.cause?.message ?? e.message}`); process.exit(1); });
}
