import { common } from '@kit.AbilityKit';
import { audio } from '@kit.AudioKit';
import { BusinessError } from '@kit.BasicServicesKit';
import ffmpeg from 'libqyfm_ffmpeg.so';
import { AudioPcmQueue, AudioPcmQueueReader } from '../utils/AudioPcmQueue';
import {
  pcmStartWatermark,
  pcmQueueDurationSeconds,
  shouldDecodeBatchedInput,
  shouldReconnectAfterPause,
  shouldStartPcmRenderer
} from '../utils/FfmpegDecodePolicy';
import { inferAudioCodecFromUrl, isProgressiveAudioUrl } from '../utils/IcyMetadata';
import { shouldUseManagedHlsReader } from '../utils/HlsPlaylist';
import { HlsStreamReader } from './HlsStreamReader';
import { IcecastStreamRelay } from './IcecastStreamRelay';

export type FfmpegPlayerState = 'buffering' | 'playing' | 'paused' | 'interrupted' | 'stopped' | 'error';

export interface FfmpegPlayerCallbacks {
  onState: (state: FfmpegPlayerState, message?: string) => void;
  onInterruptionBegin: () => void;
  onInterruptionEnd: () => void;
}

export class FfmpegAudioPlayer {
  private callbacks: FfmpegPlayerCallbacks;
  private context: common.UIAbilityContext | undefined = undefined;
  private relay: IcecastStreamRelay | undefined = undefined;
  private hlsReader: HlsStreamReader | undefined = undefined;
  private sourceUrl: string = '';
  private renderer: audio.AudioRenderer | undefined = undefined;
  private decoderHandle: number = -1;
  private pcmQueue: AudioPcmQueue = new AudioPcmQueue(
    ffmpeg.outputSampleRate() * ffmpeg.outputChannels() * 4 *
      pcmQueueDurationSeconds(false, false)
  );
  private pcmReader: AudioPcmQueueReader = new AudioPcmQueueReader(this.pcmQueue);
  private compressedQueue: AudioPcmQueue = new AudioPcmQueue(256 * 1024);
  private decodeTask: Promise<void> | undefined = undefined;
  private creatingRenderer: boolean = false;
  private rendererTask: Promise<void> | undefined = undefined;
  private releaseTask: Promise<void> | undefined = undefined;
  private outputStopTask: Promise<void> | undefined = undefined;
  private stoppingRenderer: audio.AudioRenderer | undefined = undefined;
  private paused: boolean = false;
  private interrupted: boolean = false;
  private stopped: boolean = false;
  private fastStart: boolean = true;
  private largeBuffer: boolean = false;
  private managedHls: boolean = false;
  private restartAfterInterruption: boolean = false;
  private pcmUnderrunEvents: number = 0;
  private lastPcmUnderrunLogAt: number = 0;
  private networkInputBytes: number = 0;
  private decodedInputBytes: number = 0;
  private decodedOutputBytes: number = 0;
  private lastMetricsLogAt: number = 0;

  private readonly audioInterruptListener = (event: audio.InterruptEvent): void => {
    const begin = event.eventType === audio.InterruptType.INTERRUPT_TYPE_BEGIN;
    if (begin && (event.hintType === audio.InterruptHint.INTERRUPT_HINT_PAUSE ||
      event.hintType === audio.InterruptHint.INTERRUPT_HINT_STOP)) {
      this.interrupted = true;
      this.callbacks.onInterruptionBegin();
      this.pauseForInterruption().catch((error: BusinessError) => {
        console.error(`FFmpeg 音频中断暂停失败: ${error.message ?? '未知错误'}`);
      });
    } else if (!begin && event.hintType === audio.InterruptHint.INTERRUPT_HINT_RESUME &&
      this.interrupted) {
      this.interrupted = false;
      this.callbacks.onInterruptionEnd();
    }
  };

  private readonly writeDataListener = (
    buffer: ArrayBuffer
  ): audio.AudioDataCallbackResult => {
    const output = new Uint8Array(buffer);
    if (this.paused || this.stopped) {
      output.fill(0);
    } else {
      const written = this.pcmReader.readInto(output);
      if (written < output.length) {
        this.pcmUnderrunEvents++;
        const now = Date.now();
        if (now - this.lastPcmUnderrunLogAt >= 1000) {
          this.lastPcmUnderrunLogAt = now;
          console.info(
            `PCM 欠载 #${this.pcmUnderrunEvents}: 缺少${output.length - written}字节, ` +
            `剩余${this.pcmQueue.byteLength}字节`
          );
        }
      }
    }
    return audio.AudioDataCallbackResult.VALID;
  };

  constructor(callbacks: FfmpegPlayerCallbacks) {
    this.callbacks = callbacks;
  }

  static supports(url: string): boolean {
    return isProgressiveAudioUrl(url) || shouldUseManagedHlsReader(url);
  }

  async start(
    context: common.UIAbilityContext,
    url: string,
    fastStart: boolean = true,
    largeBuffer: boolean = false
  ): Promise<void> {
    this.context = context;
    this.releaseTask = undefined;
    this.outputStopTask = undefined;
    this.stoppingRenderer = undefined;
    this.stopped = false;
    this.paused = false;
    this.fastStart = fastStart;
    this.largeBuffer = largeBuffer;
    this.sourceUrl = url;
    const managedHls = shouldUseManagedHlsReader(url);
    this.managedHls = managedHls;
    const pcmQueueSeconds = pcmQueueDurationSeconds(managedHls, largeBuffer);
    this.pcmQueue = new AudioPcmQueue(
      ffmpeg.outputSampleRate() * ffmpeg.outputChannels() * 4 * pcmQueueSeconds
    );
    this.pcmReader = new AudioPcmQueueReader(this.pcmQueue);
    console.info(`FFmpeg PCM 缓冲窗口: ${pcmQueueSeconds}秒`);
    this.callbacks.onState('buffering');
    if (managedHls) {
      const hlsReader = new HlsStreamReader();
      this.hlsReader = hlsReader;
      try {
        await hlsReader.start(url, (chunk: Uint8Array): void => {
          this.enqueueDecodeChunk(chunk);
        });
        return;
      } catch (error) {
        const businessError = error as BusinessError;
        await this.release();
        throw new Error(businessError.message ?? 'FFmpeg HLS 输入连接失败');
      }
    }
    const relay = new IcecastStreamRelay();
    this.relay = relay;
    try {
      await relay.startStream(context, url, (chunk: Uint8Array): void => {
        this.enqueueDecodeChunk(chunk);
      });
    } catch (error) {
      const businessError = error as BusinessError;
      await this.release();
      throw new Error(businessError.message ?? 'FFmpeg 输入连接失败');
    }
  }

  async pause(): Promise<void> {
    this.paused = true;
    await this.release();
    this.callbacks.onState('paused');
  }

  async pauseForInterruption(): Promise<void> {
    this.paused = true;
    this.restartAfterInterruption = this.renderer === undefined;
    this.compressedQueue.clear();
    this.pcmQueue.clear();
    this.pcmReader.reset();
    const renderer = this.renderer;
    if (renderer !== undefined && renderer.state === audio.AudioState.STATE_RUNNING) {
      await renderer.pause();
    }
    this.callbacks.onState('interrupted');
  }

  async resume(): Promise<void> {
    this.paused = false;
    this.interrupted = false;
    if (this.restartAfterInterruption && !this.stopped) {
      this.restartAfterInterruption = false;
      const context = this.context;
      if (context !== undefined && this.sourceUrl.length > 0) {
        await this.release();
        await this.start(context, this.sourceUrl, this.fastStart, this.largeBuffer);
        return;
      }
    }
    if (shouldReconnectAfterPause(this.stopped)) {
      const releaseTask = this.releaseTask;
      if (releaseTask !== undefined) {
        await releaseTask;
      }
      const context = this.context;
      if (context !== undefined && this.sourceUrl.length > 0) {
        await this.start(context, this.sourceUrl, this.fastStart, this.largeBuffer);
      }
      return;
    }
    const renderer = this.renderer;
    if (renderer !== undefined && renderer.state === audio.AudioState.STATE_PAUSED) {
      await renderer.start();
      this.callbacks.onState('playing');
    }
  }

  async release(): Promise<void> {
    if (this.releaseTask !== undefined) {
      await this.releaseTask;
      return;
    }
    this.releaseTask = this.releaseInternal();
    await this.releaseTask;
  }

  async releaseForSwitch(): Promise<void> {
    const releaseTask = this.release();
    await this.stopOutput();
    releaseTask.catch((error: BusinessError): void => {
      console.error(`FFmpeg 切台后台清理失败: ${error.message ?? '未知错误'}`);
    });
  }

  private stopOutput(): Promise<void> {
    if (this.outputStopTask !== undefined) {
      return this.outputStopTask;
    }
    this.outputStopTask = this.stopOutputInternal();
    return this.outputStopTask;
  }

  private async stopOutputInternal(): Promise<void> {
    this.stopped = true;
    this.relay?.destroy();
    this.relay = undefined;
    this.hlsReader?.destroy();
    this.hlsReader = undefined;
    this.compressedQueue.clear();
    this.pcmQueue.clear();
    this.pcmReader.reset();
    const renderer = this.renderer;
    this.renderer = undefined;
    this.stoppingRenderer = renderer;
    if (renderer !== undefined) {
      try {
        renderer.off('audioInterrupt', this.audioInterruptListener);
        renderer.off('writeData', this.writeDataListener);
        if (renderer.state === audio.AudioState.STATE_RUNNING ||
          renderer.state === audio.AudioState.STATE_PAUSED) {
          await renderer.stop();
        }
      } catch (error) {
        const businessError = error as BusinessError;
        console.error(`FFmpeg AudioRenderer 停止失败: ${businessError.message ?? '未知错误'}`);
      }
    }
    this.callbacks.onState('stopped');
  }

  private async releaseInternal(): Promise<void> {
    await this.stopOutput();
    const decodeTask = this.decodeTask;
    if (decodeTask !== undefined) {
      try {
        await decodeTask;
      } catch (error) {
        const businessError = error as BusinessError;
        console.error(`FFmpeg 解码任务结束异常: ${businessError.message ?? '未知错误'}`);
      }
    }
    if (this.decoderHandle >= 0) {
      ffmpeg.destroyDecoder(this.decoderHandle);
      this.decoderHandle = -1;
    }
    const rendererTask = this.rendererTask;
    if (rendererTask !== undefined) {
      try {
        await rendererTask;
      } catch (error) {
        const businessError = error as BusinessError;
        console.error(`FFmpeg AudioRenderer 启动任务结束异常: ${businessError.message ?? '未知错误'}`);
      }
    }
    const renderer = this.stoppingRenderer;
    this.stoppingRenderer = undefined;
    if (renderer !== undefined) {
      try {
        await renderer.release();
      } catch (error) {
        const businessError = error as BusinessError;
        console.error(`FFmpeg AudioRenderer 释放失败: ${businessError.message ?? '未知错误'}`);
      }
    }
  }

  private codecForChunk(chunk: Uint8Array): string {
    const detected = this.relay?.detectedCodec() ??
      this.hlsReader?.detectedCodec() ??
      inferAudioCodecFromUrl(this.sourceUrl);
    if (detected === 'aac' && chunk.length >= 2 &&
      chunk[0] === 0x56 && (chunk[1] & 0xe0) === 0xe0) {
      return 'aac_latm';
    }
    return detected ?? 'mp3';
  }

  private enqueueDecodeChunk(chunk: Uint8Array): void {
    if (this.stopped || this.paused || chunk.length === 0) {
      return;
    }
    const copy = chunk.slice();
    this.networkInputBytes += copy.byteLength;
    this.compressedQueue.enqueue(copy.buffer);
    this.scheduleDecode();
  }

  private scheduleDecode(): void {
    if (this.decodeTask !== undefined || this.stopped || this.paused ||
      !shouldDecodeBatchedInput(this.compressedQueue.byteLength)) {
      return;
    }
    const task = this.processDecodeQueue();
    this.decodeTask = task;
    task.catch((error: BusinessError): void => {
      console.error(`FFmpeg 解码分片失败: ${error.message ?? '未知错误'}`);
      this.callbacks.onState('error', error.message ?? 'FFmpeg 解码失败');
    }).finally((): void => {
      if (this.decodeTask === task) {
        this.decodeTask = undefined;
      }
      if (this.compressedQueue.byteLength > 0 && !this.paused && !this.stopped) {
        this.scheduleDecode();
      }
    });
  }

  private async processDecodeQueue(): Promise<void> {
    while (!this.stopped && !this.paused &&
      shouldDecodeBatchedInput(this.compressedQueue.byteLength)) {
      const input = this.compressedQueue.dequeueCombined(8192);
      if (input === undefined) {
        return;
      }
      const decoderJustCreated = this.decoderHandle < 0;
      if (decoderJustCreated) {
        this.decoderHandle = ffmpeg.createDecoder(this.codecForChunk(new Uint8Array(input)));
      }
      const pcm = await ffmpeg.decodeAsync(this.decoderHandle, input, false);
      this.decodedInputBytes += input.byteLength;
      this.decodedOutputBytes += pcm.byteLength;
      if (this.stopped) {
        return;
      }
      if (pcm.byteLength > 0 && !this.paused) {
        this.handleDecodedPcm(pcm);
      }
    }
  }

  private handleDecodedPcm(pcm: ArrayBuffer): void {
    try {
      this.pcmQueue.enqueue(pcm);
      const now = Date.now();
      if (now - this.lastMetricsLogAt >= 15000) {
        this.lastMetricsLogAt = now;
        console.info(
          `FFmpeg 运行指标: 网络${this.networkInputBytes}字节, ` +
          `解码输入${this.decodedInputBytes}字节, 解码输出${this.decodedOutputBytes}字节, ` +
          `PCM余量${this.pcmQueue.byteLength}字节, 欠载${this.pcmUnderrunEvents}`
        );
      }
      if (this.renderer === undefined && !this.creatingRenderer &&
        shouldStartPcmRenderer(this.fastStart, this.pcmQueue.byteLength, this.managedHls)) {
        console.info(
          `FFmpeg PCM 安全水位已满足: ${this.pcmQueue.byteLength}/` +
          `${pcmStartWatermark(this.fastStart, this.managedHls)} 字节`
        );
        const task = this.createRenderer(this.decoderHandle).catch((error: BusinessError) => {
          this.callbacks.onState('error', error.message ?? 'AudioRenderer 启动失败');
        });
        this.rendererTask = task;
        task.then((): void => {
          if (this.rendererTask === task) {
            this.rendererTask = undefined;
          }
        });
      }
    } catch (error) {
      const businessError = error as BusinessError;
      this.callbacks.onState('error', businessError.message ?? 'PCM 处理失败');
    }
  }

  private async createRenderer(handle: number): Promise<void> {
    this.creatingRenderer = true;
    try {
      const sampleRate = ffmpeg.outputSampleRate();
      const channels = ffmpeg.outputChannels();
      const options: audio.AudioRendererOptions = {
        streamInfo: {
          samplingRate: sampleRate as audio.AudioSamplingRate,
          channels: channels as audio.AudioChannel,
          sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_F32LE,
          encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW
        },
        rendererInfo: {
          usage: audio.StreamUsage.STREAM_USAGE_MUSIC,
          rendererFlags: 0
        }
      };
      const renderer = await audio.createAudioRenderer(options);
      if (this.stopped || this.decoderHandle !== handle) {
        await renderer.release();
        return;
      }
      this.renderer = renderer;
      renderer.on('audioInterrupt', this.audioInterruptListener);
      renderer.on('writeData', this.writeDataListener);
      await renderer.start();
      if (!this.paused) {
        this.callbacks.onState('playing');
      }
    } finally {
      this.creatingRenderer = false;
    }
  }

}
