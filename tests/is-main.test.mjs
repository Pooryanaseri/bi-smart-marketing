// Jobs decide whether to run main() with scripts/lib/is-main.mjs (review: the old file://${argv[1]} check
// was false for paths with spaces, Persian names and symlinks, so the job exited 0 having done nothing).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtemp, mkdir, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const helper = pathToFileURL(path.resolve('scripts/lib/is-main.mjs')).href;

test('isMain is true for the started script whatever its path, false when imported', async () => {
  const root = await mkdtemp(path.join(tmpdir(), 'is-main-'));
  const dir = path.join(root, 'پوشه با فاصله');
  await mkdir(dir);
  const script = path.join(dir, 'job.mjs');
  await writeFile(script, `import { isMain } from ${JSON.stringify(helper)};\nconsole.log(isMain(import.meta.url) ? 'main' : 'imported');\n`);
  const link = path.join(root, 'link.mjs');
  await symlink(script, link);
  const importer = path.join(root, 'importer.mjs');
  await writeFile(importer, `import ${JSON.stringify(pathToFileURL(script).href)};\n`);
  const run = (p) => execFileSync(process.execPath, [p], { encoding: 'utf8' }).trim();
  assert.equal(run(script), 'main');
  assert.equal(run(link), 'main');
  assert.equal(run(path.relative(process.cwd(), script)), 'main');
  assert.equal(run(importer), 'imported');
});
