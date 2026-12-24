import { useEffect, useState, type FormEvent } from 'react';
import { apiFetch } from '../../api/access';

type Policy = { enabled: boolean; windowStart: string; windowEnd: string };
type Automation = Policy & { available: boolean };
const endpoint = '/api/admin/server-updates/automation';

export default function WindowsUpdateSettings({ timeZone }: { timeZone?: string }) {
  const [policy, setPolicy] = useState<Automation | null>(null);
  const [status, setStatus] = useState('');
  const [saving, setSaving] = useState(false);

  useEffect(() => {
    const controller = new AbortController();
    void apiFetch(endpoint, { signal: controller.signal }).then(async response => {
      if (response.status === 404) return; // Older or unsigned Windows builds.
      if (!response.ok) throw new Error();
      const next: Automation = await response.json();
      if (!controller.signal.aborted) setPolicy(next);
    }).catch(() => { if (!controller.signal.aborted) setStatus('Could not load Windows update settings.'); });
    return () => controller.abort();
  }, []);

  async function save(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    // Read the submitted values so browsers and remote-friendly WebViews use
    // the same time format and validation.
    const fields = new FormData(event.currentTarget);
    setSaving(true);
    setStatus('');
    try {
      const enabled = fields.has('enabled');
      const windowStart = fields.get('windowStart');
      const windowEnd = fields.get('windowEnd');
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
      setPolicy(await response.json());
      setStatus('Windows update settings saved.');
    } catch {
      setStatus('Could not save Windows update settings.');
    } finally {
      setSaving(false);
    }
  }

  if (!policy) return status ? <p role="status">{status}</p> : null;
  return <form key={`${policy.enabled}-${policy.windowStart}-${policy.windowEnd}`} onSubmit={save} className="server-update-settings">
    <h3>Automatic Windows Updates</h3>
    <p>During the maintenance window, AlreadyOn can install a verified update when playback, library maintenance and benchmarks are idle. The server restarts to apply it.</p>
    {!policy.available && <p>A Windows administrator must run <code>alreadyon-server.exe enable-native-updates</code> before automatic updates can run.</p>}
    <label>
      <input name="enabled" type="checkbox" defaultChecked={policy.enabled} disabled={saving || !policy.available && !policy.enabled} />
      Enable automatic Windows updates
    </label>
    <div className="server-update-window">
      <label>Window starts <input name="windowStart" type="text" required pattern="[0-9]{2}:[0-9]{2}" maxLength={5} size={5}
        defaultValue={policy.windowStart} disabled={saving} /></label>
      <label>Window ends <input name="windowEnd" type="text" required pattern="[0-9]{2}:[0-9]{2}" maxLength={5} size={5}
        defaultValue={policy.windowEnd} disabled={saving} /></label>
    </div>
    <p>Enter times in 24-hour HH:MM format using the server clock{timeZone ? ` (${timeZone})` : ''}.</p>
    <button type="submit" disabled={saving}>{saving ? 'Saving…' : 'Save Update Schedule'}</button>
    {status && <p role="status">{status}</p>}
  </form>;
}
