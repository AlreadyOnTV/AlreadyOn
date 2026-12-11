// Auto playback uses asymmetric hysteresis to recover faster than it upgrades.
export interface PlaybackPressure {
  nowMs: number;
  bufferedSeconds: number;
  outputHeight: number;
  maxHeight?: number;
  stalled?: boolean;
  positionSeconds?: number;
  minHeight?: number;
  droppedVideoFrames?: number;
  totalVideoFrames?: number;
}

export interface AutoDecision {
  reason: "healthy" | "dropped_frames" | "buffering";
  bufferMs: number;
  bufferDropMs: number;
  droppedFrames: number;
  totalFrames?: number;
}

const AUTO_HEIGHTS = [240, 360, 480, 720, 1080];
const QUALITY_RUNGS = [...AUTO_HEIGHTS, 2160];
const SAMPLE_WINDOW_MS = 4_500;
const HEALTHY_WINDOWS_FOR_UPGRADE = 6;
const HEALTHY_WINDOWS_AFTER_DOWNSHIFT = 12;

// The encoder fits the source inside a 16:9 quality box. A wide film can
// fill the box horizontally while its actual height remains below the rung.
export function qualityRungHeight(width: number, height: number): number {
  const fittedHeight = Math.max(height, Math.round(width * 9 / 16));
  return QUALITY_RUNGS.find(rung => Math.abs(rung - fittedHeight) <= 2) ?? fittedHeight;
}

export class AutoQualityAdapter {
  private lastSample?: PlaybackPressure;
  private stallWindows = 0;
  private droppedFrameWindows = 0;
  private healthyWindows = 0;
  private recovering = false;
  decision?: AutoDecision;

  reset() {
    this.lastSample = undefined;
    this.decision = undefined;
    this.stallWindows = 0;
    this.droppedFrameWindows = 0;
    this.healthyWindows = 0;
  }

  upgradeFailed() {
    this.healthyWindows = 0;
    this.recovering = true;
  }

  observe(sample: PlaybackPressure, enabled: boolean): number | null {
    if (!enabled || !Number.isFinite(sample.bufferedSeconds) || sample.bufferedSeconds < 0) {
      this.reset();
      return null;
    }
    const previous = this.lastSample;
    if (previous && sample.nowMs - previous.nowMs < SAMPLE_WINDOW_MS) return null;
    const hasFrameDelta =
      previous !== undefined &&
      sample.droppedVideoFrames !== undefined &&
      sample.totalVideoFrames !== undefined &&
      previous.droppedVideoFrames !== undefined &&
      previous.totalVideoFrames !== undefined &&
      sample.droppedVideoFrames >= previous.droppedVideoFrames &&
      sample.totalVideoFrames >= previous.totalVideoFrames;
    const frameCount = hasFrameDelta
      ? sample.totalVideoFrames! - previous.totalVideoFrames!
      : 0;
    const dropped = hasFrameDelta ? sample.droppedVideoFrames! - previous.droppedVideoFrames! : 0;
    const framePressure = frameCount >= 30 && dropped / frameCount > 0.05;
    const draining = previous !== undefined && previous.bufferedSeconds - sample.bufferedSeconds > 2;
    const minimum = sample.minHeight ?? 360;
    const position = sample.positionSeconds;
    const priorPosition = previous?.positionSeconds;
    const stalled = sample.stalled === true && (position === undefined ||
      (priorPosition !== undefined && Math.abs(position - priorPosition) < 0.25));
    this.stallWindows = stalled ? this.stallWindows + 1 : 0;
    this.droppedFrameWindows = !stalled && framePressure ? this.droppedFrameWindows + 1 : 0;
    const healthy = !stalled && sample.bufferedSeconds >= 3 && !draining && !framePressure;
    this.healthyWindows = healthy ? this.healthyWindows + 1 : 0;
    this.lastSample = sample;
    const recordDecision = (cause: AutoDecision["reason"]) => {
      this.decision = {
        reason: cause,
        bufferMs: Math.round(sample.bufferedSeconds * 1000),
        bufferDropMs: Math.round(((previous?.bufferedSeconds ?? sample.bufferedSeconds) - sample.bufferedSeconds) * 1000),
        droppedFrames: hasFrameDelta ? sample.droppedVideoFrames! - previous.droppedVideoFrames! : 0,
        totalFrames: frameCount,
      };
    };

    const reason = this.stallWindows >= 2 ? "buffering"
      : this.droppedFrameWindows >= 3 ? "dropped_frames" : undefined;
    if (reason) {
      this.stallWindows = 0;
      this.droppedFrameWindows = 0;
      const next = [...AUTO_HEIGHTS].reverse().find(height => height < sample.outputHeight && height >= minimum);
      if (next !== undefined) {
        this.recovering = true;
        recordDecision(reason);
      }
      return next ?? null;
    }
    const required = this.recovering ? HEALTHY_WINDOWS_AFTER_DOWNSHIFT : HEALTHY_WINDOWS_FOR_UPGRADE;
    if (this.healthyWindows >= required) {
      const maximum = sample.maxHeight ?? sample.outputHeight;
      const next = AUTO_HEIGHTS.find(height => height > sample.outputHeight && height <= maximum);
      if (next !== undefined) {
        this.healthyWindows = 0;
        this.recovering = false;
        recordDecision("healthy");
      }
      return next ?? null;
    }
    return null;
  }
}
