// node --test site/scripts/*.test.mjs (make site-test): pageProblems decides what may be on the
// public site, and a wrong answer is a broken link or a leak, not a build failure.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { pageProblems } from './check.mjs';

const from = 'docs/features/clones.md';
const everyFile = () => true;

test('a page is refused for a link to a missing file or an image outside docs/images', () => {
  const text = '[design](../gone.md) [page](./gone.md#x) ![icon](../../assets/logo-light.svg)';
  const exists = (path) => !path.endsWith('gone.md');
  assert.deepEqual(pageProblems(from, text, exists), [
    `${from}:1: the link to ../gone.md goes to a file that is missing`,
    `${from}:1: the link to ./gone.md#x goes to a file that is missing`,
    `${from}:1: the image ../../assets/logo-light.svg is not in docs/images`,
  ]);
});

test('a link is checked by the file it names, without its anchor', () => {
  const seen = [];
  const exists = (path) => { seen.push(path); return true; };
  pageProblems(from, '[a](./snapshots.md#ephemeral) [b](../design.md) [c](../../README.md)', exists);
  assert.deepEqual(seen, ['docs/features/snapshots.md', 'docs/design.md', 'README.md']);
});

test('a reference-style link is checked as an inline one is', () => {
  assert.deepEqual(pageProblems(from, '[design]: ../gone.md', () => false), [
    `${from}:1: the link to ../gone.md goes to a file that is missing`,
  ]);
  assert.deepEqual(pageProblems(from, '  [snap]: <./snapshots.md#x> "Snapshots"', everyFile), []);
});

test('a page may link to pages, repo files and the web, and show images that are in docs/images', () => {
  const text = '[snap](./snapshots.md#x) [design](../design.md) [web](https://example.com/) [top](#ephemeral-vms) ![shot](../images/linux-desktop.png)';
  assert.deepEqual(pageProblems(from, text, everyFile), []);
  assert.deepEqual(pageProblems(from, '![gone](../images/gone.png)', () => false), [
    `${from}:1: the image ../images/gone.png is missing`,
  ]);
});

test('a page is refused for what must stay private', () => {
  const leaks = [
    'hobo ssh studio.tail1234.ts.net',
    'connect to 100.101.102.103',
    'Write to someone@company.com',
    'cd /Users/greg/src',
  ];
  for (const leak of leaks) assert.equal(pageProblems(from, leak, everyFile).length, 1, leak);
});

test("what a page says in place of a private value, and a guest's own paths, are not taken for one", () => {
  const fine = [
    'git config user.email you@example.com',
    '/Users/me/ubuntu-20261108-162240.png',
    'destination = "/Users/hobo/.zshrc"',
    'cd /Users/you/src',
    'the agent listens at 127.0.0.1',
  ];
  for (const line of fine) assert.deepEqual(pageProblems(from, line, everyFile), [], line);
});
