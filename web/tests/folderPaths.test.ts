// Folder fields accept Linux/Docker and Windows server paths alike.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { isAbsoluteServerPath, parentServerPath } from '../src/pages/admin/folderPaths.ts';

test('absolute POSIX, drive-letter and UNC paths are accepted', () => {
  for (const path of ['/data/media', '/', 'C:\\Media', 'd:/Videos', '\\\\nas\\media', '\\\\nas\\media\\TV']) {
    assert.equal(isAbsoluteServerPath(path), true, path);
  }
});

test('relative and incomplete paths are rejected', () => {
  for (const path of ['media', './media', 'C:', 'C:media', '\\\\nas', '\\Media', '']) {
    assert.equal(isAbsoluteServerPath(path), false, path);
  }
});

test('parents stop at filesystem and drive roots', () => {
  assert.equal(parentServerPath('/data/media/'), '/data');
  assert.equal(parentServerPath('/data'), '/');
  assert.equal(parentServerPath('/'), '');
  assert.equal(parentServerPath('C:\\Media\\TV'), 'C:\\Media');
  assert.equal(parentServerPath('C:\\Media'), 'C:\\');
  assert.equal(parentServerPath('C:\\'), '');
  assert.equal(parentServerPath('\\\\nas\\media\\TV'), '\\\\nas\\media');
});
