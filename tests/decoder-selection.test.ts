import assert from 'node:assert/strict';
import test from 'node:test';
import {
  buildDecoderAttemptOrder,
  canFallbackToFfmpeg,
  selectPrimaryDecoderEngine
} from '../entry/src/main/ets/utils/DecoderSelection.ts';

test('uses FFmpeg for Qingting transport and native for ordinary radio', () => {
  assert.equal(selectPrimaryDecoderEngine('http://lhttp.qingting.fm/live/4915/64k.mp3'), 'ffmpeg');
  assert.equal(selectPrimaryDecoderEngine('http://lhttp.qtfm.cn/live/4915/64k.mp3'), 'ffmpeg');
  assert.equal(
    selectPrimaryDecoderEngine(
      'http://ytlive.radio.cn/130/radios/10644/index_10644.m3u8?type=1&key=test'
    ),
    'ffmpeg'
  );
  assert.equal(
    selectPrimaryDecoderEngine('https://ls-hw.qtfm.cn/live/4915/64k.m3u8?format=aac'),
    'ffmpeg'
  );
  assert.equal(selectPrimaryDecoderEngine('http://radiolive.nz936.com:8443/fm994'), 'native');
  assert.equal(selectPrimaryDecoderEngine('http://stream.ginnet.cloud/live/fm/playlist.m3u8'), 'native');
});

test('uses managed FFmpeg for known incompatible and seven-second-segment HLS hosts', () => {
  assert.equal(
    selectPrimaryDecoderEngine('https://wowza1.ner.gov.tw/TPFM/1/playlist.m3u8'),
    'ffmpeg'
  );
  assert.equal(
    selectPrimaryDecoderEngine('http://live.xmcdn.com/live/2628/64.m3u8'),
    'ffmpeg'
  );
  assert.equal(
    selectPrimaryDecoderEngine('http://live.xmcdn.com:80/live/2628/64.m3u8'),
    'ffmpeg'
  );
  assert.equal(
    selectPrimaryDecoderEngine('http://live.ximalaya.com/radio-first-page-app/live/151/64.m3u8'),
    'ffmpeg'
  );
  assert.equal(
    selectPrimaryDecoderEngine('http://live.ximalaya.com:80/radio-first-page-app/live/151/64.m3u8'),
    'ffmpeg'
  );
});

test('falls back to FFmpeg after a native decoder failure only for supported audio', () => {
  assert.equal(canFallbackToFfmpeg(true), true);
  assert.equal(canFallbackToFfmpeg(false), false);
});

test('tries the opposite decoder once on the same line', () => {
  assert.deepEqual(
    buildDecoderAttemptOrder('http://lhttp.qingting.fm/live/4915/64k.mp3', true),
    ['ffmpeg', 'native']
  );
  assert.deepEqual(
    buildDecoderAttemptOrder('https://wowza1.ner.gov.tw/TPFM/1/playlist.m3u8', true),
    ['ffmpeg', 'native']
  );
});

test('does not schedule an FFmpeg fallback for unsupported input', () => {
  assert.deepEqual(
    buildDecoderAttemptOrder('https://example.com/unsupported.bin', false),
    ['native']
  );
});
