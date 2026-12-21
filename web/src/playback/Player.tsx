import { readVolume, writeVolume } from "./volumePreference";
import { usePlayerFullscreen } from "./usePlayerFullscreen";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import Hls from "hls.js";
import { APP_VERSION } from "../version";
import { apiFetch } from "../api/access";
import { clientCapabilities } from "./capabilities";
import { AutoQualityAdapter, currentQualityLabel, manualQualityChoices, qualityDowngradeMessage, qualityRungHeight, refusedUpgradeLimit, type AutoDecision } from "./qualityAdaptation";
import { clampAutoHeight, learnedQualityHeight, readQualityPreference, updateQualityPreference } from "./qualityPreference";
import { BROWSER_CODEC_MESSAGE, CodecHelp } from "./CodecHelp";
import { responsivePlaylistLoader } from "./playlistLoader";
import { PlayerControls } from "./PlayerControls";
import {
  PlaybackDetails,
  TRANSFER_WINDOW_MS,
  type FragmentStat,
  type Transfer,
} from "./PlaybackDetails";
import {
  cueAt,
  DEFAULT_SUBTITLE_LANGUAGE,
  languageLabel,
  loadCues,
  pickTrack,
  preferredSubtitleLanguage,
  trackKey,
  subtitleVariant,
  type Cue,
} from "./subtitles";
import { useUsers } from "../users/UsersContext";
import type { AudioTrack, PlaybackSession, SubtitleTrack } from "./types";
import "./Player.css";

type Authorization = Pick<PlaybackSession, "token" | "channelId">;
type QualityChange = "user" | "increased" | "undetermined" | "shared_capacity" | Exclude<AutoDecision["reason"], "healthy">;
// quality is the ceiling this stream was requested with (0 = automatic).
type Prepared = {
  qualityChange?: QualityChange;
  value: PlaybackSession;
  receivedAt: number;
  requestedAt: number;
  quality: number;
  autoMaxHeight: number;
  audio: string;
  // The server limited this stream's quality to share capacity; raise it when the limit lifts.
  shared?: boolean;
  // The ceiling a raise was last attempted for, so an unreachable one is not retried each poll.
  raisedFor?: number;
};
type RequestError = Error & {
  status?: number;
  code?: string;
  missingCodecs?: string[];
  retryAt?: string;
  serverTime?: string;
  makingRoom?: boolean;
};
// Server-provided presentation delay; this fallback matches older servers.
const LIVE_DELAY = 8;
const START_BUFFER_HLS = 2;
const INITIAL_BUFFER_WAIT_MS = 500;
const INITIAL_HARDWARE_BUFFER_WAIT_MS = 0;
const HLS_ALIGNMENT_HEADROOM = 6;
// The next program is prepared ahead of time but still gets the same runway.
const START_BUFFER_NEXT = 5;
const START_BUFFER_DIRECT = 1;
const MAX_START_WAIT_MS = 12000;
// Covers a just-released conversion finishing teardown during channel changes.
// A longer refusal means the server is full, so the player stops retrying.
const CAPACITY_RETRY_MS = 10000;
// While other viewers lower their quality the server holds this tune's place
// for 30 seconds; keep retrying a little longer than that.
const MAKING_ROOM_RETRY_MS = 40000;
const SERVER_AT_CAPACITY = "Server is at capacity";
const FREEING_CAPACITY = "Freeing up server capacity…";
const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
async function release(session: Authorization) {
  await apiFetch("/api/playback/sessions", {
    method: "DELETE",
    keepalive: true,
    signal: AbortSignal.timeout(4000),
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(session),
  }).catch(() => {});
}

interface PlayerApi {
  sourceTime: () => number | null;
  pause: () => void;
  resume: () => void;
  requality: (manual?: boolean) => Promise<void>;
}

const CONTROLS_IDLE_MS = 3000;
const TOUCH_CONTROLS_IDLE_MS = 3000;

export function Player({
  channelId,
  large,
  onToggleLarge,
  onClose,
}: {
  channelId: number | null;
  large?: boolean;
  onToggleLarge?: () => void;
  onClose: () => void;
}) {
  const videoRef = useRef<HTMLVideoElement>(null);
  const stageRef = useRef<HTMLDivElement>(null);
  const [currentQuality, setCurrentQuality] = useState<string | null>(null);
  useEffect(() => {
    const video = videoRef.current;
    if (!video) return;
    const update = () => setCurrentQuality(currentQualityLabel(video.videoWidth, video.videoHeight));
    const clear = () => setCurrentQuality(null);
    video.addEventListener("resize", update);
    video.addEventListener("loadedmetadata", update);
    video.addEventListener("emptied", clear);
    update();
    return () => {
      video.removeEventListener("resize", update);
      video.removeEventListener("loadedmetadata", update);
      video.removeEventListener("emptied", clear);
    };
  }, []);
  const { viewportFullscreen, toggleFullscreen, dismissFullscreen } = usePlayerFullscreen(
    stageRef,
    videoRef,
    channelId !== null,
  );
  const api = useRef<PlayerApi | null>(null);
  const [status, setStatus] = useState("Select a channel to watch");
  const [mode, setMode] = useState("");
  const [error, setError] = useState(false);
  const [offlineChannel, setOfflineChannel] = useState<number | null>(null);
  const offline = offlineChannel !== null && offlineChannel === channelId;
  const retryConnection = useRef<(() => void) | null>(null);
  // Successful health checks allow one fresh tune until playback starts.
  const recoveredChannel = useRef<number | null>(null);
  const [codecError, setCodecError] = useState(false);
  const [atCapacity, setAtCapacity] = useState(false);
  const [nativeCodecError, setNativeCodecError] = useState(false);
  const [missingCodecs, setMissingCodecs] = useState<string[]>([]);
  const [showCodecHelp, setShowCodecHelp] = useState(false);
  // Forced conversion covers the failing entry only (until its end), so later
  // programs and ads, or the same channel revisited, try direct play again.
  const [retry, setRetry] = useState({ channelId, count: 0, until: 0 });
  const [generation, setGeneration] = useState(0);
  const releasePending = useRef(Promise.resolve());
  const [paused, setPaused] = useState(false);
  useEffect(() => {
    const video = videoRef.current;
    if (!video || !("wakeLock" in navigator)) return;
    let lock: WakeLockSentinel | null = null;
    let pending = false;
    let active = false;
    let disposed = false;
    const wanted = () =>
      active &&
      !disposed &&
      !video.paused &&
      !video.ended &&
      document.visibilityState === "visible";
    const releaseLock = () => {
      const previous = lock;
      lock = null;
      if (previous) void previous.release().catch(() => {});
    };
    const sync = async () => {
      if (!wanted()) {
        releaseLock();
        return;
      }
      if (lock || pending) return;
      pending = true;
      try {
        const acquired = await navigator.wakeLock.request("screen");
        // A pause, hidden tab, or unmount can happen while permission is pending.
        if (!wanted() || acquired.released) {
          void acquired.release().catch(() => {});
          return;
        }
        lock = acquired;
        acquired.addEventListener(
          "release",
          () => {
            if (lock === acquired) lock = null;
          },
          { once: true },
        );
      } catch {
        // OS policy or browser permissions must never interrupt playback.
      } finally {
        pending = false;
      }
    };
    const playing = () => {
      active = true;
      void sync();
    };
    const stopped = () => {
      active = false;
      releaseLock();
    };
    const visibility = () => {
      void sync();
    };
    video.addEventListener("playing", playing);
    video.addEventListener("pause", stopped);
    video.addEventListener("ended", stopped);
    video.addEventListener("emptied", stopped);
    video.addEventListener("error", stopped);
    document.addEventListener("visibilitychange", visibility);
    return () => {
      disposed = true;
      releaseLock();
      video.removeEventListener("playing", playing);
      video.removeEventListener("pause", stopped);
      video.removeEventListener("ended", stopped);
      video.removeEventListener("emptied", stopped);
      video.removeEventListener("error", stopped);
      document.removeEventListener("visibilitychange", visibility);
    };
  }, []);
  const [clock, setClock] = useState({ time: 0, duration: 0 });
  const { currentUserId, currentUser } = useUsers();
  const savedVolume = useMemo(() => readVolume(currentUserId), [currentUserId]);
  const [chosenVolume, setChosenVolume] = useState<{
    profileId: number;
    value: number;
  } | null>(null);
  const volume = chosenVolume?.profileId === currentUserId
    ? chosenVolume.value : savedVolume;
  // Every fresh guide/profile starts muted, independently of its saved volume.
  // Deriving by profile avoids briefly applying another profile's audible state.
  const [muteChoice, setMuteChoice] = useState<{
    profileId: number;
    muted: boolean;
  } | null>(null);
  const muted = muteChoice?.profileId === currentUserId ? muteChoice.muted : true;
  useEffect(() => {
    // oxlint-disable-next-line react/set-state-in-effect -- Discard the old choice so returning to a profile starts muted.
    setMuteChoice({ profileId: currentUserId, muted: true });
  }, [currentUserId]);
  const setMuted = useCallback((value: boolean) => {
    setMuteChoice({ profileId: currentUserId, muted: value });
  }, [currentUserId]);
  const toggleMute = () => setMuted(!muted);
  const chooseVolume = (value: number) => {
    writeVolume(currentUserId, value);
    setChosenVolume({ profileId: currentUserId, value });
    setMuted(value === 0);
  };
  const [showDetails, setShowDetails] = useState(false);
  // Pointer, touch and player keyboard input reset the three-second overlay deadline.
  const [idle, setIdle] = useState(false);
  const [controlsDismissed, setControlsDismissed] = useState(false);
  const wakeControls = useRef<() => void>(() => {});
  const revealOnlyTap = useRef(false);
  useEffect(() => {
    const stage = stageRef.current;
    if (!stage) return;
    let timer: ReturnType<typeof setTimeout>;
    const wake = () => {
      setControlsDismissed(false);
      setIdle(false);
      clearTimeout(timer);
      timer = setTimeout(
        () => setIdle(true),
        window.matchMedia("(pointer: coarse)").matches
          ? TOUCH_CONTROLS_IDLE_MS
          : CONTROLS_IDLE_MS,
      );
    };
    // Remember the hidden state before pointerdown wakes React; the subsequent
    // click on the video should reveal controls without toggling playback.
    const pointerDown = (event: PointerEvent) => {
      revealOnlyTap.current =
        event.pointerType === "touch" &&
        event.target === videoRef.current &&
        stage.classList.contains("is-idle");
      wake();
    };
    wakeControls.current = wake;
    wake();
    stage.addEventListener("pointermove", wake);
    stage.addEventListener("pointerdown", pointerDown);
    stage.addEventListener("pointerup", wake);
    stage.addEventListener("keydown", wake);
    return () => {
      clearTimeout(timer);
      wakeControls.current = () => {};
      stage.removeEventListener("pointermove", wake);
      stage.removeEventListener("pointerdown", pointerDown);
      stage.removeEventListener("pointerup", wake);
      stage.removeEventListener("keydown", wake);
    };
  }, []);
  const hlsRef = useRef<Hls | null>(null);
  const fragmentRef = useRef<FragmentStat | null>(null);
  const transfersRef = useRef<Transfer[]>([]);
  const [session, setSession] = useState<PlaybackSession | null>(null);
  const [qualityNotice, setQualityNotice] = useState("");
  useEffect(() => {
    if (!qualityNotice) return;
    const timer = setTimeout(() => setQualityNotice(""), 5000);
    return () => clearTimeout(timer);
  }, [qualityNotice]);
  const detailSessionToken = showDetails ? session?.token : undefined;
  const detailChannelId = showDetails ? session?.channelId : undefined;
  const detailMode = showDetails ? session?.plan.mode : undefined;
  useEffect(() => {
    if (!detailSessionToken || !detailChannelId || detailMode === "direct")
      return;
    let stopped = false;
    let timer: ReturnType<typeof setTimeout>;
    let pending: AbortController | undefined;
    // The normal lease heartbeat is intentionally sparse. While diagnostics are
    // visible, poll faster so the first process CPU sample appears promptly.
    const updateDetails = async () => {
      pending = new AbortController();
      try {
        const response = await apiFetch("/api/playback/status", {
          method: "POST",
          signal: pending.signal,
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            channelId: detailChannelId,
            token: detailSessionToken,
          }),
        });
        if (response.ok) {
          const value = (await response.json()) as PlaybackSession;
          if (!stopped)
            setSession((current) =>
              current?.token === detailSessionToken ? value : current,
            );
        }
      } catch {
        // The main playback loop owns status errors and recovery.
      }
      if (!stopped) timer = setTimeout(updateDetails, 2000);
    };
    timer = setTimeout(updateDetails, 1000);
    return () => {
      stopped = true;
      clearTimeout(timer);
      pending?.abort();
    };
  }, [detailSessionToken, detailChannelId, detailMode]);
  const [channelOverlay, setChannelOverlay] = useState(false);
  const overlayChannelId = session?.channelId === channelId ? channelId : null;
  useEffect(() => {
    // Start the five seconds when the new channel's metadata arrives, so tuning
    // latency does not consume its display time. Heartbeats/program changes on
    // the same channel do not restart it; a new tune cancels the previous timer.
    // oxlint-disable-next-line react/set-state-in-effect -- Show the overlay when its dismissal timer starts.
    setChannelOverlay(overlayChannelId !== null);
    if (overlayChannelId === null) return;
    const timer = setTimeout(() => setChannelOverlay(false), CONTROLS_IDLE_MS);
    return () => clearTimeout(timer);
  }, [overlayChannelId]);
  // Keep an explicit track for this source, then prefer its variant or
  // language when the program changes. Null follows the profile.
  const [subtitleChoice, setSubtitleChoice] = useState<string | { track: SubtitleTrack; mediaFileId: number } | false | null>(
    null,
  );
  const [notice, setNotice] = useState("");
  const noticeTimer = useRef<ReturnType<typeof setTimeout> | undefined>(
    undefined,
  );
  const [cues, setCues] = useState<Cue[]>([]);
  const [caption, setCaption] = useState("");
  const freezeRef = useRef<HTMLCanvasElement>(null);
  // Audio choices follow the active profile while tuning channels.
  const audioRef = useRef<{
    audioLanguage: string;
    audioTrackIndex?: number;
    audioMediaFileId?: number;
  }>({ audioLanguage: currentUser.audioLanguage ?? "en" });
  const chooseAudio = (track: AudioTrack) => {
    if (!session || track.index === session.plan.audioTrackIndex) return;
    if (currentUser.subtitleMode === "other_audio") setSubtitleChoice(null);
    audioRef.current = {
      audioLanguage: track.language || currentUser.audioLanguage || "en",
      audioTrackIndex: track.index,
      audioMediaFileId: session.mediaFileId,
    };
    void api.current?.requality();
  };
  useEffect(() => {
    // oxlint-disable-next-line react/set-state-in-effect -- Clear the previous subtitle choice when reapplying the profile's audio selection.
    setSubtitleChoice(null);
    audioRef.current = { audioLanguage: currentUser.audioLanguage ?? "en" };
    void api.current?.requality();
  }, [currentUserId, currentUser.audioLanguage]);
  const profileLanguage =
    currentUser.subtitleLanguage ?? DEFAULT_SUBTITLE_LANGUAGE;
  const selectedAudio = session?.audioTracks?.find(
    (track) => track.index === session.plan.audioTrackIndex,
  );
  const defaultLanguage = preferredSubtitleLanguage(
    selectedAudio?.language,
    currentUser.audioLanguage ?? "en",
    currentUser.subtitleMode ??
      (currentUser.subtitlesEnabled ? "always" : "off"),
    session?.subtitles ?? [],
    profileLanguage,
  );
  const tracks = session?.subtitles ?? [];
  const explicit = subtitleChoice && typeof subtitleChoice === "object" ? subtitleChoice : null;
  const wantedLanguage = explicit ? trackKey(explicit.track)
    : typeof subtitleChoice === "string" ? subtitleChoice : defaultLanguage;
  const selectedTrack = explicit && (explicit.mediaFileId === session?.mediaFileId
    ? tracks.find((track) => track.index === explicit.track.index)
    : tracks.find((track) => subtitleVariant(track) === subtitleVariant(explicit.track)));
  const activeTrack = subtitleChoice === false ? undefined
    : selectedTrack || (wantedLanguage ? pickTrack(tracks, wantedLanguage) : undefined);
  const showNotice = (message: string) => {
    setNotice(message);
    clearTimeout(noticeTimer.current);
    noticeTimer.current = setTimeout(() => setNotice(""), 2500);
  };
  const toggleSubtitles = () => {
    if (activeTrack) setSubtitleChoice(false);
    else if (!session?.subtitles?.length)
      showNotice("No subtitles for this title");
    else if (!pickTrack(session.subtitles, profileLanguage))
      showNotice(
        `No ${languageLabel(profileLanguage)} subtitles for this title`,
      );
    else setSubtitleChoice(profileLanguage);
  };
  const [quality, setQuality] = useState(() => readQualityPreference().selection);
  const [clientQualityMax, setClientQualityMax] = useState(1080);
  const clientQualityMaxRef = useRef(clientQualityMax);
  const qualitySession = session?.channelId === channelId ? session : undefined;
  const sourceVideo = qualitySession?.details?.sourceVideo;
  const outputVideo = qualitySession?.details?.outputVideo;
  const sourceQuality = sourceVideo ? qualityRungHeight(sourceVideo.width, sourceVideo.height) :
    (qualitySession?.sourceHeight ?? 0);
  const displayedQuality = quality === 0 ? 0 : outputVideo ?
    qualityRungHeight(outputVideo.width, outputVideo.height) : Math.min(quality, sourceQuality);
  const qualityRef = useRef(quality);
  const appliedQuality = useRef(quality);
  const autoQualityHeight = useRef(720);
  const manualQuality = useRef<number | null>(null);
  const chooseQuality = (height: number) => {
    if (height === 0) autoQualityHeight.current = readQualityPreference().autoHeight;
    updateQualityPreference({ selection: height });
    setQuality(height);
    if (height !== qualityRef.current) manualQuality.current = height;
  };

  useEffect(() => {
    qualityRef.current = quality;
    if (appliedQuality.current === quality) return;
    appliedQuality.current = quality;
    const manual = manualQuality.current === quality;
    manualQuality.current = null;
    void api.current?.requality(manual);
  }, [quality]);

  useEffect(() => {
    const video = videoRef.current;
    if (!video) return;
    video.volume = volume;
    video.muted = muted;
  }, [volume, muted]);

  useEffect(() => {
    const track = activeTrack;
    if (!session || !track) {
      // oxlint-disable-next-line react/set-state-in-effect -- Clear loaded cues when playback has no subtitle track.
      setCues([]);
      return;
    }
    const controller = new AbortController();
    loadCues(session, track, controller.signal).then(
      (c) => {
        if (!controller.signal.aborted) setCues(c);
      },
      () => {},
    );
    return () => controller.abort();
    // A new token for the same file must not refetch: the cue cache is keyed by file and track.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [session?.mediaFileId, activeTrack?.index]);

  useEffect(() => {
    if (cues.length === 0) {
      // oxlint-disable-next-line react/set-state-in-effect -- Remove the last rendered caption when cue polling stops.
      setCaption("");
      return;
    }
    const timer = setInterval(() => {
      const t = api.current?.sourceTime();
      setCaption(t == null ? "" : (cueAt(cues, t)?.t ?? ""));
    }, 200);
    return () => clearInterval(timer);
  }, [cues]);

  useEffect(() => {
    const video = videoRef.current;
    if (!video || !channelId) return;
    const controller = new AbortController();
    const grants = new Map<string, Authorization>();
    let stopped = false;
    let disposed = false;
    let probing = false;
    const connection = new AbortController();
    let current: Prepared | null = null;
    let next: Promise<Prepared | null> | null = null;
    let hls: Hls | null = null;
    let hlsAnchor: { date: number; start: number } | null = null;
    let heartbeat: ReturnType<typeof setTimeout> | undefined;
    let boundary: ReturnType<typeof setTimeout> | undefined;
    let prefetch: ReturnType<typeof setTimeout> | undefined;
    let recovery: ReturnType<typeof setTimeout> | undefined;
    let waiting: ReturnType<typeof setTimeout> | undefined;
    let startTimer: ReturnType<typeof setInterval> | undefined;
    let qualityTimer: ReturnType<typeof setInterval> | undefined;
    let bufferTimer: ReturnType<typeof setTimeout> | undefined;
    let moving = false;
    let swapping = false;
    // The highest rung the server delivers for a program, learned from a refused step up.
    let autoLimit: { program: string; height: number } | null = null;
    const programKey = (value: PlaybackSession) => `${value.mediaFileId}@${value.entryStartsAt}`;
    let pendingManualQuality = false;
    // Only the viewer's own pause counts: a paused player stays paused when new
    // data arrives or the next program starts.
    let userPaused = false;
    autoQualityHeight.current = readQualityPreference().autoHeight;
    const qualityAdapter = new AutoQualityAdapter();
    const viewerId = Array.from(
      crypto.getRandomValues(new Uint8Array(16)),
      (b) => b.toString(16).padStart(2, "0"),
    ).join("");
    let activityTimer: ReturnType<typeof setTimeout> | undefined;
    let activityRequest: AbortController | undefined;
    let reportingActivity = false;
    let activityChanged = false;
    let lastQualityChange: QualityChange | undefined;
    async function reportActivity() {
      if (stopped) return;
      if (reportingActivity) {
        activityChanged = true;
        return;
      }
      clearTimeout(activityTimer);
      reportingActivity = true;
      activityChanged = false;
      const active = current;
      if (active) {
        const s = active.value;
        const resource = performance.getEntriesByName(s.url).at(-1) as
          | PerformanceResourceTiming
          | undefined;
        const measuredLatency =
          fragmentRef.current?.firstByteMs ??
          (resource && resource.responseStart > 0 && resource.requestStart > 0
            ? resource.responseStart - resource.requestStart
            : null);
        const latencyMs =
          measuredLatency != null &&
          Number.isFinite(measuredLatency) &&
          measuredLatency >= 0 &&
          measuredLatency <= 60000
            ? measuredLatency
            : null;
        activityRequest = new AbortController();
        const timeout = setTimeout(() => activityRequest?.abort(), 4000);
        try {
          await apiFetch("/api/playback/activity", {
            method: "POST",
            signal: activityRequest.signal,
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({
              viewerId,
              channelId,
              token: s.token,
              profileId: currentUserId,
              latencyMs,
              appVersion: APP_VERSION,
              qualityChange: s.reportsQualityChange ? lastQualityChange : undefined,
              paused: userPaused,
            }),
          });
        } catch {
          /* Observability must never interrupt playback. */
        } finally {
          clearTimeout(timeout);
        }
      }
      reportingActivity = false;
      if (!stopped)
        activityTimer = setTimeout(
          () => void reportActivity(),
          activityChanged ? 0 : 5000,
        );
    }
    activityTimer = setTimeout(() => void reportActivity(), 1000);
    // Set when the stream moved on or ended while paused; the picture stays until resume, which then tunes fresh.
    let resumeFresh = false;
    let started = false;
    let attachedAt = 0;
    const request = async <T,>(
      path: string,
      body: unknown,
      issuing = false,
    ): Promise<T> => {
      const response = await apiFetch(path, {
        method: "POST",
        signal: issuing ? AbortSignal.timeout(15000) :
          path === "/api/playback/status" ? AbortSignal.any([controller.signal, AbortSignal.timeout(4000)]) :
          controller.signal,
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(body),
      });
      if (!response.ok) {
        const data = await response.json().catch(() => ({}));
        throw Object.assign(
          new Error(
            data.error || `Playback request failed (${response.status})`,
          ),
          {
            status: response.status,
            code: data.code,
            missingCodecs: Array.isArray(data.missingCodecs)
              ? data.missingCodecs.filter(
                  (codec: unknown) => typeof codec === "string",
                )
              : [],
            retryAt: data.retryAt,
            serverTime: data.serverTime,
            makingRoom: data.makingRoom === true,
          },
        );
      }
      return response.json();
    };
    const drop = async (token: string) => {
      const grant = grants.get(token);
      grants.delete(token);
      if (grant) await release(grant);
    };
    // Re-attaching a stream blanks the picture for a moment; keep the last frame on screen meanwhile.
    const freeze = () => {
      const canvas = freezeRef.current;
      if (!canvas || !video.videoWidth) return;
      canvas.width = video.videoWidth;
      canvas.height = video.videoHeight;
      canvas.getContext("2d")?.drawImage(video, 0, 0);
      canvas.hidden = false;
    };
    const thaw = () => {
      if (freezeRef.current) freezeRef.current.hidden = true;
    };
    const detach = () => {
      clearTimeout(waiting);
      clearTimeout(bufferTimer);
      clearInterval(startTimer);
      clearInterval(qualityTimer);
      hls?.destroy();
      hls = null;
      hlsRef.current = null;
      fragmentRef.current = null;
      transfersRef.current = [];
      hlsAnchor = null;
      video.pause();
      video.removeAttribute("src");
      video.load();
    };
    const unload = () => {
      thaw();
      controller.abort();
      clearTimeout(heartbeat);
      clearTimeout(boundary);
      clearTimeout(prefetch);
      detach();
      releasePending.current = Promise.all([...grants.keys()].map(drop)).then(
        () => {},
      );
    };
    const liveDelay = () =>
      current?.value.presentationDelaySeconds ?? LIVE_DELAY;
    const wallTime = () =>
      current
        ? Date.parse(current.value.serverTime) +
          performance.now() -
          current.receivedAt
        : Date.now();
    const forced = (entryStartsAt?: string) =>
      retry.channelId === channelId &&
      retry.count > 0 &&
      (entryStartsAt
        ? Date.parse(entryStartsAt)
        : wallTime() - liveDelay() * 1000) < retry.until;
    const playingTime = () => {
      if (!current) return null;
      const s = current.value;
      const date = hls?.playingDate?.getTime();
      if (date != null)
        return (
          Date.parse(s.entryStartsAt) +
          (s.streamOffsetSeconds - s.sourceOffsetSeconds) * 1000 +
          date -
          Date.parse(s.hlsOrigin)
        );
      return null;
    };
    // The schedule moment (ms) that the displayed frame belongs to.
    const scheduleTime = () => {
      if (!current) return null;
      const s = current.value;
      const playing = playingTime();
      if (playing != null) return playing;
      return hlsAnchor
        ? hlsAnchor.date + (video.currentTime - hlsAnchor.start) * 1000
        : Date.parse(s.entryStartsAt) +
            (video.currentTime -
              s.sourceOffsetSeconds +
              (s.plan.mode === "direct" ? 0 : s.streamOffsetSeconds)) *
              1000;
    };
    // Position within the source file, which is what subtitles and the total length refer to.
    const sourceTime = () => {
      const at = scheduleTime();
      return current && at != null
        ? (at - Date.parse(current.value.entryStartsAt)) / 1000 +
            current.value.sourceOffsetSeconds
        : null;
    };
    const reconnect = async () => {
      if (probing || disposed) return;
      probing = true;
      stopped = true;
      unload();
      setOfflineChannel(null);
      setSession(null);
      setQualityNotice("");
      setError(false);
      setStatus("Reconnecting to AlreadyOn…");
      for (let attempt = 0; attempt < 5 && !connection.signal.aborted; attempt++) {
        const startedAt = performance.now();
        try {
          const response = await fetch("/healthz", {
            cache: "no-store",
            signal: AbortSignal.any([connection.signal, AbortSignal.timeout(4000)]),
          });
          if (response.ok && (await response.json()).status === "ok") {
            if (connection.signal.aborted) return;
            recoveredChannel.current = channelId;
            setGeneration((value) => value + 1);
            return;
          }
        } catch {
          // A health probe can fail while the server is restarting.
        }
        if (attempt < 4 && !connection.signal.aborted)
          await sleep(Math.max(0, 5000 - (performance.now() - startedAt)));
      }
      if (connection.signal.aborted) return;
      probing = false;
      setOfflineChannel(channelId);
      setError(true);
      setStatus("The AlreadyOn server is offline");
    };
    retryConnection.current = () => void reconnect();
    const fail = (reason: RequestError) => {
      if (stopped) return;
      if (recoveredChannel.current !== channelId && (reason instanceof TypeError ||
          reason.name === "TimeoutError" || reason.code === "playback_session_invalid" ||
          (!reason.code && (reason.status === 502 || reason.status === 503 || reason.status === 504)))) {
        void reconnect();
        return;
      }
      if (reason.code === "server_starting" || reason.code === "benchmark_running") {
        // Startup and manual transcoding tests pause playback, not the airing.
        setError(false);
        setStatus(reason.code === "server_starting" ? "Server starting, please wait." : "Video transcoding test is running. Playback will resume.");
        unload();
        recovery = setTimeout(() => { if (!stopped) setGeneration((n) => n + 1); }, 2000);
        return;
      }
      const retryAt = reason.retryAt
        ? Date.parse(reason.retryAt)
        : current
          ? Date.parse(current.value.entryEndsAt)
          : 0;
      const now = reason.serverTime
        ? Date.parse(reason.serverTime)
        : wallTime();
      stopped = true;
      setError(true);
      setCodecError(
        reason.code === "client_codec_unsupported" ||
          reason.code === "native_server_decoder_missing",
      );
      setNativeCodecError(reason.code === "native_server_decoder_missing");
      setAtCapacity(reason.code === "stream_capacity");
      setMissingCodecs(reason.missingCodecs ?? []);
      setStatus(
        reason.code === "client_codec_unsupported"
          ? BROWSER_CODEC_MESSAGE
          : reason.code === "stream_capacity"
            ? SERVER_AT_CAPACITY
            : reason.message,
      );
      unload();
      // A bad entry does not freeze the channel forever. Try its next scheduled
      // boundary once; otherwise wait for an explicit retry (no unbounded loop).
      // A full server stays idle until the viewer tunes again.
      if (retryAt > now && reason.code !== "stream_capacity")
        recovery = setTimeout(
          () => setGeneration((n) => n + 1),
          Math.min(retryAt - now + liveDelay() * 1000, 2147483647),
        );
    };
    // Hold the displayed program moment while the replacement buffers.
    let qualityPosition: { at: number; resumedAt?: number } | undefined;
    const desired = () => {
      if (!current) return 0;
      const s = current.value;
      const targetTime = qualityPosition
        ? qualityPosition.at + (qualityPosition.resumedAt === undefined ? 0 : performance.now() - qualityPosition.resumedAt)
        : wallTime() - liveDelay() * 1000;
      const playing = playingTime();
      if (playing != null)
        return Math.max(0, video.currentTime + (targetTime - playing) / 1000);
      if (hlsAnchor)
        return Math.max(
          0,
          hlsAnchor.start + (targetTime - hlsAnchor.date) / 1000,
        );
      const source =
        (targetTime - Date.parse(s.entryStartsAt)) / 1000 + s.sourceOffsetSeconds;
      return Math.max(
        0,
        s.plan.mode === "direct" ? source : source - s.streamOffsetSeconds,
      );
    };
    const alignmentTarget = () => {
      if (!current || moving) return null;
      const direct = current.value.plan.mode === "direct";
      const ranges = direct ? video.seekable : video.buffered;
      if (!ranges.length) return null;
      const first = direct ? 0 : ranges.length - 1;
      const remaining =
        (Date.parse(current.value.entryEndsAt) -
          (wallTime() - liveDelay() * 1000)) /
        1000;
      const headroom = direct
        ? 0.15
        : Math.max(
            0.5,
            Math.min(HLS_ALIGNMENT_HEADROOM, liveDelay() - 2, remaining - 0.5),
          );
      return Math.max(
        ranges.start(first),
        Math.min(desired(), ranges.end(ranges.length - 1) - headroom),
      );
    };
    const seek = () => {
      const target = alignmentTarget();
      if (target == null) return;
      const delta = target - video.currentTime;
      // New segments/canplay and status refreshes can put the headroom-clamped
      // target behind a running player. Rewinding then repeats audio and video;
      // only initial positioning may move backward. Recovery/resume still catch up.
      if (delta > 0.75 || (!started && delta < -0.75))
        video.currentTime = Math.max(0, target);
    };
    const bufferedAt = (t: number) => {
      for (let i = 0; i < video.buffered.length; i++)
        if (video.buffered.start(i) <= t + 0.25 && t < video.buffered.end(i))
          return video.buffered.end(i) - t;
      return 0;
    };
    const sampleQualityPressure = () => {
      const active = current;
      const frameQuality = video.getVideoPlaybackQuality?.();
      const output = active?.value.details?.outputVideo;
      const source = active?.value.details?.sourceVideo;
      const nextHeight = qualityAdapter.observe(
        {
          nowMs: performance.now(),
          bufferedSeconds: active ? bufferedAt(video.currentTime) : 0,
          outputHeight: output ? qualityRungHeight(output.width, output.height) : (active?.value.sourceHeight ?? 360),
          maxHeight: Math.min(source ? qualityRungHeight(source.width, source.height) :
            (active?.value.sourceHeight ?? clientQualityMaxRef.current), clientQualityMaxRef.current,
            active?.value.serverCeiling || Infinity,
            active && autoLimit?.program === programKey(active.value) ? autoLimit.height : Infinity),
          stalled: video.readyState < HTMLMediaElement.HAVE_FUTURE_DATA,
          positionSeconds: video.currentTime,
          droppedVideoFrames: frameQuality?.droppedVideoFrames,
          totalVideoFrames: frameQuality?.totalVideoFrames,
        },
        !!active &&
          qualityRef.current === 0 &&
          !userPaused &&
          !video.paused &&
          !video.seeking &&
          started &&
          !moving &&
          !swapping,
      );
      if (nextHeight !== null) {
        void requality(nextHeight, qualityAdapter.decision);
      }
    };
    // A browser that refuses sound autoplay still allows muted, so retry muted once.
    const refused = (e: unknown) => {
      if (stopped || (e as Error)?.name === "AbortError") return;
      console.warn("Playback did not start:", e);
      if ((e as Error)?.name === "NotSupportedError") {
        failed(true);
        return;
      }
      if ((e as Error)?.name === "NotAllowedError" && !video.muted) {
        video.muted = true;
        setMuted(true);
        void video.play().catch(refused);
        return;
      }
      setStatus("Press play to watch");
      setPaused(true);
    };
    const startPlayback = () => {
      const previousTime = video.currentTime;
      const previousPosition = qualityPosition ? scheduleTime() : null;
      seek();
      if (qualityPosition) {
        if (previousPosition != null && Number.isFinite(previousPosition)) {
          qualityPosition.at = previousPosition + (video.currentTime - previousTime) * 1000;
        }
        qualityPosition.resumedAt = performance.now();
      }
      started = true;
      clearInterval(startTimer);
      clearTimeout(bufferTimer);
      void video.play().catch(refused);
    };
    let seekedToStart = false;
    let bufferReadyAt: number | null = null;
    let nextProgram = false;
    let initialBufferWait = false;
    // Waits until a few seconds are in hand past where the stream begins (or a
    // timeout), then aligns with the schedule and plays. A plain file is moved to
    // the schedule first.
    const tryStart = () => {
      if (stopped || moving || started || !current || video.readyState < 1)
        return;
      if (userPaused) {
        if (video.readyState >= 2) {
          clearInterval(startTimer);
          thaw();
          setStatus("");
        }
        return;
      }
      const direct = current.value.plan.mode === "direct";
      if (direct && !seekedToStart) {
        seekedToStart = true;
        seek();
      }
      // A short entry (an ad) cannot hold more than it has left to air.
      const left =
        (Date.parse(current.value.entryEndsAt) -
          (wallTime() - liveDelay() * 1000)) /
        1000;
      const base = direct
        ? START_BUFFER_DIRECT
        : nextProgram
          ? START_BUFFER_NEXT
          : START_BUFFER_HLS;
      const need = Math.max(0.5, Math.min(base, left - 0.5));
      // Check the position we will actually play, not the position before alignment.
      const ahead = bufferedAt(alignmentTarget() ?? video.currentTime);
      const now = performance.now();
      const hardwareEncoded =
        !!current.value.details?.pipeline.encoder &&
        current.value.details.pipeline.encoder !== "Software (CPU)";
      const extraWait =
        !direct && initialBufferWait
          ? hardwareEncoded
            ? INITIAL_HARDWARE_BUFFER_WAIT_MS
            : INITIAL_BUFFER_WAIT_MS
          : 0;
      if (ahead >= need && bufferReadyAt === null) {
        bufferReadyAt = now;
        if (extraWait > 0) bufferTimer = setTimeout(tryStart, extraWait);
      } else if (ahead < need) {
        bufferReadyAt = null;
        clearTimeout(bufferTimer);
      }
      // Keep a short head start after the minimum buffer; hardware transcodes need less.
      if (
        (bufferReadyAt !== null && now - bufferReadyAt >= extraWait) ||
        left < 1 ||
        now - attachedAt > MAX_START_WAIT_MS
      )
        startPlayback();
      else setStatus("Tuning…");
    };
    const ready = () => {
      if (stopped || moving) return;
      if (!started) return tryStart();
      // Later data (after a stall) re-aligns with the schedule, unless the viewer paused.
      if (userPaused) return;
      seek();
      void video.play().catch(refused);
    };
    const rememberPlayingQuality = () => {
      if (stopped || moving || !started || !current || current.quality !== qualityRef.current ||
          video.paused || video.readyState < HTMLMediaElement.HAVE_CURRENT_DATA || !video.dataset.firstPictureMs) return;
      const { value, quality, autoMaxHeight } = current;
      const source = value.details?.sourceVideo;
      const sourceHeight = source ? qualityRungHeight(source.width, source.height) : value.sourceHeight;
      if (video.videoWidth <= 0 || video.videoHeight <= 0) return;
      const outputHeight = qualityRungHeight(video.videoWidth, video.videoHeight);
      const planned = value.details?.outputVideo;
      // A manual HLS ladder can present a temporary low rung before its main picture.
      if (value.plan.lowHeight && planned && outputHeight < qualityRungHeight(planned.width, planned.height)) return;
      const learned = learnedQualityHeight(autoQualityHeight.current, quality || autoMaxHeight,
        sourceHeight, outputHeight, clientQualityMaxRef.current);
      if (learned !== autoQualityHeight.current) {
        autoQualityHeight.current = learned;
        updateQualityPreference({ autoHeight: learned });
      }
    };
    const playing = () => {
      if (current?.qualityChange) {
        lastQualityChange = current.qualityChange;
        current.qualityChange = undefined;
        void reportActivity();
      }
      if (!video.dataset.firstPictureMs && video.dataset.startupStartedAt) {
        video.dataset.firstPictureMs = String(
          performance.now() - Number(video.dataset.startupStartedAt),
        );
      }
      rememberPlayingQuality();
      thaw();
      setPaused(false);
      clearTimeout(waiting);
      if (!stopped) {
        recoveredChannel.current = null;
        setError(false);
        setStatus("");
      }
    };
    const failed = (codecFailure: unknown = false) => {
      if (stopped || moving) return;
      if (userPaused && started) {
        resumeFresh = true;
        return;
      }
      if (video.error?.code === 2 && recoveredChannel.current !== channelId) {
        void reconnect();
        return;
      }
      if (!forced(current?.value.entryStartsAt)) {
        stopped = true;
        unload();
        setRetry({
          channelId,
          count: 1,
          until: current
            ? Date.parse(current.value.entryEndsAt)
            : wallTime() + 3600000,
        });
      } else {
        // Network failures/stalls are not evidence of a missing codec. Decode
        // failures can also mean damaged media, so the help stays conditional.
        const unsupported = codecFailure === true || video.error?.code === 4;
        const message =
          video.error?.code === 3
            ? "The stream could not play. The browser could not decode the media; the file may be damaged or its codecs may be unsupported."
            : "The stream could not play. The streaming connection failed; the HTTPS endpoint may be unreachable or blocked by the browser.";
        fail(
          Object.assign(new Error(message), {
            code: unsupported ? "client_codec_unsupported" : undefined,
          }),
        );
      }
    };
    const stalled = () => {
      clearTimeout(waiting);
      waiting = setTimeout(() => {
        if (!stopped && !video.paused) {
          void clientCapabilities(true).then(failed, failed);
        }
      }, 8000);
    };
    const position = () => {
      const at = scheduleTime();
      if (at == null) return;
      video.dataset.scheduleTime = String(at);
      const src = sourceTime();
      const s = current!.value;
      setClock({
        time: Math.max(0, src ?? video.currentTime),
        duration:
          s.durationSeconds > 0
            ? s.durationSeconds
            : (Date.parse(s.entryEndsAt) - Date.parse(s.entryStartsAt)) / 1000,
      });
    };
    const syncPaused = () => {
      if (!moving && !stopped) setPaused(video.paused);
    };
    video.addEventListener("loadedmetadata", ready);
    video.addEventListener("canplay", ready);
    video.addEventListener("playing", playing);
    video.addEventListener("resize", rememberPlayingQuality);
    video.addEventListener("error", failed);
    video.addEventListener("waiting", stalled);
    video.addEventListener("timeupdate", position);
    video.addEventListener("play", syncPaused);
    video.addEventListener("pause", syncPaused);
    video.addEventListener("progress", tryStart);
    api.current = {
      sourceTime,
      pause: () => {
        userPaused = true;
        video.pause();
        setPaused(true);
      },
      requality: (manual) => requality(undefined, undefined, manual),
      resume: () => {
        userPaused = false;
        if (resumeFresh) {
          resumeFresh = false;
          clearTimeout(prefetch);
          clearTimeout(boundary);
          const stale = next;
          next = null;
          void stale?.then((p) => (p ? drop(p.value.token) : undefined));
          void advance();
          return;
        }
        if (!started) {
          attachedAt = performance.now();
          clearInterval(startTimer);
          startTimer = setInterval(tryStart, 200);
          tryStart();
          return;
        }
        // A pause never falls behind: playback resumes at the live point, not where it stopped.
        seek();
        void video.play().catch(refused);
      },
    };

    async function prepare({
      entryStartsAt,
      stopOnCapacity = false,
      autoReplacement = false,
      replacementToken,
      previousProgramToken,
      autoDecision,
      adaptiveHeight,
      attempts = entryStartsAt ? 1 : 45,
      announce = false,
    }: {
      entryStartsAt?: string;
      stopOnCapacity?: boolean;
      autoReplacement?: boolean;
      replacementToken?: string;
      // The playing session, credited by the server when preparing the next programme.
      previousProgramToken?: string;
      autoDecision?: AutoDecision;
      adaptiveHeight?: number;
      attempts?: number;
      // Show the wait in the status while the picture is not playing.
      announce?: boolean;
    } = {}): Promise<Prepared | null> {
      const requestedAt = performance.now();
      const capabilities = await clientCapabilities();
      if (stopped) return null;
      const maximum = Math.max(360, ...capabilities.video.map(({ width, height }) =>
        Math.min(height, Math.floor(width * 9 / 16))));
      clientQualityMaxRef.current = maximum;
      setClientQualityMax(maximum);
      let makingRoomSeen = false;
      for (let attempt = 0; attempt < attempts; attempt++) {
        if (stopped) return null;
        const maxHeight = qualityRef.current;
        const autoMaxHeight = maxHeight === 0 ? clampAutoHeight(adaptiveHeight ?? autoQualityHeight.current, maximum) : 0;
        const audio = { ...audioRef.current };
        const tunedCapabilities = {
          ...capabilities,
          clientKind: "web",
          ...(autoMaxHeight > 0 ? { autoMaxHeight, autoReplacement } : {}),
        };
        const grant = await request<Authorization>(
          "/api/playback/sessions",
          { channelId },
          true,
        );
        // Keep only the two fields accepted by the revocation endpoint.
        const authorization = {
          token: grant.token,
          channelId: grant.channelId,
        };
        if (stopped) {
          await release(authorization);
          return null;
        }
        grants.set(grant.token, authorization);
        try {
          let value = await request<PlaybackSession>(
            `/api/channels/${channelId}/tune`,
            {
              profileId: currentUserId,
              capabilities: tunedCapabilities,
              token: grant.token,
              replacementToken,
              previousProgramToken,
              autoDecision,
              forceEncode: forced(entryStartsAt),
              entryStartsAt,
              maxHeight,
              ...audio,
            },
          );
          let receivedAt = performance.now();
          const readyStartedAt = receivedAt;
          // A failed GPU step retries on the CPU, so a start can take a little longer.
          const deadline = receivedAt + 30000;
          while (!value.ready) {
            if (performance.now() > deadline)
              throw new Error("The stream took too long to start.");
            const pollDelay =
              performance.now() - readyStartedAt < 1500 ? 100 : 300;
            await sleep(pollDelay);
            if (stopped) return null;
            value = await request<PlaybackSession>(
              "/api/playback/status",
              authorization,
            );
            receivedAt = performance.now();
          }
          return {
            value,
            receivedAt,
            requestedAt,
            quality: maxHeight,
            autoMaxHeight,
            audio: JSON.stringify(audio),
          };
        } catch (e) {
          await drop(grant.token);
          if (stopped) return null;
          const capacity = (e as RequestError).code === "stream_capacity";
          const makingRoom = capacity && (e as RequestError).makingRoom === true;
          makingRoomSeen ||= makingRoom;
          if (
            (capacity &&
              ((stopOnCapacity && !makingRoom) ||
                performance.now() - requestedAt >=
                  (makingRoomSeen ? MAKING_ROOM_RETRY_MS : CAPACITY_RETRY_MS))) ||
            entryStartsAt ||
            ![409, 503].includes((e as RequestError).status ?? 0) ||
            (attempt >= attempts - 1 && !makingRoom)
          )
            throw e;
          // Waiting for room is bounded by time, not by the attempt count.
          if (makingRoom) attempt--;
          if (makingRoom && announce) setStatus(FREEING_CAPACITY);
          await sleep(makingRoom ? 2_000 : capacity ? 1_000 : 300);
        }
      }
      return null;
    }
    async function update() {
      const active = current;
      if (stopped || !active) return;
      try {
        const value = await request<PlaybackSession>("/api/playback/status", {
          channelId,
          token: active.value.token,
        });
        if (stopped || current !== active) return;
        current = {
          value,
          receivedAt: performance.now(),
          requestedAt: active.requestedAt,
          quality: active.quality,
          autoMaxHeight: active.autoMaxHeight,
          qualityChange: active.qualityChange,
          audio: active.audio,
          shared: active.shared,
          raisedFor: active.raisedFor,
        };
        setSession(value);
        if (!userPaused) seek();
        followServerCeiling(current);
        heartbeat = setTimeout(() => void update(), active.quality === 0 && !value.plan.videoCopy ? 5000 : 10000);
      } catch (e) {
        if (stopped || current !== active) return;
        if (userPaused) resumeFresh = true;
        else fail(e as RequestError);
      }
    }
    function showQualityDowngrade(prepared: Prepared) {
      const { value, quality } = prepared;
      const source = value.details?.sourceVideo;
      const output = value.details?.outputVideo;
      setQualityNotice(qualityDowngradeMessage(
        quality,
        source ? qualityRungHeight(source.width, source.height) : value.sourceHeight,
        output ? qualityRungHeight(output.width, output.height) :
          qualityRungHeight(value.plan.width ?? 0, value.plan.height ?? 0),
        value.plan.serverLimited === true,
      ));
    }
    function attach(prepared: Prepared, following = false, resumePosition?: number) {
      if (stopped) return;
      initialBufferWait = current === null && !following;
      moving = true;
      detach();
      current = prepared;
      qualityPosition = resumePosition !== undefined && Number.isFinite(resumePosition)
        ? { at: resumePosition }
        : undefined;
      moving = false;
      qualityAdapter.reset();
      clearInterval(qualityTimer);
      qualityTimer = setInterval(sampleQualityPressure, 5000);
      next = null;
      started = false;
      seekedToStart = false;
      bufferReadyAt = null;
      nextProgram = following;
      attachedAt = performance.now();
      video!.dataset.startupStartedAt = String(
        following ? attachedAt : prepared.requestedAt,
      );
      delete video!.dataset.firstPictureMs;
      const s = prepared.value;
      setSession(s);
      showQualityDowngrade(prepared);
      void reportActivity();
      video!.dataset.mediaId = String(s.mediaFileId);
      video!.dataset.kind = s.kind;
      setMode(
        s.plan.mode === "direct"
          ? "Direct Play"
          : s.plan.mode === "remux"
            ? "Direct Stream"
            : "Converting",
      );
      setStatus("Tuning…");
      setError(false);
      if (s.plan.mode !== "direct" && Hls.isSupported()) {
        // A ladder stream starts on its small rung, which is ready sooner; adaptive
        // selection then moves up to the main picture once it has loaded.
        // A prepared entry is already several segments ahead when attached. Load
        // its beginning, not hls.js's live edge, or the first frames skip content
        // before our schedule alignment can run (and we must not rewind afterward).
        hls = new Hls({
          startPosition: following ? 0 : -1,
          maxBufferLength: 12,
          backBufferLength: 6,
          liveSyncDurationCount: Math.max(2, Math.ceil(liveDelay() / 2)),
          startLevel: s.plan.lowHeight ? 0 : undefined,
          pLoader: responsivePlaylistLoader(),
        });
        hls.on(Hls.Events.LEVEL_LOADED, (_event, data) => {
          const fragment = data.details.fragments[0];
          if (fragment?.programDateTime != null) {
            const sourceDate =
              Date.parse(s.entryStartsAt) +
              (s.streamOffsetSeconds - s.sourceOffsetSeconds) * 1000;
            hlsAnchor = {
              date:
                sourceDate + fragment.programDateTime - Date.parse(s.hlsOrigin),
              start: fragment.start,
            };
          }
        });
        hlsRef.current = hls;
        hls.on(Hls.Events.FRAG_LOADED, (_event, data) => {
          const { stats, duration } = data.frag;
          fragmentRef.current = {
            loadMs: stats.loading.end - stats.loading.start,
            firstByteMs: stats.loading.first - stats.loading.start,
            bytes: stats.total,
            seconds: duration,
          };
          if (stats.total > 0 && stats.loading.end >= stats.loading.first) {
            const now = performance.now();
            transfersRef.current = [
              ...transfersRef.current.filter(
                (t) => now - t.end <= TRANSFER_WINDOW_MS,
              ),
              {
                bytes: stats.total,
                first: stats.loading.first,
                end: stats.loading.end,
              },
            ];
          }
        });
        hls.on(Hls.Events.ERROR, (_event, data) => {
          if (data.fatal && !stopped && !userPaused && data.type === Hls.ErrorTypes.NETWORK_ERROR &&
              recoveredChannel.current !== channelId) {
            void reconnect();
          } else if (data.fatal)
            failed(
              data.details ===
                Hls.ErrorDetails.MANIFEST_INCOMPATIBLE_CODECS_ERROR ||
                data.details ===
                  Hls.ErrorDetails.BUFFER_INCOMPATIBLE_CODECS_ERROR,
            );
        });
        hls.loadSource(s.url);
        hls.attachMedia(video!);
      } else {
        video!.src = s.url;
        video!.load();
      }
      startTimer = setInterval(tryStart, 200);
      clearTimeout(heartbeat);
      heartbeat = setTimeout(() => void update(), 10000);
      const remaining = Math.max(
        0,
        Date.parse(s.entryEndsAt) + liveDelay() * 1000 - wallTime(),
      );
      // Prepare one delay before the server-clock boundary and switch one delay
      // after it; the server selects entries at the same presented moment.
      // Entries shorter than the delay prepare their successor immediately.
      prefetch = setTimeout(
        () => {
          next = prepare({
            entryStartsAt: s.entryEndsAt,
            previousProgramToken: s.token,
          }).catch(() => null);
        },
        Math.max(0, remaining - 2000 * liveDelay()),
      );
      boundary = setTimeout(() => void advance(), remaining);
    }
    // Switches the airing entry to the newly chosen quality. The new stream is
    // prepared while the old one keeps playing; only then is the picture
    // swapped, holding the last frame for the moment the new stream needs.
    // Follows the server's sharing ceiling: lowers the stream to it, or raises a
    // shared stream once the ceiling lifts. Auto raises itself as usual.
    function followServerCeiling(active: Prepared) {
      const ceiling = active.value.serverCeiling ?? 0;
      const output = active.value.details?.outputVideo;
      const height = output ? qualityRungHeight(output.width, output.height) :
        qualityRungHeight(active.value.plan.width ?? 0, active.value.plan.height ?? 0);
      if (ceiling > 0) active.shared = true;
      if (ceiling > 0 && height > ceiling) {
        active.raisedFor = undefined;
        const label = ceiling === 2160 ? "4K" : `${ceiling}p`;
        setQualityNotice(`Sharing the server with another viewer. Lowering quality to ${label}…`);
        void requality(active.quality === 0 ? ceiling : undefined, undefined, false, true);
      } else if (active.shared && active.quality > 0 && height < active.quality && (ceiling === 0 || ceiling > height) &&
          active.raisedFor !== ceiling) {
        active.raisedFor = ceiling;
        void requality(undefined, undefined, false, true);
      }
    }
    async function requality(adaptiveHeight?: number, decision?: AutoDecision, manual = false, shared = false) {
      if (stopped) return;
      if (manual) pendingManualQuality = true;
      if (moving || swapping || !current) return;
      manual = pendingManualQuality;
      pendingManualQuality = false;
      swapping = true;
      const previous = current;
      const oldAutoHeight = autoQualityHeight.current;
      let released = false;
      let adopted = false;
      try {
        let fresh: Prepared | null;
        try {
          fresh = await prepare({
            stopOnCapacity: true,
            autoReplacement: adaptiveHeight !== undefined,
            // A shared-capacity change replaces this stream so the server keeps its place and ceiling.
            replacementToken: adaptiveHeight !== undefined || shared ? current.value.token : undefined,
            autoDecision: decision,
            adaptiveHeight,
          });
        } catch (e) {
          if (
            adaptiveHeight !== undefined ||
            shared ||
            (e as RequestError).code !== "stream_capacity" ||
            stopped ||
            moving
          )
            throw e;
          // A replacement cannot fit alongside the current conversion. Release
          // only this player's grants; another viewer may still share the worker.
          freeze();
          moving = true;
          released = true;
          setStatus("Changing playback settings…");
          clearTimeout(heartbeat);
          clearTimeout(prefetch);
          clearTimeout(boundary);
          clearTimeout(waiting);
          const pending = next;
          next = null;
          detach();
          current = null;
          await Promise.all([...grants.keys()].map(drop));
          const prefetched = await pending;
          if (prefetched) await drop(prefetched.value.token);
          // Give the cancelled worker time to exit, then report a slot still
          // owned by another viewer instead of leaving the settings change pending.
          fresh = await prepare({ attempts: 8 });
        }
        if (!fresh) return;
        const old = current;
        if (stopped) return;
        if (adaptiveHeight !== undefined && (pendingManualQuality || qualityRef.current !== 0 || fresh.quality !== 0)) {
          await drop(fresh.value.token);
          return;
        }
        if (adaptiveHeight !== undefined && old) {
          const oldOutput = old.value.details?.outputVideo;
          const newOutput = fresh.value.details?.outputVideo;
          const oldHeight = oldOutput ? qualityRungHeight(oldOutput.width, oldOutput.height) : oldAutoHeight;
          const newHeight = newOutput ? qualityRungHeight(newOutput.width, newOutput.height) : adaptiveHeight;
          const sameProgram = programKey(fresh.value) === programKey(old.value);
          const limit = decision?.reason === "healthy" && sameProgram
            ? refusedUpgradeLimit(adaptiveHeight, oldHeight, false, newHeight) : null;
          if (limit !== null) autoLimit = { program: programKey(old.value), height: limit };
          if (!sameProgram || (adaptiveHeight - oldHeight) * (newHeight - oldHeight) <= 0) {
            await drop(fresh.value.token);
            return;
          }
        }
        if (manual) qualityAdapter.reset(true);
        if (
          !released &&
          old &&
          fresh.value.mediaFileId === old.value.mediaFileId &&
          JSON.stringify(fresh.value.plan) === JSON.stringify(old.value.plan)
        ) {
          // The ceiling changes nothing for this title (for example it is below the ceiling already).
          old.quality = fresh.quality;
          old.autoMaxHeight = fresh.autoMaxHeight;
          old.audio = fresh.audio;
          showQualityDowngrade(fresh);
          rememberPlayingQuality();
          await drop(fresh.value.token);
        } else {
          clearTimeout(prefetch);
          clearTimeout(boundary);
          const pending = next;
          next = null;
          void pending?.then((p) => (p ? drop(p.value.token) : undefined));
          const resumePosition = adaptiveHeight === undefined ? undefined : (scheduleTime() ?? undefined);
          const before = previous.value.details?.outputVideo;
          const after = fresh.value.details?.outputVideo;
          if (before && after && previous.value.entryStartsAt === fresh.value.entryStartsAt &&
              previous.value.mediaFileId === fresh.value.mediaFileId &&
              (before.width !== after.width || before.height !== after.height)) {
            if (manual) fresh.qualityChange = "user";
            else if (shared) fresh.qualityChange = "shared_capacity";
            else if (decision) {
              const raised = qualityRungHeight(after.width, after.height) >
                qualityRungHeight(before.width, before.height);
              fresh.qualityChange = raised
                ? (decision.reason === "healthy" ? "increased" : "undetermined")
                : (decision.reason === "healthy" ? "undetermined" : decision.reason);
            }
          }
          if (shared) {
            fresh.shared = true;
            fresh.raisedFor = previous.raisedFor;
          }
          freeze();
          attach(fresh, true, resumePosition);
          adopted = true;
          if (old) void drop(old.value.token);
        }
      } catch (e) {
        if (adaptiveHeight !== undefined && decision?.reason === "healthy" &&
            (e as RequestError).code === "quality_unavailable") {
          const output = previous.value.details?.outputVideo;
          const height = output ? qualityRungHeight(output.width, output.height) : oldAutoHeight;
          const limit = refusedUpgradeLimit(adaptiveHeight, height, true);
          if (limit !== null) autoLimit = { program: programKey(previous.value), height: limit };
        }
        if (adaptiveHeight !== undefined || shared) {
          return;
        }
        if (released) {
          if (!stopped)
            fail(
              (e as RequestError).code === "stream_capacity"
                ? (e as RequestError)
                : new Error("Could not change the playback settings. Try playback again."),
            );
          return;
        }
        if (!stopped) {
          setStatus("Could not change the playback settings");
          setTimeout(() => {
            if (!stopped && video!.readyState >= 2) setStatus("");
          }, 3000);
        }
        return;
      } finally {
        if (decision?.reason === "healthy" && !adopted) qualityAdapter.upgradeFailed();
        swapping = false;
        if (pendingManualQuality) void requality();
      }
      if (
        !stopped &&
        current &&
        (current.quality !== qualityRef.current ||
          current.audio !== JSON.stringify(audioRef.current))
      )
        void requality();
    }
    async function advance() {
      if (stopped || moving) return;
      // The picture stays exactly as it is until the viewer resumes.
      if (userPaused) {
        resumeFresh = true;
        return;
      }
      moving = true;
      setStatus("Tuning…");
      clearTimeout(heartbeat);
      clearTimeout(waiting);
      video!.pause();
      const old = current;
      // Release before a fallback start so a single-process server can progress.
      if (old) await drop(old.value.token);
      try {
        let prepared = next ? await next : null;
        if (
          prepared &&
          (prepared.quality !== qualityRef.current ||
            prepared.autoMaxHeight !== (qualityRef.current === 0 ? clampAutoHeight(autoQualityHeight.current, clientQualityMaxRef.current) : 0) ||
            prepared.audio !== JSON.stringify(audioRef.current) ||
            Date.parse(prepared.value.entryEndsAt) <=
              wallTime() - liveDelay() * 1000)
        ) {
          await drop(prepared.value.token);
          prepared = null;
        }
        prepared ??= await prepare({ announce: true });
        if (prepared && !stopped) {
          attach(prepared, true);
          if (
            prepared.quality !== qualityRef.current ||
            prepared.audio !== JSON.stringify(audioRef.current)
          )
            setTimeout(() => void requality(), 0);
        }
      } catch (e) {
        if (!stopped) fail(e as RequestError);
      }
    }
    async function start() {
      setOfflineChannel(null);
      setStatus("Tuning…");
      setError(false);
      setCodecError(false);
      setNativeCodecError(false);
      setAtCapacity(false);
      setMissingCodecs([]);
      setShowCodecHelp(false);
      setMode("");
      setSession(null);
      setQualityNotice("");
      setClock({ time: 0, duration: 0 });
      try {
        await releasePending.current;
        await sleep(150);
        const prepared = await prepare({ announce: true });
        if (prepared && !stopped) {
          attach(prepared);
          if (
            prepared.quality !== qualityRef.current ||
            prepared.audio !== JSON.stringify(audioRef.current)
          )
            setTimeout(() => void requality(), 0);
        }
      } catch (e) {
        if (!stopped) fail(e as RequestError);
      }
    }
    void start();
    const shutdown = () => {
      if (disposed) return;
      disposed = true;
      connection.abort();
      retryConnection.current = null;
      const wasStopped = stopped;
      stopped = true;
      clearTimeout(activityTimer);
      activityRequest?.abort();
      void apiFetch("/api/playback/activity", {
        method: "DELETE",
        keepalive: true,
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ viewerId }),
      }).catch(() => {});
      clearTimeout(recovery);
      api.current = null;
      video.removeEventListener("loadedmetadata", ready);
      video.removeEventListener("canplay", ready);
      video.removeEventListener("playing", playing);
      video.removeEventListener("resize", rememberPlayingQuality);
      video.removeEventListener("error", failed);
      video.removeEventListener("waiting", stalled);
      video.removeEventListener("timeupdate", position);
      video.removeEventListener("play", syncPaused);
      video.removeEventListener("pause", syncPaused);
      video.removeEventListener("progress", tryStart);
      if (!wasStopped) unload();
    };
    // Full navigation/reload does not run React unmount cleanup. Release the
    // old worker immediately instead of occupying a slot until its lease expires.
    const restored = (event: PageTransitionEvent) => {
      if (event.persisted) setGeneration((value) => value + 1);
    };
    window.addEventListener("pagehide", shutdown);
    window.addEventListener("pageshow", restored);
    return () => {
      window.removeEventListener("pagehide", shutdown);
      window.removeEventListener("pageshow", restored);
      shutdown();
    };
  }, [channelId, retry, generation, currentUserId, setMuted]);

  useEffect(() => {
    if (offline) dismissFullscreen();
  }, [offline, dismissFullscreen]);

  const togglePlay = () => {
    if (paused) api.current?.resume();
    else api.current?.pause();
  };
  const fullscreen = () => {
    if (!offline && toggleFullscreen()) setMuted(false);
  };
  // Leaving full screen first, so the large player (or small one) is actually shown.
  const toggleLarge =
    onToggleLarge &&
    (() => {
      if (document.fullscreenElement) void document.exitFullscreen();
      onToggleLarge();
    });
  // m, f, t, c, s and Space work in every player size; the guide owns the arrow keys.
  const keys = useRef({
    togglePlay,
    toggleMute,
    fullscreen,
    toggleLarge: toggleLarge,
    toggleSubtitles,
    toggleDetails: () => setShowDetails((on) => !on),
  });
  useEffect(() => {
    keys.current = {
      togglePlay,
      toggleMute,
      fullscreen,
      toggleLarge: toggleLarge,
      toggleSubtitles,
      toggleDetails: () => setShowDetails((on) => !on),
    };
  });
  useEffect(() => {
    const ignored = (e: KeyboardEvent) =>
      e.ctrlKey ||
      e.metaKey ||
      e.altKey ||
      (e.target instanceof Element &&
        !!e.target.closest(
          "select, input, textarea, dialog, .playback-message, .profile-menu, .page-header",
        ));
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.defaultPrevented || ignored(e)) return;
      const key = e.key.toLowerCase();
      if (key === " ") keys.current.togglePlay();
      else if (key === "m") keys.current.toggleMute();
      else if (key === "f") keys.current.fullscreen();
      else if (key === "t" && keys.current.toggleLarge)
        keys.current.toggleLarge();
      else if (key === "c") keys.current.toggleSubtitles();
      else if (key === "s") keys.current.toggleDetails();
      else return;
      wakeControls.current();
      e.preventDefault();
    };
    // A focused button (a guide slot) would otherwise be pressed when Space is released.
    const onKeyUp = (e: KeyboardEvent) => {
      if (e.key === " " && !ignored(e)) e.preventDefault();
    };
    window.addEventListener("keydown", onKeyDown);
    window.addEventListener("keyup", onKeyUp);
    return () => {
      window.removeEventListener("keydown", onKeyDown);
      window.removeEventListener("keyup", onKeyUp);
    };
  }, []);
  return (
    <div
      className={
        "playback-player" +
        (large ? " is-large" : "") +
        (viewportFullscreen ? " is-landscape-player" : "") +
        (paused ? " is-paused" : "") +
        (idle ? " is-idle" : "") +
        (controlsDismissed ? " controls-dismissed" : "") +
        (channelOverlay ? " show-channel-overlay" : "")
      }
      data-mode={mode}
      ref={stageRef}
    >
      <video
        ref={videoRef}
        playsInline
        crossOrigin="anonymous"
        aria-label="Channel Playback"
        onClick={() => {
          if (revealOnlyTap.current) {
            revealOnlyTap.current = false;
            return;
          }
          togglePlay();
        }}
      />
      <canvas
        ref={freezeRef}
        className="playback-freeze"
        hidden
        aria-hidden="true"
      />
      {notice && (
        <div className="playback-notice" role="status">
          {notice}
        </div>
      )}
      {showDetails && channelId && session && (
        <PlaybackDetails
          session={session}
          videoRef={videoRef}
          hlsRef={hlsRef}
          transfersRef={transfersRef}
        />
      )}
      {caption && (
        <div className="playback-subtitles" aria-live="off">
          {caption}
        </div>
      )}
      {(channelId === null || status || qualityNotice) && (
        <div className="playback-message" role={channelId !== null && error ? "alert" : "status"}>
          {channelId === null ? "Select a channel to watch" : error || offline ? status : qualityNotice || status}
          {offline && (
            <>
              <button type="button" onClick={() => retryConnection.current?.()}>Retry</button>
              <button type="button" onClick={onClose}>Close</button>
            </>
          )}
          {channelId !== null && error && atCapacity && (
            <button type="button" onClick={() => setGeneration((n) => n + 1)}>Retry</button>
          )}
          {channelId !== null && error && codecError && (
            <button type="button" onClick={() => setShowCodecHelp(true)}>
              More Info
            </button>
          )}
        </div>
      )}
      {showCodecHelp && (
        <CodecHelp
          nativeServer={nativeCodecError}
          missingCodecs={missingCodecs}
          onClose={() => setShowCodecHelp(false)}
        />
      )}
      {channelId && session && (
        <PlayerControls
          onWakeControls={() => wakeControls.current()}
          onHideControls={() => {
            setControlsDismissed(true);
            setIdle(true);
          }}
          session={qualitySession}
          paused={paused}
          time={clock.time}
          duration={clock.duration}
          volume={volume}
          muted={muted}
          quality={displayedQuality}
          currentQuality={currentQuality}
          qualities={manualQualityChoices(sourceQuality, clientQualityMax)}
          tracks={session.subtitles ?? []}
          audioTracks={session.audioTracks ?? []}
          audioTrackIndex={session.plan.audioTrackIndex}
          onAudioTrack={chooseAudio}
          subtitleIndex={activeTrack?.index ?? null}
          onTogglePlay={togglePlay}
          onVolume={chooseVolume}
          onToggleMute={toggleMute}
          onQuality={chooseQuality}
          onSubtitleTrack={(track) =>
            setSubtitleChoice(track ? { track, mediaFileId: session.mediaFileId } : false)
          }
          detailsOn={showDetails}
          onToggleDetails={() => setShowDetails((on) => !on)}
          onFullscreen={fullscreen}
          large={large}
          onToggleLarge={toggleLarge}
        />
      )}
    </div>
  );
}
