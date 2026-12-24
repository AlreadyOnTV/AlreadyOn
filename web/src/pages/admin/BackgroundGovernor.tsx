import { useEffect, useState } from 'react';
import { apiFetch } from '../../api/access';

type Resources = {
  available: boolean;
  cpuPercent: number;
  protectedCpuPercent: number;
  backgroundCpuCores: number;
  cpuAllowanceCores: number;
  availableRamPercent: number | null;
  pagingLimited: boolean;
  diskBusyPercent: number;
  diskMetricsAvailable: boolean;
  diskLimited: boolean;
  backgroundDiskReadsDominant: boolean;
  networkMbps: number;
  protectedNetworkMbps: number;
  networkAllowanceMbps: number;
};
type Status = { resources: Resources; workloads: { name: string; allowed: number; claimed: number; limit: string }[] };
const limits: Record<string, string> = {
  cpu: 'Protected CPU demand', disk: 'Storage contention', ram: 'Low available memory',
  swap: 'Sustained paging', network: 'Network congestion', metrics: 'Waiting for host metrics',
  recovery: 'Waiting for pressure to ease', benchmark: 'Benchmark reservation',
  library: 'Library scan reservation', playback: 'Foreground playback',
};

export default function BackgroundGovernor() {
  const [status, setStatus] = useState<Status | null>(null);
  const [error, setError] = useState(false);

  // Poll after each response so a slow server cannot accumulate requests.
  useEffect(() => {
    const controller = new AbortController();
    let timer: ReturnType<typeof setTimeout> | undefined;
    async function update() {
      try {
        const response = await apiFetch('/api/admin/background-governor', { signal: controller.signal });
        if (!response.ok) throw new Error();
        const next: Status | null = await response.json();
        if (!controller.signal.aborted) {
          setStatus(next);
          setError(false);
        }
      } catch {
        if (!controller.signal.aborted) setError(true);
      }
      if (!controller.signal.aborted) timer = setTimeout(() => void update(), 3000);
    }
    void update();
    return () => { controller.abort(); clearTimeout(timer); };
  }, []);

  const host = status?.resources;
  return <section className="admin-card" aria-labelledby="background-governor-title">
    <h3 id="background-governor-title">Background Processing</h3>
    {(!host?.available || error) && <p role="status">{error ? 'Could not read governor diagnostics.' : 'Waiting for host metrics.'}</p>}
    {host?.available && !error && <dl className="server-build-details">
      <div><dt>CPU</dt><dd>{host.cpuPercent.toFixed(0)}% busy, {host.protectedCpuPercent.toFixed(0)}% protected. Background cores used {host.backgroundCpuCores.toFixed(1)} of {host.cpuAllowanceCores.toFixed(1)} allowed.</dd></div>
      <div><dt>Memory</dt><dd>{host.availableRamPercent == null ? 'Unavailable' : `${host.availableRamPercent.toFixed(0)}% available`}{host.pagingLimited && ' · Sustained paging'}</dd></div>
      <div><dt>Storage</dt><dd>{host.diskMetricsAvailable ? `${host.diskBusyPercent.toFixed(0)}% busiest disk` : 'Device counters unavailable'}{host.diskLimited ? ' · Storage contention' : host.backgroundDiskReadsDominant ? ' · Background reads dominate' : ''}</dd></div>
      <div><dt>Network</dt><dd>{host.networkMbps.toFixed(1)} Mbps total, {host.protectedNetworkMbps.toFixed(1)} Mbps protected, {host.networkAllowanceMbps.toFixed(1)} Mbps available to metadata.</dd></div>
    </dl>}
    {status && !error && <dl className="server-build-details">
      {status.workloads.map(work => <div key={work.name}>
        <dt>{work.name}</dt>
        <dd>{work.claimed} claimed, {work.allowed} allowed{work.limit && ` · ${limits[work.limit] ?? work.limit}`}</dd>
      </div>)}
    </dl>}
  </section>;
}
