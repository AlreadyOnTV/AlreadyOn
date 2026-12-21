// Adaptation-state tests use controlled timestamps instead of browser timing.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { AutoQualityAdapter, currentQualityLabel, manualQualityChoices, qualityDowngradeMessage, qualityRungHeight, refusedUpgradeLimit } from '../src/playback/qualityAdaptation.ts';

test('Auto menu quality follows the closest display tier of the actual video', () => {
  assert.equal(currentQualityLabel(0, 0), null);
  assert.equal(currentQualityLabel(320, 240), '240p');
  assert.equal(currentQualityLabel(640, 360), '360p');
  assert.equal(currentQualityLabel(640, 480), '480p');
  assert.equal(currentQualityLabel(1280, 532), '720p');
  assert.equal(currentQualityLabel(1920, 800), '1080p');
  assert.equal(currentQualityLabel(3840, 1600), '4k');
});

test('manual quality tiers follow each streaming source and client, not the previous selection', () => {
  assert.deepEqual(manualQualityChoices(2160, 2160), [2160, 1080, 720, 480, 360]);
  assert.deepEqual(manualQualityChoices(qualityRungHeight(854, 480), 2160), [480, 360]);
  assert.deepEqual(manualQualityChoices(qualityRungHeight(854, 356), 2160), [480, 360]);
  assert.deepEqual(manualQualityChoices(2160, 720), [720, 480, 360]);
  assert.deepEqual(manualQualityChoices(0, 2160), []);
});

test('manual downgrade notices distinguish server limits from source and Auto quality', () => {
  assert.equal(qualityDowngradeMessage(1080, 2160, 720, true),
    'The server cannot handle the selected 1080p quality. Downgrading to 720p…');
  assert.equal(qualityDowngradeMessage(2160, 2160, 1080, true),
    'The server cannot handle the selected 4K quality. Downgrading to 1080p…');
  for (const args of [[0, 2160, 720, true], [1080, 480, 480, true], [720, 2160, 720, true],
    [1080, 2160, 720, false], [1080, 2160, 0, true]] as const) {
    assert.equal(qualityDowngradeMessage(...args), '');
  }
});

test('Auto holds shallow buffers until an actual persistent stall', () => {
  const adapter = new AutoQualityAdapter();
  const sample = (nowMs: number, stalled: boolean, positionSeconds: number) =>
    adapter.observe({ nowMs, bufferedSeconds: 1, stalled, positionSeconds, outputHeight: 1080 }, true);
  assert.equal(sample(0, false, 0), null);
  assert.equal(sample(5_000, true, 5), null);
  assert.equal(sample(10_000, true, 10), null);
  assert.equal(sample(15_000, false, 15), null);
  assert.equal(sample(20_000, true, 15), null);
  assert.equal(sample(25_000, true, 15), 720);
  assert.equal(adapter.decision?.reason, "buffering");
});

test('dropped frames trigger the same hysteresis', () => {
  const adapter = new AutoQualityAdapter();
  const sample = (nowMs: number, droppedVideoFrames: number) => adapter.observe({
    nowMs,
    bufferedSeconds: 5,
    outputHeight: 720,
    droppedVideoFrames,
    totalVideoFrames: nowMs / 33,
  }, true);
  assert.equal(sample(0, 0), null);
  assert.equal(sample(5_000, 20), null);
  assert.equal(sample(10_000, 40), null);
  assert.equal(sample(15_000, 60), 480);
  assert.equal(adapter.decision?.reason, "dropped_frames");
  assert.equal(adapter.decision?.droppedFrames, 20);
  assert.equal(sample(20_000, 80), null);
});

test('healthy windows reset a single bad window and explicit quality never adapts', () => {
  const adapter = new AutoQualityAdapter();
  const sample = (nowMs: number, bufferedSeconds: number, enabled = true) =>
    adapter.observe({ nowMs, bufferedSeconds, outputHeight: 1080 }, enabled);
  assert.equal(sample(0, 5), null);
  assert.equal(sample(5_000, 1), null);
  assert.equal(sample(10_000, 5), null);
  assert.equal(sample(15_000, 1, false), null);
  assert.equal(sample(20_000, 1, false), null);
});

test('six healthy samples permit one increase within the source ceiling', () => {
  const adapter = new AutoQualityAdapter();
  const sample = (nowMs: number, maxHeight: number) =>
    adapter.observe({ nowMs, bufferedSeconds: 5, outputHeight: 360, maxHeight }, true);
  for (let i = 1; i < 6; i++) assert.equal(sample(i * 5_000, 480), null);
  assert.equal(sample(30_000, 480), 480);
  for (let i = 7; i < 13; i++) assert.equal(sample(i * 5_000, 360), null);
});

test('normal segment variation within the live buffer target permits an upgrade', () => {
  const adapter = new AutoQualityAdapter();
  const sample = (nowMs: number, bufferedSeconds: number) =>
    adapter.observe({ nowMs, bufferedSeconds, outputHeight: 720, maxHeight: 1080 }, true);
  assert.equal(sample(5_000, 4.8), null);
  assert.equal(sample(10_000, 2.6), null);
  assert.equal(sample(15_000, 4.7), null);
  assert.equal(sample(20_000, 2.5), null);
  assert.equal(sample(25_000, 4.6), null);
  assert.equal(sample(30_000, 2.4), 1080);
});


test('a wide film steps up from its fitted quality rung', () => {
  const adapter = new AutoQualityAdapter();
  const outputHeight = qualityRungHeight(1280, 532);
  assert.equal(outputHeight, 720);
  assert.equal(qualityRungHeight(1920, 800), 1080);
  assert.equal(qualityRungHeight(854, 356), 480);
  assert.equal(qualityRungHeight(3838, 1600), 2160);
  const sample = (nowMs: number) => adapter.observe({ nowMs, bufferedSeconds: 4, outputHeight, maxHeight: 1080 }, true);
  for (let i = 1; i < 6; i++) assert.equal(sample(i * 5_000), null);
  assert.equal(sample(30_000), 1080);
});

test('a failed upgrade waits for recovery and Auto can advance to 4K', () => {
  const adapter = new AutoQualityAdapter();
  adapter.upgradeFailed();
  const sample = (nowMs: number) =>
    adapter.observe({ nowMs, outputHeight: 720, maxHeight: 2160, bufferedSeconds: 5 }, true);
  for (let i = 1; i < 12; i++) assert.equal(sample(i * 5_000), null);
  assert.equal(sample(60_000), 1080);
  adapter.reset();
  const sample1080 = (i: number, maxHeight: number) => adapter.observe({
    nowMs: i * 5_000, outputHeight: 1080, maxHeight, bufferedSeconds: 5,
  }, true);
  for (let i = 13; i < 18; i++) assert.equal(sample1080(i, 2160), null);
  assert.equal(sample1080(18, 2160), 2160);
  adapter.reset();
  for (let i = 19; i < 30; i++) {
    assert.equal(sample1080(i, 1080), null);
    assert.equal(adapter.decision, undefined);
  }
});

test('a steady shallow buffer holds quality without prompting an upgrade or downgrade', () => {
  const adapter = new AutoQualityAdapter();
  for (let i = 0; i < 12; i++) {
    assert.equal(adapter.observe({
      nowMs: i * 5_000, outputHeight: 720, maxHeight: 1080, bufferedSeconds: 1.9,
    }, true), null);
  }
});

test('a refused or flat step up limits Auto for the rest of the program', () => {
  assert.equal(refusedUpgradeLimit(2160, 1080, true), 1080);
  // An older server starts the duplicate conversion instead of refusing.
  assert.equal(refusedUpgradeLimit(2160, 1080, false, 1080), 1080);
  assert.equal(refusedUpgradeLimit(2160, 1080, false, 2160), null);
  // Capacity or network failures teach nothing about the program.
  assert.equal(refusedUpgradeLimit(2160, 1080, false), null);
  assert.equal(refusedUpgradeLimit(720, 1080, true), null);
});
