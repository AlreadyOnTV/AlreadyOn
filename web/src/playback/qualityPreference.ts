// Quality is local to this browser and server origin. Keep the selected mode
// separate from the last proven startup ceiling so Auto can continue adapting.
export const QUALITY_STORAGE_KEY = 'alreadyon.playbackQuality';
const RUNGS = [360, 480, 720, 1080, 2160];
const DEFAULT_AUTO_HEIGHT = 720;

interface QualityPreference {
  selection: number;
  autoHeight: number;
}

const defaults: QualityPreference = { selection: 0, autoHeight: DEFAULT_AUTO_HEIGHT };
let memory = defaults;
let failedWrite = false;
const validRung = (height: unknown): height is number => typeof height === 'number' && RUNGS.includes(height);

export function readQualityPreference(): QualityPreference {
  if (failedWrite) return memory;
  let raw: string | null;
  try {
    raw = localStorage.getItem(QUALITY_STORAGE_KEY);
  } catch {
    return memory;
  }
  try {
    const saved = raw && raw.length < 128 ? JSON.parse(raw) : null;
    memory = {
      selection: validRung(saved?.selection) ? saved.selection : 0,
      autoHeight: validRung(saved?.autoHeight) ? saved.autoHeight : DEFAULT_AUTO_HEIGHT,
    };
  } catch {
    memory = defaults;
  }
  return memory;
}

export function updateQualityPreference(change: Partial<QualityPreference>): void {
  const previous = readQualityPreference();
  const next = {
    selection: change.selection === 0 || validRung(change.selection) ? change.selection : previous.selection,
    autoHeight: validRung(change.autoHeight) ? change.autoHeight : previous.autoHeight,
  };
  if (next.selection === previous.selection && next.autoHeight === previous.autoHeight) return;
  memory = next;
  try {
    localStorage.setItem(QUALITY_STORAGE_KEY, JSON.stringify(next));
    failedWrite = false;
  } catch {
    failedWrite = true;
  }
}

export function clampAutoHeight(height: number, maximum: number): number {
  return RUNGS.findLast(rung => rung <= Math.min(height, maximum)) ?? RUNGS[0];
}

export function learnedQualityHeight(previous: number, requested: number, source: number, output: number, maximum: number): number {
  if (![requested, source, output, maximum].every(Number.isFinite) || requested <= 0 || source <= 0 || output < RUNGS[0]) return previous;
  const actual = clampAutoHeight(output, maximum);
  // A lower-resolution title does not establish a lower device limit. A
  // successful pressure-driven downshift or server/network fallback does.
  if (actual < previous && source < requested && clampAutoHeight(source, maximum) <= actual) return previous;
  return actual;
}
