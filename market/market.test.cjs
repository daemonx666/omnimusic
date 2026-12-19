'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const { filterEntries, installUrl, sourceUrl, validEntry } = require('./app.js');
const root = path.resolve(__dirname, '..');
const text = fs.readFileSync(path.join(__dirname, 'catalog.js'), 'utf8');
const catalog = JSON.parse(text.slice(text.indexOf('window.OMNI_CATALOG = ') + 'window.OMNI_CATALOG = '.length).trim().replace(/;$/, ''));
const entries = catalog.entries;

test('generated directory matches authoritative local plugin metadata', () => {
  assert.equal(catalog.schemaVersion, 1);
  assert.ok(entries.length > 0);
  assert.ok(entries.every(validEntry));
  execFileSync('python3', ['-B', 'market/build_catalog.py', '--check', '--repo', catalog.repository, '--ref', catalog.ref], { cwd: root });
  for (const entry of entries.filter((item) => item.inspection === 'local')) {
    const relative = new URL(entry.source).pathname.split('/').slice(5).join('/');
    const manifest = JSON.parse(fs.readFileSync(path.join(root, relative, 'plugin.json'), 'utf8'));
    assert.equal(entry.id, manifest.id);
    assert.equal(entry.version, manifest.version);
    assert.deepEqual(entry.permissions, manifest.permissions || {});
  }
});

test('search includes author, capability and category with trimmed case-insensitive input', () => {
  const first = entries.find((entry) => entry.inspection === 'local');
  assert.ok(filterEntries(entries, { query: `  ${first.name.toUpperCase()}  ` }).some((entry) => entry.id === first.id));
  assert.ok(filterEntries(entries, { query: 'download' }).every((entry) => entry.capabilities.includes('download')));
  assert.ok(filterEntries(entries, { query: '皮肤' }).some((entry) => entry.categories.includes('skin')));
  for (const entry of entries.filter((item) => item.repo)) {
    assert.ok(filterEntries(entries, { query: entry.author }).some((item) => item.id === entry.id));
  }
});

test('only shipped examples carry local ZIP data, never third-party repositories', () => {
  for (const entry of entries) {
    if (entry.repo) {
      assert.equal(entry.exampleZip, undefined);
      assert.equal(validEntry({ ...entry, exampleZip: 'UEsDBAAA' }), false);
    } else {
      const bytes = Buffer.from(entry.exampleZip, 'base64');
      assert.equal(bytes.readUInt32LE(0), 0x04034b50);
      assert.equal(validEntry({ ...entry, exampleZip: 'javascript:alert(1)' }), false);
      assert.equal(validEntry({ ...entry, id: '../malformed' }), false);
    }
  }
});

test('filters combine and exclude unknown or incompatible platform claims', () => {
  const themes = filterEntries(entries, { platform: 'ios', category: 'skin', compatibility: 'review' });
  assert.ok(themes.length > 0);
  assert.ok(themes.every((entry) => entry.categories.includes('skin') && entry.platforms.includes('ios')));
  assert.equal(filterEntries(entries, { platform: 'ios', category: 'source' }).length, 0);
  const unknown = filterEntries(entries, { compatibility: 'unknown' });
  assert.ok(unknown.length > 0);
  assert.ok(unknown.every((entry) => entry.permissions === null && entry.version === null && entry.platforms === null));
  assert.equal(filterEntries(entries, { platform: 'android', compatibility: 'unknown' }).length, 0);
  assert.deepEqual(filterEntries(entries, { query: 'no-such-plugin-7db1d4' }), []);
  assert.equal(filterEntries(entries, {}).length, entries.length);
});

test('deep links match the application repo-only route and reject unsafe inputs', () => {
  const link = new URL(installUrl('owner/plugin.name'));
  assert.equal(link.protocol, 'omnimusic:');
  assert.equal(link.hostname, 'install-plugin');
  assert.equal(link.searchParams.get('repo'), 'owner/plugin.name');
  for (const bad of [null, '', 'owner', 'a/b/c', 'a/b?x=1', 'a/b#x', 'a/b\n', 'javascript:alert(1)', 'https://github.com/a/b']) assert.equal(installUrl(bad), null);
});

test('sources are HTTPS GitHub links without credentials or foreign origins', () => {
  assert.equal(sourceUrl('https://github.com/owner/repo'), 'https://github.com/owner/repo');
  for (const bad of ['javascript:alert(1)', 'http://github.com/a/b', 'https://github.com.evil.test/a', 'https://evil.test', 'https://user:pass@github.com/a/b', 'https://github.com:444/a/b']) assert.equal(sourceUrl(bad), null);
  assert.equal(validEntry({ ...entries[0], source: 'javascript:alert(1)' }), false);
  assert.equal(validEntry({ ...entries[0], categories: ['__proto__'] }), false);
});

test('site bundles local assets and renders plugin metadata without HTML execution', () => {
  const html = fs.readFileSync(path.join(__dirname, 'index.html'), 'utf8');
  const app = fs.readFileSync(path.join(__dirname, 'app.js'), 'utf8');
  const css = fs.readFileSync(path.join(__dirname, 'styles.css'), 'utf8');
  for (const match of html.matchAll(/(?:src|href)="([^"]+\.(?:js|css))"/g)) {
    assert.ok(!match[1].includes('://'));
    assert.ok(fs.existsSync(path.join(__dirname, match[1])));
  }
  assert.ok(html.includes("default-src 'none'"));
  assert.ok(html.includes('aria-live="polite"'));
  assert.ok(css.includes('prefers-reduced-motion'));
  assert.doesNotMatch(app, /\b(?:eval|fetch)\s*\(|innerHTML|insertAdjacentHTML|new\s+Function/);
});
