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

const QUALITY_RUNGS = [240, 360, 480, 720, 1080, 2160];
const SAMPLE_WINDOW_MS = 4_500;
const HEALTHY_WINDOWS_FOR_UPGRADE = 6;
const HEALTHY_WINDOWS_AFTER_DOWNSHIFT = 12;

export function manualQualityChoices(sourceHeight: number, maximum: number, minimum = 360): number[] {
  return QUALITY_RUNGS.filter(height => height >= minimum && height <= Math.min(sourceHeight, maximum)).reverse();
}

export function qualityDowngradeMessage(requested: number, sourceHeight: number, outputHeight: number, serverLimited: boolean): string {
  if (!serverLimited || requested <= 0 || outputHeight <= 0 || outputHeight >= Math.min(requested, sourceHeight)) return "";
  const label = (height: number) => height === 2160 ? "4K" : `${height}p`;
  return `The server cannot handle the selected ${label(requested)} quality. Downgrading to ${label(outputHeight)}…`;
}

// The encoder fits the source inside a 16:9 quality box. A wide film can
// fill the box horizontally while its actual height remains below the rung.
// The rung Auto stays at for the rest of a program after a step up from output
// toward requested was refused as unavailable, or produced a same-program
// candidate no higher than output; null when nothing was learned.
export function refusedUpgradeLimit(requested: number, output: number, unavailable: boolean, candidate?: number): number | null {
  return output > 0 && requested > output && (unavailable || (candidate !== undefined && candidate > 0 && candidate <= output)) ? output : null;
}

export function qualityRungHeight(width: number, height: number): number {
  const fittedHeight = Math.max(height, Math.round(width * 9 / 16));
  return QUALITY_RUNGS.find(rung => Math.abs(rung - fittedHeight) <= 2) ?? fittedHeight;
}

export function currentQualityLabel(width: number, height: number): string | null {
  if (width <= 0 || height <= 0) return null;
  const fittedHeight = qualityRungHeight(width, height);
  const rung = QUALITY_RUNGS.reduce((closest, candidate) =>
    Math.abs(candidate - fittedHeight) < Math.abs(closest - fittedHeight) ? candidate : closest);
  return rung === 2160 ? "4k" : `${rung}p`;
}

export class AutoQualityAdapter {
  private lastSample?: PlaybackPressure;
  private stallWindows = 0;
  private droppedFrameWindows = 0;
  private healthyWindows = 0;
  private recovering = false;
  decision?: AutoDecision;

  reset(newWatch = false) {
    if (newWatch) this.recovering = false;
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
    // Native playback estimates this count from the stream frame rate and sample interval.
    const framePressure = hasFrameDelta && dropped >= Math.max(6, Math.ceil(frameCount * 0.05));
    const minimum = sample.minHeight ?? 360;
    const position = sample.positionSeconds;
    const priorPosition = previous?.positionSeconds;
    const stalled = sample.stalled === true && (position === undefined || priorPosition === undefined ||
      Math.abs(position - priorPosition) < 0.25);
    this.stallWindows = stalled ? this.stallWindows + 1 : 0;
    this.droppedFrameWindows = !stalled && framePressure ? this.droppedFrameWindows + 1 : 0;
    // A live segment refill can briefly leave less than three seconds buffered.
    const healthy = !stalled && sample.bufferedSeconds >= 2 && !framePressure;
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
      const next = [...QUALITY_RUNGS].reverse().find(height => height < sample.outputHeight && height >= minimum);
      if (next !== undefined) {
        this.recovering = true;
        recordDecision(reason);
      }
      return next ?? null;
    }
    const required = this.recovering ? HEALTHY_WINDOWS_AFTER_DOWNSHIFT : HEALTHY_WINDOWS_FOR_UPGRADE;
    if (this.healthyWindows >= required) {
      const maximum = sample.maxHeight ?? sample.outputHeight;
      const next = QUALITY_RUNGS.find(height => height > sample.outputHeight && height <= maximum);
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
