import assert from 'node:assert/strict';
import test from 'node:test';
import {
  pcmStartWatermark,
  pcmQueueDurationSeconds,
  shouldDecodeBatchedInput,
  shouldPrimeDecoder,
  shouldReconnectAfterPause,
  shouldStartPcmRenderer
} from '../entry/src/main/ets/utils/FfmpegDecodePolicy.ts';

test('primes only the first small compressed block on the UI thread', () => {
  assert.equal(shouldPrimeDecoder(true, 1400), true);
  assert.equal(shouldPrimeDecoder(true, 4096), true);
  assert.equal(shouldPrimeDecoder(true, 4097), false);
  assert.equal(shouldPrimeDecoder(false, 1400), false);
});

test('reconnects the live FFmpeg stream instead of resuming stale pause buffers', () => {
  assert.equal(shouldReconnectAfterPause(true), true);
  assert.equal(shouldReconnectAfterPause(false), true);
});

test('starts PCM output only after the configured live jitter waterline', () => {
  assert.equal(pcmStartWatermark(true), 96000);
  assert.equal(pcmStartWatermark(false), 768000);
  assert.equal(pcmStartWatermark(true, true), 96000);
  assert.equal(pcmStartWatermark(false, true), 1152000);
  assert.equal(shouldStartPcmRenderer(true, 95999), false);
  assert.equal(shouldStartPcmRenderer(true, 96000), true);
  assert.equal(shouldStartPcmRenderer(true, 95999, true), false);
  assert.equal(shouldStartPcmRenderer(true, 96000, true), true);
  assert.equal(shouldStartPcmRenderer(false, 767999), false);
  assert.equal(shouldStartPcmRenderer(false, 768000), true);
});

test('keeps a full seven-second HLS segment without discarding most of it', () => {
  assert.equal(pcmQueueDurationSeconds(false), 15);
  assert.equal(pcmQueueDurationSeconds(true), 15);
  assert.equal(pcmQueueDurationSeconds(false, true), 30);
  assert.equal(pcmQueueDurationSeconds(true, true), 30);
});

test('batches compressed live data before creating an async decode job', () => {
  assert.equal(shouldDecodeBatchedInput(8191), false);
  assert.equal(shouldDecodeBatchedInput(8192), true);
  assert.equal(shouldDecodeBatchedInput(12000), true);
});
