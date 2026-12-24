import { useEffect, useId, useRef, useState, type KeyboardEvent } from "react";
import { apiFetch } from "../api/access";
import { useAccount } from "../users/AccountContext";
import "./GuideUpdateNotice.css";

type Update = { id: string; version: string; buildNumber?: number; releaseUrl?: string; readOnly?: boolean; simulated?: boolean };
type UpgradeProgress = { phase: "running" | "failed" | "restarted"; message: string; buildNumber: number };
const noticePath = "/api/admin/server-updates";

function moveBetweenActions(event: KeyboardEvent<HTMLDivElement>) {
  if (event.key !== "ArrowLeft" && event.key !== "ArrowRight") return;
  const buttons = Array.from(event.currentTarget.querySelectorAll<HTMLButtonElement>("button:not(:disabled)"));
  const focused = buttons.findIndex(button => button === event.target);
  if (focused < 0) return;
  event.preventDefault();
  const step = event.key === "ArrowLeft" ? -1 : 1;
  buttons[Math.min(buttons.length - 1, Math.max(0, focused + step))]?.focus();
}

type Dismissal = { dismissedId: string | null; onDismiss: (id: string) => void };

export default function GuideUpdateNotice(dismissal: Dismissal) {
  const { isOwner, username } = useAccount();
  // Remount when the signed-in account changes so a previous owner's candidate
  // or confirmation cannot survive an account transition.
  return isOwner ? <OwnerUpdateNotice key={username} {...dismissal} /> : null;
}

function OwnerUpdateNotice({ dismissedId, onDismiss }: Dismissal) {
  const [candidate, setCandidate] = useState<Update | null>(null);
  const update = candidate?.id === dismissedId ? null : candidate;
  const [busy, setBusy] = useState(false);
  const [confirming, setConfirming] = useState(false);
  const [error, setError] = useState("");
  const [result, setResult] = useState("");
  const [progress, setProgress] = useState<UpgradeProgress | null>(null);
  const dialog = useRef<HTMLDialogElement>(null);
  const title = useId();
  const description = useId();
  const requestPending = useRef(false);
  const noticeRevision = useRef(0);

  useEffect(() => {
    const controller = new AbortController();
    async function refresh() {
      if (requestPending.current || dialog.current?.open) return;
      const current = ++noticeRevision.current;
      try {
        const response = await apiFetch(`${noticePath}/notice`, { signal: controller.signal });
        if (!response.ok) {
          // The server keeps a verified feed through brief outages. If it
          // reports no usable feed, clear the previously displayed candidate.
          if (response.status === 503 && !controller.signal.aborted && current === noticeRevision.current && !dialog.current?.open) setCandidate(null);
          return;
        }
        const data: { update: Update | null } = await response.json();
        if (!controller.signal.aborted && current === noticeRevision.current && !dialog.current?.open) setCandidate(data.update);
      } catch { /* A transient check failure must not interrupt guide playback. */ }
    }
    void refresh();
    const timer = window.setInterval(() => void refresh(), 5 * 60_000);
    window.addEventListener("focus", refresh);
    return () => {
      controller.abort();
      window.clearInterval(timer);
      window.removeEventListener("focus", refresh);
    };
  }, [progress?.phase]);

  const monitoring = progress?.phase === "running";
  useEffect(() => {
    const controller = new AbortController();
    // Keep polling through the service restart so a successful POST does not
    // leave the guide on an outdated build or a permanent progress message.
    async function refreshStatus() {
      try {
        const response = await apiFetch(`${noticePath}/status`, { signal: controller.signal });
        if (!response.ok) return;
        const status: UpgradeProgress | null = await response.json();
        if (!controller.signal.aborted && status) {
          // Keep a result for guides that observed the upgrade, without
          // showing an old completion banner on unrelated later visits.
          setProgress(previous => status.phase === "running" || previous?.buildNumber === status.buildNumber ? status : previous);
        }
      } catch { /* The web service can be offline briefly during installation. */ }
    }
    void refreshStatus();
    const timer = monitoring ? window.setInterval(() => void refreshStatus(), 2000) : undefined;
    return () => {
      controller.abort();
      window.clearInterval(timer);
    };
  }, [monitoring]);

  async function submit(action: "apply" | "snooze") {
    if (!update || requestPending.current) return;
    requestPending.current = true;
    noticeRevision.current++;
    setBusy(true);
    setError("");
    try {
      const response = await apiFetch(`${noticePath}/${action}`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ id: update.id }),
      });
      if (!response.ok) {
        const data = await response.json().catch(() => null);
        throw new Error(data?.error || "The request could not be completed. Please try again.");
      }
      if (action === "snooze") {
        setCandidate(null);
        setResult("");
      } else {
        const data: { message: string; simulated?: boolean } = await response.json();
        if (data.simulated) {
          setResult(data.message);
        } else {
          setProgress({ phase: "running", message: data.message, buildNumber: update.buildNumber ?? 0 });
          setCandidate(null);
        }
        dialog.current?.close();
      }
    } catch (failure) {
      setError(failure instanceof Error ? failure.message : "The request could not be completed.");
    } finally {
      requestPending.current = false;
      setBusy(false);
    }
  }

  const progressMessage = progress?.phase === "failed" && update?.buildNumber !== progress.buildNumber ? "" : progress?.message;
  if (!update && !result && !progressMessage) return null;
  return (
    <section className="guide-update-notice" aria-label="Server upgrade notice">
      <div className="guide-update-notice-copy" role="status">
        {update && <>
          <strong>A server upgrade is available</strong>
          <span>{update.version}{update.buildNumber ? ` · Build ${update.buildNumber}` : ""}{update.simulated ? " · Preview" : ""}</span>
          {update.readOnly && update.releaseUrl && <a href={update.releaseUrl} target="_blank" rel="noreferrer">View release</a>}
        </>}
        {result && <span>{result}</span>}
        {progressMessage && <span>{progressMessage}</span>}
        {error && !confirming && <span className="guide-update-error">{error}</span>}
      </div>
      {update && <>
        <div className="guide-update-actions" onKeyDown={moveBetweenActions}>
          <button type="button" className="guide-update-primary" disabled={busy || monitoring || update.readOnly} title={update.readOnly ? "In-app installation is unavailable" : undefined} onClick={() => { setError(""); dialog.current?.showModal(); setConfirming(true); }}>Update Now</button>
          <button type="button" disabled={busy} onClick={() => { onDismiss(update.id); setResult(""); setError(""); }}>Dismiss</button>
          <button type="button" disabled={busy} onClick={() => void submit("snooze")}>Dismiss for 30 Days</button>
        </div>
        <dialog ref={dialog} className="guide-update-dialog" aria-labelledby={title} aria-describedby={description} onClose={() => setConfirming(false)} onCancel={event => { if (busy) event.preventDefault(); }}>
          <h2 id={title}>Update the server?</h2>
          <p id={description}>Installing {update.version} will restart the server and interrupt active streams.</p>
          {update.simulated && <p>This preview simulates the upgrade without restarting the server.</p>}
          {error && <p className="guide-update-error" role="alert">{error}</p>}
          <div className="guide-update-actions" onKeyDown={moveBetweenActions}>
            <button type="button" disabled={busy} onClick={() => dialog.current?.close()}>Cancel</button>
            <button type="button" className="guide-update-primary" disabled={busy} onClick={() => void submit("apply")}>{busy ? "Starting…" : "Update Now"}</button>
          </div>
        </dialog>
      </>}
    </section>
  );
}
