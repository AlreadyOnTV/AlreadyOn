//go:build e2e

package playback

// FixtureCapacity scopes a deterministic capacity result to the synthetic ladder
// scenario. Real startup calibration remains exercised separately; this helper
// is absent from production builds and never writes a cache or database record.
func (c *Capacity) FixtureCapacity(threads int) func() {
	c.mu.Lock()
	status, hdr, profiles, calibrated := c.status, c.hdr, c.profiles, c.calibrated
	c.status = CapacityStatus{}
	c.hdr = nil
	c.mu.Unlock()
	profile := ProfileCapacity{SourceClass: SourceH264HD, SourceWidth: 1920, SourceHeight: 1080, SourceFPS: 60, Height: 720, FPS: 30, Threads: threads, Streams: 2, SingleSpeed: 4, Speeds: []float64{4, 4}, Verified: true}
	baseline := profile
	baseline.TargetHeight, baseline.Height = AutoCapacityHeight, AutoCapacityHeight
	c.publishProfiles([]ProfileCapacity{baseline, profile})
	return func() {
		c.mu.Lock()
		defer c.mu.Unlock()
		c.status, c.hdr, c.profiles, c.calibrated = status, hdr, profiles, calibrated
	}
}

// FixtureSharingCapacity is a deterministic result for capacity sharing: one
// 1080p conversion fills the server, while two 720p conversions fit together.
func (c *Capacity) FixtureSharingCapacity(threads int) func() {
	restore := c.FixtureCapacity(threads)
	full := ProfileCapacity{SourceClass: SourceH264HD, SourceWidth: 1920, SourceHeight: 1080, SourceFPS: 60, Height: 1080, FPS: 30, Threads: threads, Streams: 1, SingleSpeed: 2, Speeds: []float64{2}, Verified: true}
	half := full
	half.Height, half.Streams, half.Speeds = 720, 2, []float64{4, 4}
	baseline := half
	baseline.TargetHeight, baseline.Height, baseline.Streams, baseline.Speeds = AutoCapacityHeight, AutoCapacityHeight, 4, []float64{4, 4, 4, 4}
	c.publishProfiles([]ProfileCapacity{baseline, half, full})
	return restore
}
