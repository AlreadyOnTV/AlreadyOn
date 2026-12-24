package governor

import (
	"math"
	"time"
)

const (
	workloadCount  = 6
	LimitBenchmark = "benchmark"
	LimitLibrary   = "library"
)

type workloadBudget struct {
	target, quiet int
	limit         string
}

// ResourceUsage is one host sample and the allowances derived from it. CPU
// allowance is expressed in logical cores, network allowance in decimal Mbps.
type ResourceUsage struct {
	Available            bool     `json:"available"`
	CPUPercent           float64  `json:"cpuPercent"`
	BackgroundCPUCores   float64  `json:"backgroundCpuCores"`
	ProtectedCPUPercent  float64  `json:"protectedCpuPercent"`
	CPUAllowanceCores    float64  `json:"cpuAllowanceCores"`
	AvailableRAMPercent  *float64 `json:"availableRamPercent"`
	PagingLimited        bool     `json:"pagingLimited"`
	DiskBusyPercent      float64  `json:"diskBusyPercent"`
	DiskMetricsAvailable bool     `json:"diskMetricsAvailable"`
	DiskLimited          bool     `json:"diskLimited"`
	BackgroundDiskReads  bool     `json:"backgroundDiskReadsDominant"`
	NetworkMbps          float64  `json:"networkMbps"`
	ProtectedNetworkMbps float64  `json:"protectedNetworkMbps"`
	NetworkAllowanceMbps float64  `json:"networkAllowanceMbps"`
}

type WorkloadStatus struct {
	Name    string `json:"name"`
	Allowed int    `json:"allowed"`
	Claimed int    `json:"claimed"`
	Limit   string `json:"limit"`
}

type Diagnostics struct {
	Resources ResourceUsage    `json:"resources"`
	Workloads []WorkloadStatus `json:"workloads"`
}

func isAnalysis(prio int) bool   { return prio == PriorityHigh || prio == PriorityLow }
func workloadIndex(prio int) int { return prio - PriorityBenchmark }

func (g *Governor) singleAnalysisLocked() bool {
	return g.serialAnalysis && (!g.host.DiskMetricsAvailable || g.host.DiskBusyPercent >= 65)
}

func (g *Governor) sharedTargetLocked(prio int) int {
	if prio == PriorityBenchmark && g.target > 0 {
		// A controlled multi-stream measurement has its own exclusive reservation.
		return max(g.target, 4)
	}
	return g.target
}

func (g *Governor) targetLocked(prio int) int {
	limit := g.sharedTargetLocked(prio)
	if state, ok := g.workloads[prio]; ok {
		if prio == PriorityMetadata && limit > 0 {
			return state.target
		}
		limit = min(limit, state.target)
	}
	if isAnalysis(prio) && g.singleAnalysisLocked() {
		limit = min(limit, 1)
	}
	return limit
}

func (g *Governor) limitLocked(prio int) string {
	if g.limit != "" {
		return g.limit
	}
	if state := g.workloads[prio]; state.limit != "" {
		return state.limit
	}
	if !g.eligibleLocked(prio) {
		switch {
		case g.groups[PriorityBenchmark] > 0:
			return LimitBenchmark
		case g.groups[PriorityLibrary] > 0:
			return LimitLibrary
		default:
			return LimitPlayback
		}
	}
	if g.playbackRecovery && isAnalysis(prio) {
		return LimitRecovery
	}
	return ""
}

func ramp(current workloadBudget, pressure string, ceiling int) workloadBudget {
	if pressure != "" {
		return workloadBudget{limit: pressure}
	}
	current.limit = ""
	current.quiet++
	if current.quiet >= 2 {
		current.target, current.quiet = max(1, current.target*2), 0
	}
	current.target = min(current.target, ceiling)
	if current.target == 0 {
		current.limit = LimitRecovery
	}
	return current
}

func (g *Governor) unavailableLocked() {
	g.host = ResourceUsage{}
	g.networkBytes.Store(0)
	g.target, g.quiet, g.limit = 0, 0, LimitMetrics
	g.contention++
	clear(g.workloads)
	g.applyLocked()
	g.signalLocked()
}

func (g *Governor) updateWorkloadsLocked(sample Sample, protected, own float64, interval time.Duration, swap, diskRelieved, ownDisk bool) {
	g.playbackRecovery = false
	diskLimited := sample.DiskUtil >= HighPercent && !diskRelieved
	totalNetwork := max(0, sample.NetworkMbps)
	backgroundMbps := float64(g.networkBytes.Swap(0)) * 8 / max(.001, interval.Seconds()) / 1e6
	protectedNetwork := max(0, totalNetwork-backgroundMbps)
	networkAllowance := max(0, float64(NetworkBytesPerSecond)*8/1e6-protectedNetwork)
	g.host = ResourceUsage{
		Available: true, CPUPercent: g.cpu, BackgroundCPUCores: own,
		ProtectedCPUPercent: protected, CPUAllowanceCores: g.allowance, PagingLimited: swap,
		DiskBusyPercent: sample.DiskUtil, DiskLimited: diskLimited, BackgroundDiskReads: ownDisk,
		NetworkMbps: totalNetwork, ProtectedNetworkMbps: protectedNetwork, NetworkAllowanceMbps: networkAllowance,
	}
	for _, disk := range sample.Disks {
		if disk.Utilization != nil {
			g.host.DiskMetricsAvailable = true
			break
		}
	}
	if sample.MemTotal > 0 {
		percent := 100 * float64(sample.MemAvailable) / float64(sample.MemTotal)
		g.host.AvailableRAMPercent = &percent
	}

	hard := commonPressure(sample, protected, swap)
	// The CPU token bucket protects host capacity as external demand
	// increases; fewer concurrent jobs also reduces cache and seek churn.
	ceiling := max(1, min(g.max, int(math.Ceil(g.allowance))))
	host := ramp(workloadBudget{target: g.target, quiet: g.quiet}, hard, ceiling)
	g.target, g.quiet, g.limit = host.target, host.quiet, host.limit
	if g.workloads == nil {
		g.workloads = make(map[int]workloadBudget)
	}
	for prio := PriorityBenchmark; prio <= PriorityMetadata; prio++ {
		pressure, cap := hard, ceiling
		if pressure == "" {
			switch {
			case prio != PriorityMetadata && diskLimited:
				pressure = LimitDisk
			case prio == PriorityMetadata && networkAllowance < 1:
				pressure = LimitNetwork
			}
		}
		switch prio {
		case PriorityBenchmark:
			cap = max(4, cap)
			if pressure != "" {
				g.contention++
			}
		case PrioritySchedule, PriorityLibrary:
			cap = 1 // Cooperative database work stays bounded between checkpoints.
		case PriorityMetadata:
			cap = min(4, max(1, int(math.Ceil(networkAllowance/100))))
		}
		budget, measured := g.workloads[prio]
		if !measured {
			budget.target = g.target
		}
		g.workloads[prio] = ramp(budget, pressure, cap)
	}
}

// BenchmarkSample validates a wall-clock measurement against changes in host
// pressure. A subprocess can still be alive and paused when the window ends.
func BenchmarkSample() func() bool {
	g := defaultPool.Load()
	if g == nil || g.fixed {
		return func() bool { return true }
	}
	g.mu.Lock()
	epoch := g.contention
	started := g.targetLocked(PriorityBenchmark) > 0
	g.mu.Unlock()
	return func() bool {
		g.mu.Lock()
		defer g.mu.Unlock()
		return started && g.contention == epoch && g.targetLocked(PriorityBenchmark) > 0
	}
}

// Snapshot exposes the same decisions used for admission, without inspecting
// file paths or process command lines.
func Snapshot() *Diagnostics {
	g := defaultPool.Load()
	if g == nil {
		return nil
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	d := &Diagnostics{Resources: g.host}
	names := [workloadCount]string{"Benchmarks", "Library discovery and probing", "Keyframe indexing", "Loudness analysis", "Schedule maintenance", "Metadata transfers"}
	for i, name := range names {
		prio := PriorityBenchmark + i
		entry := WorkloadStatus{Name: name, Limit: g.limitLocked(prio), Allowed: g.targetLocked(prio)}
		if !g.eligibleLocked(prio) {
			entry.Allowed = 0
		}
		for t := range g.tickets {
			if t.prio == prio {
				entry.Claimed++
			}
		}
		// A job reservation can include subprocess tickets for the same work.
		entry.Claimed = max(entry.Claimed, g.groups[prio])
		d.Workloads = append(d.Workloads, entry)
	}
	return d
}
