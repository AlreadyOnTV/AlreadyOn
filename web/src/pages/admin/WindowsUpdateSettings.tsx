import { useEffect, useState, type FormEvent } from 'react';
import { apiFetch } from '../../api/access';

type Policy = { enabled: boolean; windowStart: string; windowEnd: string };
type Automation = Policy & { available: boolean };
const endpoint = '/api/admin/server-updates/automation';

export default function WindowsUpdateSettings({ timeZone }: { timeZone?: string }) {
  // Keep edits local until the owner explicitly saves the schedule.
  const [saved, setSaved] = useState<Automation | null>(null);
  const [draft, setDraft] = useState<Policy | null>(null);
  const [status, setStatus] = useState('');
  const [saving, setSaving] = useState(false);

  useEffect(() => {
    const controller = new AbortController();
    void apiFetch(endpoint, { signal: controller.signal }).then(async response => {
      if (response.status === 404) return; // Older or unsigned Windows builds.
      if (!response.ok) throw new Error();
      const policy: Automation = await response.json();
      if (!controller.signal.aborted) {
        setSaved(policy);
        setDraft(policy);
      }
    }).catch(() => { if (!controller.signal.aborted) setStatus('Could not load Windows update settings.'); });
    return () => controller.abort();
  }, []);

  async function save(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!draft) return;
    const fields = new FormData(event.currentTarget);
    setSaving(true);
    setStatus('');
    try {
      const enabled = draft.enabled;
      const windowStart = String(fields.get('windowStart') ?? draft.windowStart);
      const windowEnd = String(fields.get('windowEnd') ?? draft.windowEnd);
      const response = await apiFetch(endpoint, {
        method: 'PUT',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ enabled, windowStart, windowEnd }),
      });
      if (!response.ok) {
        const { error } = await response.json();
        setStatus(error || 'Could not save Windows update settings.');
        return;
      }
      const policy: Automation = await response.json();
      setSaved(policy);
      setDraft(policy);
      setStatus('Windows update settings saved.');
    } catch {
      setStatus('Could not save Windows update settings.');
    } finally {
      setSaving(false);
    }
  }

  if (!saved || !draft) return status ? <p role="status">{status}</p> : null;
  const dirty = saved.enabled !== draft.enabled || saved.windowStart !== draft.windowStart || saved.windowEnd !== draft.windowEnd;
  return <form onSubmit={save} className="server-update-settings">
    <h3>Automatic Windows Updates</h3>
    <p>During the maintenance window, AlreadyOn can install a verified update when playback, library maintenance and benchmarks are idle. The server restarts to apply it.</p>
    {!saved.available && <p>A Windows administrator must run <code>alreadyon-server.exe enable-native-updates</code> before automatic updates can run.</p>}
    <label>
      <input type="checkbox" checked={draft.enabled} disabled={saving || !saved.available && !draft.enabled}
        onChange={event => setDraft({ ...draft, enabled: event.target.checked })} />
      Enable automatic Windows updates
    </label>
    <div className="server-update-window">
      <label>Window starts <input name="windowStart" type="time" required value={draft.windowStart} disabled={saving}
        onInput={event => setDraft({ ...draft, windowStart: event.currentTarget.value })} /></label>
      <label>Window ends <input name="windowEnd" type="time" required value={draft.windowEnd} disabled={saving}
        onInput={event => setDraft({ ...draft, windowEnd: event.currentTarget.value })} /></label>
    </div>
    <p>Times use the server clock{timeZone ? ` (${timeZone})` : ''}.</p>
    <button type="submit" disabled={!dirty || saving}>{saving ? 'Saving…' : 'Save Update Schedule'}</button>
    {status && <p role="status">{status}</p>}
  </form>;
}
