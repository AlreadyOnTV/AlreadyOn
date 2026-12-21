// Device-local active profile and approved playback preferences. Shared
// application settings remain server-side.
import { VOLUME_KEY_PREFIX } from '../playback/volumePreference';
import { PLAYBACK_CACHE_KEY } from '../playback/deviceCache';
import { QUALITY_STORAGE_KEY } from '../playback/qualityPreference';
const ACTIVE_PROFILE_KEY = 'alreadyon.currentUserId';

export function readActiveProfileId(): number | null {
  try {
    const n = Number(localStorage.getItem(ACTIVE_PROFILE_KEY));
    return Number.isInteger(n) && n > 0 ? n : null;
  } catch {
    return null;
  }
}

export function writeActiveProfileId(id: number): void {
  try {
    localStorage.setItem(ACTIVE_PROFILE_KEY, String(id));
  } catch {
    // storage may be disabled (private browsing); the choice just won't persist
  }
}

// Earlier versions kept profiles, themes and Server-tab choices in the
// browser. The server owns them now and nothing imports them, so drop the
// leftovers.
export function clearLegacyStorage(): void {
  try {
    for (const key of Object.keys(localStorage)) {
      if (key.startsWith('alreadyon.') && key !== ACTIVE_PROFILE_KEY && key !== PLAYBACK_CACHE_KEY && key !== QUALITY_STORAGE_KEY && !key.startsWith(VOLUME_KEY_PREFIX)) {
        localStorage.removeItem(key);
      }
    }
  } catch {
    // ignore
  }
}
