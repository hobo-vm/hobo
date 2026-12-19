// Test of scripts/ci-scrub.mjs. Usage: node --test scripts/ci-scrub.test.mjs
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { privatePatterns } from '../site/scripts/check.mjs';
import { scrub } from './ci-scrub.mjs';

test('the home folder and the host name are replaced', () => {
  assert.equal(
    scrub('wrote /Users/someone/.hobo/ci/x.log on airbook, twice: airbook', '/Users/someone', 'airbook'),
    'wrote ~/.hobo/ci/x.log on the-host, twice: the-host',
  );
});

test('every match of every private pattern is replaced', () => {
  const text = [
    'ssh mac.tail1234.ts.net and box.tail1234.ts.net',
    'at 100.101.102.103',
    'mail someone@gsquared.app',
    'in /Users/other/Hobo and /Users/third/x',
  ].join('\n');
  const scrubbed = scrub(text, '/Users/someone', 'airbook');
  for (const [pattern, what] of privatePatterns) assert.ok(!pattern.test(scrubbed), `still holds ${what}: ${scrubbed}`);
  assert.equal(scrubbed.match(/\[private\]/g).length, 6);
});

test('a guest path and an example address stay', () => {
  const text = 'cp /Users/hobo/a to someone@example.com at 10.0.0.2';
  assert.equal(scrub(text, '/Users/someone', 'airbook'), text);
});
