// Standard input, without what a public page must not hold: scripts/ci.sh passes what it says in a
// commit's status through this, and a failed test's output before it files it. The home folder becomes ~ and the host's name
// `the-host`, and whatever the docs site's check would refuse on a page (site/scripts/check.mjs:
// a tailnet name or address, an email address, another home folder) becomes `[private]`.
// Usage: node scripts/ci-scrub.mjs HOME HOSTNAME < text
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { privatePatterns } from '../site/scripts/check.mjs';

/** `text` with `home`, `host` and every private pattern's matches replaced. */
export function scrub(text, home, host) {
  let result = text;
  if (home) result = result.replaceAll(home, '~');
  if (host) result = result.replaceAll(host, 'the-host');
  for (const [pattern] of privatePatterns) {
    result = result.replace(new RegExp(pattern.source, `${pattern.flags.replace('g', '')}g`), '[private]');
  }
  return result;
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  process.stdout.write(scrub(readFileSync(0, 'utf8'), process.argv[2], process.argv[3]));
}
