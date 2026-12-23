'use strict';

// Keep experimental sampling checks aligned with the production loudness contract.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const { measurement, analysisArgs } = require('../benchmark-loudness.cjs');

test('sample duration bounds input decoding and selects one audio stream', () => {
  for (const seconds of [60, 300, 12.35]) {
    const args = analysisArgs('/media/file with spaces.mkv', 3, seconds);
    assert.ok(args.indexOf('-t') < args.indexOf('-i'));
    assert.equal(args[args.indexOf('-t') + 1], String(seconds));
    assert.equal(args[args.indexOf('-map') + 1], '0:3');
    for (const flag of ['-vn', '-sn', '-dn']) assert.ok(args.includes(flag));
  }
  assert.ok(!analysisArgs('/media/file.mkv', 0, 0).includes('-t'));
});

test('benchmark filter remains identical to production analysis', () => {
  const worker = fs.readFileSync(path.join(__dirname, '../../server/internal/loudness/worker.go'), 'utf8');
  const constants = fs.readFileSync(path.join(__dirname, '../../server/internal/loudness/loudness.go'), 'utf8');
  const args = analysisArgs('file.mkv', 0, 300);
  const filter = args[args.indexOf('-af') + 1];
  const downmix = /const Downmix = "([^"]+)"/.exec(constants)[1];
  assert.equal(filter, `${downmix},ebur128=peak=true:framelog=verbose`);
  assert.match(worker, /Downmix\s*\+\s*",ebur128=peak=true:framelog=verbose"/);
  assert.ok(constants.includes('const Target = -16.0'));
});

function summary(integrated, peak) {
  return `Summary:\n  Integrated loudness:\n    I: ${integrated} LUFS\n    Threshold: -34.0 LUFS\n  Loudness range:\n    LRA: 3.0 LU\n    Threshold: -44.0 LUFS\n  True peak:\n    Peak: ${peak} dBFS\n`;
}

test('measurement reports the correction required for the target loudness', () => {
  const result = measurement(summary(-24, -4));
  assert.equal(result.status, 'ready');
  assert.equal(result.gainDB, 8);
});

test('silence cannot be treated as a usable sample', () => {
  assert.deepEqual(measurement(summary(-70, '-inf')), { status: 'silent' });
});

test('malformed and non-finite measurements are rejected', () => {
  for (const raw of ['no summary', 'Summary:', summary('NaN', -4), summary(-24, '-inf'), summary(1, -4)]) {
    assert.throws(() => measurement(raw));
  }
});
