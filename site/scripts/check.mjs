// Checks the docs pages before the site is built (npm run build) and in make test: every feature
// file has its frontmatter and an order of its own, every relative link goes to a file that is
// there, every image is in docs/images, and no page holds what must stay private. The site is
// public, and is built from the whole repo.
// Usage: node site/scripts/check.mjs
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { posix } from 'node:path';
import { pathToFileURL } from 'node:url';
import { featuresDir, imagesDir, loadFeatures, repoRoot, resolveLink, siteDir } from './features.mjs';

// What a public page must never hold, each with why. A page's own examples use /Users/me on the
// host and /Users/hobo in a guest, and example.com for an address.
export const privatePatterns = [
  [/[a-z0-9-]+\.ts\.net\b/i, 'a tailnet name'],
  [/\b100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}\b/, 'a Tailscale address'],
  [/[\w.+-]+@(?!example\.)[\w-]+\.[\w.]+/i, 'an email address'],
  [/\/Users\/(?!(me|you|hobo)\b)[\w.-]+/, 'a home folder'],
];

/**
 * The problems in one page, as lines to print. `file` is repo-relative, and `exists` says
 * whether a repo-relative path is a file.
 */
export function pageProblems(file, text, exists) {
  const problems = [];
  const lines = text.split('\n');
  lines.forEach((line, index) => {
    const where = `${file}:${index + 1}`;
    for (const [pattern, what] of privatePatterns) {
      if (pattern.test(line)) problems.push(`${where}: holds ${what}`);
    }
    // Inline links and images, and a reference-style link's definition ([name]: target), which
    // is a link too.
    const targets = [...line.matchAll(/(!?)\[[^\]]*\]\(([^)\s]+)/g)];
    const definition = line.match(/^ {0,3}\[[^\]]+\]:\s*<?([^\s>]+)/);
    if (definition) targets.push([, '', definition[1]]);
    for (const [, bang, target] of targets) {
      if (bang) {
        const image = posix.normalize(posix.join(posix.dirname(file), target));
        if (!image.startsWith(`${imagesDir}/`)) problems.push(`${where}: the image ${target} is not in ${imagesDir}`);
        else if (!exists(image)) problems.push(`${where}: the image ${target} is missing`);
        continue;
      }
      // The file a relative link names, as a repo path: the site rewrites it to a page or to the
      // file on GitHub, and either is broken when the file is not there.
      const resolved = resolveLink(file, target, { page: (slug) => `${featuresDir}/${slug}.md`, repoFile: (path) => path });
      if (resolved === target) continue; // an absolute URL, a site path or an anchor
      if (!exists(resolved.split('#')[0])) problems.push(`${where}: the link to ${target} goes to a file that is missing`);
    }
  });
  return problems;
}

function pageFiles() {
  const list = (dir, pattern) =>
    readdirSync(posix.join(repoRoot, dir)).filter((name) => pattern.test(name)).map((name) => posix.join(dir, name));
  return [...list(siteDir, /\.mdx?$/), ...list(featuresDir, /\.md$/)];
}

function main() {
  const problems = [];
  try {
    loadFeatures();
  } catch (error) {
    problems.push(error.message);
  }
  const exists = (path) => existsSync(posix.join(repoRoot, path));
  for (const file of pageFiles()) {
    problems.push(...pageProblems(file, readFileSync(posix.join(repoRoot, file), 'utf8'), exists));
  }
  if (problems.length > 0) {
    console.error(problems.join('\n'));
    process.exit(1);
  }
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) main();
