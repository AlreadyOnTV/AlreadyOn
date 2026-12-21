// Synthetic per-origin storage and playback outcomes exercise persistence without live browser data.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { clampAutoHeight, learnedQualityHeight, QUALITY_STORAGE_KEY, readQualityPreference, updateQualityPreference } from '../src/playback/qualityPreference.ts';

function device(values = new Map<string, string>()) {
  Object.defineProperty(globalThis, 'localStorage', { configurable: true, value: {
    getItem: (key: string) => values.get(key) ?? null,
    setItem: (key: string, value: string) => values.set(key, value),
  } });
  return values;
}

test('fresh, malformed and unsupported settings have safe defaults', () => {
  const values = device();
  assert.deepEqual(readQualityPreference(), { selection: 0, autoHeight: 720 });
  for (const raw of ['invalid JSON', 'null', '[]', '{"selection":999,"autoHeight":240}', '{"selection":"1080","autoHeight":1e999}']) {
    values.set(QUALITY_STORAGE_KEY, raw);
    assert.deepEqual(readQualityPreference(), { selection: 0, autoHeight: 720 });
  }
  values.set(QUALITY_STORAGE_KEY, '{"selection":0,"autoHeight":1080}');
  assert.deepEqual(readQualityPreference(), { selection: 0, autoHeight: 1080 });
});

test('selection and learned quality persist independently on the same browser origin', () => {
  const saved = device();
  updateQualityPreference({ selection: 480 });
  updateQualityPreference({ autoHeight: 480 });
  assert.deepEqual(JSON.parse(saved.get(QUALITY_STORAGE_KEY)!), { selection: 480, autoHeight: 480 });
  updateQualityPreference({ selection: 0 });
  assert.deepEqual(readQualityPreference(), { selection: 0, autoHeight: 480 });
  device();
  assert.deepEqual(readQualityPreference(), { selection: 0, autoHeight: 720 });
  device(saved);
  assert.deepEqual(readQualityPreference(), { selection: 0, autoHeight: 480 });
  assert.equal(clampAutoHeight(2160, 1080), 1080);
  assert.equal(clampAutoHeight(720, 640), 480);
});

test('successful upgrades, downgrades and server caps teach subsequent tunes without mistaking low sources for limits', () => {
  const learned = (previous: number, requested: number, source: number, output: number) =>
    learnedQualityHeight(previous, requested, source, output, 2160);
  assert.equal(learned(720, 1080, 2160, 1080), 1080);
  assert.equal(learned(1080, 2160, 2160, 2160), 2160);
  assert.equal(learned(2160, 1080, 2160, 1080), 1080);
  assert.equal(learned(1080, 1080, 2160, 480), 480);
  assert.equal(learned(1080, 1080, 480, 480), 1080);
  assert.equal(learned(1080, 1080, 450, 432), 1080);
  assert.equal(learned(360, 1080, 480, 480), 480);
  assert.equal(learned(1080, 1080, 2160, 0), 1080);
  assert.equal(learned(720, 720, 2160, 2160), 2160);
});

test('a blocked preference store retains changes in memory for this visit', () => {
  device();
  Object.defineProperty(globalThis, 'localStorage', { configurable: true, get() { throw new Error('disabled'); } });
  updateQualityPreference({ selection: 1080, autoHeight: 720 });
  assert.deepEqual(readQualityPreference(), { selection: 1080, autoHeight: 720 });
  updateQualityPreference({ autoHeight: 1080 });
  assert.deepEqual(readQualityPreference(), { selection: 1080, autoHeight: 1080 });
});
