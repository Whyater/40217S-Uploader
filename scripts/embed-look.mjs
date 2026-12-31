// Copies the robots' pictures from web/look into ScourgeUploader.ps1, which is one file and updates itself as one file.
// Run it after changing a picture, then set the new SHA-256 in uploader.json:
//   node scripts/embed-look.mjs          writes the block and the hash
//   node scripts/embed-look.mjs --check  only says whether both are up to date
import { readFileSync, writeFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { fileURLToPath } from 'node:url';

const at = (p) => fileURLToPath(new URL(`../${p}`, import.meta.url));
const lines = ['# BEGIN LOOK PICTURES (scripts/embed-look.mjs writes this block from web/look)', '$script:LookPictures = @{'];
for (const robot of ['Meteor', 'Chronos', 'Supernova']) {
  for (const [key, file] of [[robot, robot], [`${robot}Ground`, `${robot}-ground`]]) {
    lines.push(`    ${key} = '${readFileSync(at(`web/look/${file.toLowerCase()}.jpg`)).toString('base64')}'`);
  }
}
lines.push('}', '# END LOOK PICTURES');
const ps = readFileSync(at('ScourgeUploader.ps1'), 'utf8').replace(/\r\n/g, '\n');
const next = ps.replace(/# BEGIN LOOK PICTURES[\s\S]*?# END LOOK PICTURES/, () => lines.join('\n'));
if (!next.includes(lines[1])) throw new Error('ScourgeUploader.ps1 has no LOOK PICTURES block');
const manifestText = readFileSync(at('uploader.json'), 'utf8');
const manifest = JSON.parse(manifestText);
const version = /\$script:UploaderVersion\s*=\s*'([^']+)'/.exec(next)[1];
const sha256 = createHash('sha256').update(next).digest('hex');
if (process.argv.includes('--check')) {
  if (next !== ps || manifest.sha256 !== sha256 || manifest.version !== version) { console.error('Out of date: run node scripts/embed-look.mjs'); process.exit(1); }
  console.log(`Up to date: ${version}`);
} else {
  writeFileSync(at('ScourgeUploader.ps1'), next);
  writeFileSync(at('uploader.json'), manifestText.replace(manifest.sha256, sha256).replace(`"${manifest.version}"`, `"${version}"`));
  console.log(`${version} ${sha256}`);
  if (next !== ps) console.log('The pictures in ScourgeUploader.ps1 changed. Raise UploaderVersion there and run this again, or no computer updates.');
}
