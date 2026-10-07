// Is this module the script node was started with? import.meta.url is percent-encoded and
// symlink-resolved while process.argv[1] is neither (spaces, Persian folder names, symlinks and
// Windows paths broke the old `file://${argv[1]}` comparison: main() silently never ran).
import { realpathSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

export function isMain(metaUrl, argv1 = process.argv[1]) {
  if (!argv1) return false;
  const real = (p) => { try { return realpathSync(p); } catch { return path.resolve(p); } };
  return real(fileURLToPath(metaUrl)) === real(path.resolve(argv1));
}
