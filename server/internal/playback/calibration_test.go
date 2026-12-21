// Calibration policy tests use controlled measurements to verify conservative admission.
package playback

import (
	"context"
	"errors"
	"github.com/alreadyonapp/alreadyon/server/internal/library"
	"slices"
	"testing"
	"time"
)

func TestCalibrationRecommendsFullForLargeQuickDifference(t *testing.T) {
	now := time.Now()
	profile := ProfileCapacity{SourceClass: SourceH264HD, Encoder: EncoderIntelQSV, Height: 1080, FPS: 30, SourceFPS: 30, Threads: 4, Verified: true, Streams: 4, SingleSpeed: 1.4, SingleStreamSpeed: 2, Speeds: []float64{1.4, 1.4, 1.4, 1.4}}
	c := &Calibration{}
	c.remember("full", calibrationCache{At: now.Add(-time.Minute), Profiles: []ProfileCapacity{profile}})
	quick := profile
	quick.Streams = 1
	quick.SingleSpeed = 1
	quick.SingleStreamSpeed = 1
	quick.Speeds = []float64{1}
	c.remember("quick", calibrationCache{At: now, Profiles: []ProfileCapacity{quick}})
	if !c.Status().RecommendFull {
		t.Fatal("large quick/full difference did not request a full test")
	}
	quick.SingleSpeed = 1.6
	quick.SingleStreamSpeed = 1.6
	quick.Speeds = []float64{1.6}
	c.remember("quick", calibrationCache{At: now, Profiles: []ProfileCapacity{quick}})
	if c.Status().RecommendFull {
		t.Fatal("similar quick/full result incorrectly requested a full test")
	}
	// A different validated concurrency count is expected: Quick checks one.
	quick.SingleSpeed = 2
	quick.SingleStreamSpeed = 2
	quick.Speeds = []float64{2}
	c.remember("quick", calibrationCache{At: now, Profiles: []ProfileCapacity{quick}})
	if c.Status().RecommendFull {
		t.Fatal("quick/full stream-count difference was treated as degradation")
	}
	// A new Full Test supersedes the older Quick Test comparison.
	c.remember("full", calibrationCache{At: now.Add(time.Second), Profiles: []ProfileCapacity{profile}})
	if c.Status().RecommendFull {
		t.Fatal("new full result retained an old quick recommendation")
	}
}

func TestFullCalibrationUsesShortStatisticallyUsefulWindows(t *testing.T) {
	if fullSampleWarmup != 500*time.Millisecond || fullSampleWindow != 2*time.Second {
		t.Fatalf("full sample timing = %s + %s", fullSampleWarmup, fullSampleWindow)
	}
	// Even the slowest supported fixture observes 48 frames in the window.
	// Borderline concurrent capacity still receives the existing second sample.
	if int(24*fullSampleWindow.Seconds()) != 48 {
		t.Fatal("full sample window does not observe 48 frames at 24 fps")
	}
}

func TestFullCalibrationBenchmarksFourKHardwareOutput(t *testing.T) {
	if got := benchmarkOutputHeight(1080, 2160, EncoderIntelQSV, true); got != UHDHeight {
		t.Fatalf("full hardware output = %d", got)
	}
	for _, got := range []int{
		benchmarkOutputHeight(1080, 2160, "", true),
		benchmarkOutputHeight(1080, 2160, EncoderIntelQSV, false),
		benchmarkOutputHeight(1080, 1080, EncoderIntelQSV, true),
	} {
		if got != 1080 {
			t.Fatalf("non-4K case changed output to %d", got)
		}
	}
}

func TestCalibrationRejectsStarvingConcurrentStream(t *testing.T) {
	c := &Calibration{Tuner: &Tuner{}}
	c.measure = func(_ context.Context, _ calibrationCase, n int) ([]float64, error) {
		switch n {
		case 1:
			return []float64{3}, nil
		case 2:
			return []float64{2, 2}, nil
		default:
			return []float64{4, 4, 4, .9}, nil
		}
	}
	p := c.evaluate(context.Background(), calibrationCase{}, nil)
	if p.Streams != 2 {
		t.Fatalf("validated %d, want 2", p.Streams)
	}
}
func TestCalibrationConfirmsBorderlineCapacity(t *testing.T) {
	calls := 0
	c := &Calibration{Tuner: &Tuner{}}
	c.measure = func(_ context.Context, _ calibrationCase, n int) ([]float64, error) {
		if n == 1 {
			return []float64{3}, nil
		}
		calls++
		if calls == 1 {
			return []float64{1.4, 1.4}, nil
		}
		return []float64{1.2, 1.2}, nil
	}
	p := c.evaluate(context.Background(), calibrationCase{}, nil)
	if p.Streams != 1 || calls != 2 {
		t.Fatalf("streams=%d calls=%d", p.Streams, calls)
	}
}
func TestCalibrationFailureRemainsUnverified(t *testing.T) {
	c := &Calibration{measure: func(context.Context, calibrationCase, int) ([]float64, error) { return nil, errors.New("unavailable") }}
	if p := c.evaluate(context.Background(), calibrationCase{}, nil); p.Verified || p.Streams != 0 {
		t.Fatal(p)
	}
}

func TestCalibratedAdmissionUsesPipelineCountAndUnknownFallback(t *testing.T) {
	source := sourceInfo()
	plan := Plan{Mode: "transcode", Height: 1080, FPS: 30}
	job := Job{Source: source, Plan: plan, Threads: 2}
	video, _ := Tracks(source)
	c := &Capacity{calibrated: true, memory: func() uint64 { return 64 << 30 }, profiles: []ProfileCapacity{{SourceClass: classifySource(video), SourceWidth: 1920, SourceHeight: 1080, SourceFPS: 60, Height: 1080, FPS: 30, Threads: 2, Streams: 2, Verified: true}}}
	if err := c.AdmissionError([]Job{job}, job); err != nil {
		t.Fatal(err)
	}
	if err := c.AdmissionError([]Job{job, job}, job); !errors.Is(err, ErrBusy) {
		t.Fatalf("third stream: %v", err)
	}
	unknown := job
	unknown.Threads = 4
	if err := c.AdmissionError([]Job{job}, unknown); !errors.Is(err, ErrBusy) {
		t.Fatalf("unknown concurrent path: %v", err)
	}
	c.profiles[0].Streams = 0
	if err := c.AdmissionError(nil, job); !errors.Is(err, ErrCapacityUnsustainable) {
		t.Fatalf("failed pipeline: %v", err)
	}
}

func TestCachedLimitFailureRetainsMeasuredLowerCount(t *testing.T) {
	c := &Calibration{Tuner: &Tuner{}}
	c.measure = func(_ context.Context, _ calibrationCase, n int) ([]float64, error) {
		if n >= 3 {
			return nil, errors.New("overloaded")
		}
		if n == 2 {
			return []float64{2, 2}, nil
		}
		return []float64{4}, nil
	}
	old := []ProfileCapacity{{Verified: true, Streams: 4}}
	if p := c.evaluate(context.Background(), calibrationCase{}, old); p.Streams != 2 {
		t.Fatalf("streams=%d", p.Streams)
	}
}

func TestCalibrationMeasuresThreeWhenFourCannotKeepUp(t *testing.T) {
	c := &Calibration{Tuner: &Tuner{}}
	c.measure = func(_ context.Context, _ calibrationCase, n int) ([]float64, error) {
		if n == 4 {
			return []float64{2, 2, 2, 0.9}, nil
		}
		speeds := make([]float64, n)
		for i := range speeds {
			speeds[i] = 2
		}
		return speeds, nil
	}
	if got := c.evaluate(context.Background(), calibrationCase{}, nil).Streams; got != 3 {
		t.Fatalf("expected three confirmed streams, got %d", got)
	}
}

func TestRepresentativePublishPreservesFullHDRMatrix(t *testing.T) {
	c := &Capacity{hdr: []HDRCapacity{{Encoder: EncoderIntelQSV, ToneMapper: "gpu", HardwareDecode: true, Transfer: "smpte2084", SourceFPS: 60, Threads: 2, Samples: []RungSample{{Height: 720, FPS: 30, Speed: 3}, {Height: 1080, FPS: 30, Speed: 2}}}}}
	c.publishProfiles([]ProfileCapacity{{Verified: true, Encoder: EncoderIntelQSV, SourceClass: SourceHEVCPQ, SourceFPS: 60, HardwareDecode: true, ToneMapper: "gpu", Threads: 2, Height: 1080, FPS: 30, SingleSpeed: 4, Streams: 2}})
	if len(c.hdr) != 1 || len(c.hdr[0].Samples) != 2 || c.hdr[0].Samples[0].Height != 720 || c.hdr[0].Samples[1].Speed != 4 {
		t.Fatalf("matrix overwritten: %+v", c.hdr)
	}
}

func TestPipelineRankingPrefersCPUThenGPUThenFidelityThenStreams(t *testing.T) {
	gpu := func(v float64) *float64 { return &v }
	base := ProfileCapacity{CPUCores: .5, GPUEngines: gpu(.5), Height: 1080, FPS: 30, ReferenceSSIM: gpu(.99), Streams: 2}
	for _, tc := range []struct {
		name   string
		change func(*ProfileCapacity)
		want   bool
	}{
		{"CPU before GPU", func(p *ProfileCapacity) { p.CPUCores = .3; p.GPUEngines = gpu(.9) }, true},
		{"GPU before streams", func(p *ProfileCapacity) { p.GPUEngines = gpu(.3); p.Streams = 1 }, true},
		{"fidelity before streams", func(p *ProfileCapacity) { p.ReferenceSSIM = gpu(.9); p.Streams = 4 }, false},
		{"streams last", func(p *ProfileCapacity) { p.Streams = 4 }, true},
		{"unknown GPU is not free", func(p *ProfileCapacity) { p.GPUEngines = nil }, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p := base
			tc.change(&p)
			if got := betterPipeline(p, base); got != tc.want {
				t.Fatalf("got %t", got)
			}
		})
	}
}

func TestAdmissionUsesClosestMeasuredSourceRate(t *testing.T) {
	source := sourceInfo()
	source.Streams[0].FrameRate = 24
	video, _ := Tracks(source)
	p := ProfileCapacity{Verified: true, SourceClass: classifySource(video), SourceWidth: video.Width, SourceHeight: video.Height, SourceFPS: 60, Height: 1080, FPS: 30, Threads: 2, Streams: 0}
	film := p
	film.SourceFPS = 24
	film.Streams = 2
	c := &Capacity{calibrated: true, profiles: []ProfileCapacity{p, film}, memory: func() uint64 { return 64 << 30 }}
	job := Job{Source: source, Plan: Plan{Mode: "transcode", Height: 1080, FPS: 24}, Threads: 2}
	if _, err := c.calibratedAdmission(nil, job); err != nil {
		t.Fatalf("60fps failure overrode working film-rate profile: %v", err)
	}
}

func TestUnmeasuredCalibrationAllowsTwoConversionSlots(t *testing.T) {
	c := &Capacity{memory: func() uint64 { return 16 << 30 }}
	c.resetCalibration()
	job := Job{Source: sourceInfo(), Plan: Plan{Mode: "transcode", Height: 1080, FPS: 30}, Threads: 2}
	settings := DefaultSettings()
	settings.AutoProcesses = true
	if got := EffectiveSettings(settings, c).MaxProcesses; got != 2 {
		t.Fatalf("effective process limit = %d, want 2", got)
	}
	if err := c.AdmissionError([]Job{job}, job); err != nil {
		t.Fatalf("second conversion: %v", err)
	}
	if err := c.AdmissionError([]Job{job, job}, job); !errors.Is(err, ErrBusy) {
		t.Fatalf("third conversion: %v", err)
	}
}

func TestCalibrationStatusIncludesQuickAndFullCases(t *testing.T) {
	c := &Calibration{}
	c.remember("quick", calibrationCache{Profiles: []ProfileCapacity{{
		SourceClass: SourceH264HD, SingleSpeed: 0.8, Verified: true,
	}}})
	c.remember("full", calibrationCache{Profiles: []ProfileCapacity{{
		SourceClass: SourceHEVCPQ, Encoder: EncoderIntelQSV, Streams: 2,
		SingleSpeed: 3, Speeds: []float64{2.1, 1.67}, Verified: true,
	}}})
	rows := c.Status().Results
	if len(rows) != 2 || rows[0].Passed || rows[0].Multiplier != 0.8 ||
		!rows[1].Passed || rows[1].Multiplier != 1.67 {
		t.Fatalf("unexpected test results: %+v", rows)
	}
}

func TestMixedConversionsUseMeasuredDemand(t *testing.T) {
	source := sourceInfo()
	video, _ := Tracks(source)
	light := ProfileCapacity{TargetHeight: AutoCapacityHeight, SourceClass: classifySource(video),
		SourceWidth: video.Width, SourceHeight: video.Height, SourceFPS: 60, Height: 360, FPS: 30,
		Threads: 2, Streams: 4, Verified: true}
	heavy := light
	heavy.TargetHeight, heavy.Height, heavy.Streams = 720, 720, 2
	c := &Capacity{memory: func() uint64 { return 16 << 30 }}
	c.publishProfiles([]ProfileCapacity{light, heavy})
	small := Job{Source: source, Plan: Plan{Mode: "transcode", Height: 360, FPS: 30}, Threads: 2}
	large := small
	large.Plan.Height = 720
	if c.Processes() != 4 {
		t.Fatalf("expected four verified baseline slots, got %d", c.Processes())
	}
	if err := c.AdmissionError([]Job{large, small}, small); err != nil {
		t.Fatalf("mixed load should fit: %v", err)
	}
	if err := c.AdmissionError([]Job{large, small, small}, small); !errors.Is(err, ErrBusy) {
		t.Fatalf("mixed load should reject overcommit: %v", err)
	}
}

func TestFullCalibrationLimitsAlternateBackendCoverage(t *testing.T) {
	primary := Plan{Height: UHDHeight, Decoder: "hardware", ToneMap: true, ToneMapper: "gpu"}
	if got := fullCalibrationHeights(true, 0, primary); len(got) != 6 ||
		got[0] != AutoCapacityHeight || got[1] != 480 || got[2] != 720 || got[3] != 1080 || got[4] != UHDHeight || got[5] != AutoMinHeight {
		t.Fatalf("primary HDR rungs: %v", got)
	}
	if got := fullCalibrationHeights(false, 0, primary); len(got) != 1 || got[0] != AutoCapacityHeight {
		t.Fatalf("alternate backend rungs: %v", got)
	}
	primary.ToneMapper = "cpu"
	if got := fullCalibrationHeights(true, 1, primary); len(got) != 2 || got[1] != UHDHeight {
		t.Fatalf("CPU tone-map fallback: %v", got)
	}
	primary.ToneMapper = "opencl"
	for _, variant := range []int{0, 1, 2} {
		got := fullCalibrationHeights(true, variant, primary)
		want := []int{AutoCapacityHeight, 480, 720, 1080, UHDHeight, AutoMinHeight}
		if !slices.Equal(got, want) {
			t.Fatalf("OpenCL variant %d rungs: %v, want %v", variant, got, want)
		}
	}
	if got := fullCalibrationHeights(false, 1, primary); len(got) != 0 {
		t.Fatalf("secondary API alternate coverage unexpectedly expanded: %v", got)
	}
	if representativeComparison(SourceHEVCPQ, 60, 2160) || representativeComparison(SourceHEVCHLG, 24, 2160) ||
		!representativeComparison(SourceHEVCPQ, 30, 2160) || !representativeComparison(SourceHEVCSDR, 30, 1080) || representativeComparison(SourceHEVCSDR, 30, 2160) {
		t.Fatal("alternate backends should compare SDR and 30 fps HDR")
	}
}

func TestFullCalibrationResumesOnlyMissingAndExpiredCases(t *testing.T) {
	now := time.Date(2026, 11, 23, 14, 0, 0, 0, time.UTC)
	source := sourceInfo()
	video, _ := Tracks(source)
	cases := func() []calibrationCase {
		var result []calibrationCase
		for _, height := range []int{360, 480, 720, 1080} {
			result = append(result, calibrationCase{class: SourceH264HD, source: source, plan: Plan{Height: height}})
		}
		return result
	}
	profile := func(height int, age time.Duration) ProfileCapacity {
		return ProfileCapacity{SourceClass: SourceH264HD, TargetHeight: height, SourceFPS: video.FrameRate, SourceHeight: video.Height,
			Verified: true, LastCompleted: now.Add(-age)}
	}
	history := []ProfileCapacity{profile(360, time.Hour), profile(480, 24*time.Hour), profile(720, 48*time.Hour)}
	due := dueFullCalibrationCases(cases(), history, now)
	if len(due) != 3 || due[0].plan.Height != 1080 || due[1].plan.Height != 720 || due[2].plan.Height != 480 {
		t.Fatalf("expected missing then oldest cases, got %+v", due)
	}
	// A completed case is not repeated. Interrupted 720p/480p cases keep their
	// old timestamps and are retried.
	history = append(history, profile(1080, 0))
	due = dueFullCalibrationCases(cases(), history, now)
	if len(due) != 2 || due[0].plan.Height != 720 || due[1].plan.Height != 480 {
		t.Fatalf("resume repeated a finished case: %+v", due)
	}
	// Older caches stamped failed samples; those cases stay due.
	failed := profile(1080, 0)
	failed.Verified = false
	history[len(history)-1] = failed
	due = dueFullCalibrationCases(cases(), history, now)
	if len(due) != 3 || due[0].plan.Height != 1080 {
		t.Fatalf("a failed sample was treated as fresh: %+v", due)
	}
}

func TestFailedCalibrationSampleKeepsValidatedResultAndStaysDue(t *testing.T) {
	now := time.Date(2026, 12, 21, 0, 3, 0, 0, time.UTC)
	verified := ProfileCapacity{SourceClass: SourceH264HD, TargetHeight: 720, Height: 720, Verified: true, Streams: 2, LastCompleted: now.Add(-25 * time.Hour)}
	failed := ProfileCapacity{SourceClass: SourceH264HD, TargetHeight: 720, Height: 720}
	profiles, recorded := recordCalibrationResult([]ProfileCapacity{verified}, failed, now)
	if recorded || len(profiles) != 1 || !profiles[0].Verified || profiles[0].Streams != 2 {
		t.Fatalf("a failed sample replaced validated data: %+v", profiles)
	}
	profiles, recorded = recordCalibrationResult(nil, failed, now)
	if !recorded || len(profiles) != 1 || !profiles[0].LastCompleted.IsZero() {
		t.Fatalf("a failed sample should be kept unstamped: %+v", profiles)
	}
	retry := ProfileCapacity{SourceClass: SourceH264HD, TargetHeight: 720, Height: 720, Verified: true, Streams: 1}
	profiles, recorded = recordCalibrationResult(profiles, retry, now)
	if !recorded || len(profiles) != 1 || !profiles[0].Verified || !profiles[0].LastCompleted.Equal(now) {
		t.Fatalf("a successful retry should replace the failure: %+v", profiles)
	}
}

func TestPreferredPipelineDoesNotTradeCheaperHDRForExactMeasuredHeight(t *testing.T) {
	source, _ := detailsFixture()
	video := &source.Streams[0]
	video.Width, video.Height, video.HDRStaticMetadata = 3840, 2160, true
	cpu := ProfileCapacity{SourceClass: SourceHEVCPQ, Encoder: EncoderIntelQSV, HardwareDecode: true,
		ToneMapper: "cpu", SourceFPS: 30, SourceWidth: 3840, SourceHeight: 2160,
		Height: 1080, FPS: 30, Verified: true, Threads: 2, Streams: 1, SingleSpeed: 2, CPUCores: 1.2}
	gpu := cpu
	gpu.Height, gpu.Streams, gpu.ToneMapper, gpu.CPUCores = 2160, 2, "gpu", 0.2
	c := &Capacity{profiles: []ProfileCapacity{cpu, gpu}}
	for _, height := range []int{720, 1080} {
		got, found := c.PreferredPipeline(source, EncoderIntelQSV, height)
		if !found || got.ToneMapper != "gpu" {
			t.Fatalf("%dp selected %+v, want GPU tone mapping", height, got)
		}
	}
}

func TestPartialFullCalibrationKeepsValidatedQuickRungs(t *testing.T) {
	baseline := ProfileCapacity{SourceClass: SourceHEVCSDR, TargetHeight: 360, Verified: true, Streams: 2}
	start := baseline
	start.TargetHeight = 720
	fullBaseline := baseline
	fullBaseline.Streams = 4
	merged := fillCalibrationGaps([]ProfileCapacity{fullBaseline}, []ProfileCapacity{baseline, start})
	if len(merged) != 2 || merged[0].Streams != 4 || merged[1].TargetHeight != 720 || merged[1].Streams != 2 {
		t.Fatalf("expected full 360p and quick 720p evidence, got %+v", merged)
	}
}

func TestFailedNativeToneMappingDoesNotDisplaceValidatedOpenCL(t *testing.T) {
	source, _ := detailsFixture()
	video := &source.Streams[0]
	video.Width, video.Height, video.HDRStaticMetadata = 3840, 2160, true
	opencl := ProfileCapacity{SourceClass: SourceHEVCPQ, Encoder: EncoderIntelVAAPI, HardwareDecode: true,
		ToneMapper: "opencl", SourceFPS: 30, SourceWidth: 3840, SourceHeight: 2160,
		TargetHeight: 720, Height: 720, FPS: 30, Verified: true, Threads: 2, Streams: 1, SingleSpeed: 3}
	failed := opencl
	failed.ToneMapper, failed.Verified, failed.Streams, failed.SingleSpeed = "gpu", false, 0, 0
	fullOpenCL := opencl
	fullOpenCL.TargetHeight, fullOpenCL.Height, fullOpenCL.SingleSpeed = 1080, 1080, 1.7
	c := &Capacity{profiles: fillCalibrationGaps([]ProfileCapacity{failed, fullOpenCL}, []ProfileCapacity{opencl})}
	selected, found := c.PreferredPipeline(source, EncoderIntelVAAPI, 1080)
	if !found || selected.ToneMapper != "opencl" || selected.Height != 1080 {
		t.Fatalf("failed native path displaced working OpenCL: %+v found=%t", selected, found)
	}
	c.profiles = fillCalibrationGaps([]ProfileCapacity{failed}, []ProfileCapacity{opencl})
	selected, found = c.PreferredPipeline(source, EncoderIntelVAAPI, 1080)
	if !found || selected.ToneMapper != "opencl" || selected.Height != 720 {
		t.Fatalf("partial full pass discarded the working quick path: %+v found=%t", selected, found)
	}
}

func TestFilmRateH264ClipRaisesOnlyLowFrameRateCeilings(t *testing.T) {
	sixty := ProfileCapacity{SourceClass: SourceH264HD, SourceFPS: 60, SourceWidth: 1920, SourceHeight: 1080,
		TargetHeight: 1080, Height: 1080, FPS: 60, Threads: 2, Verified: true, SingleSpeed: 1.1, CPUCores: 2}
	sixtyHD := sixty
	sixtyHD.TargetHeight, sixtyHD.Height, sixtyHD.FPS, sixtyHD.SingleSpeed, sixtyHD.Streams, sixtyHD.CPUCores = 720, 720, 30, 2.6, 4, 1
	film := sixty
	film.SourceFPS, film.FPS, film.SingleSpeed, film.Streams, film.CPUCores = 30, 30, 2, 2, 1
	c := &Capacity{}
	c.publishProfiles([]ProfileCapacity{sixty, sixtyHD, film})
	for _, tc := range []struct {
		fps    float64
		height int
	}{{24, 1080}, {30, 1080}, {60, 720}} {
		source := sourceInfo()
		source.Streams[0].FrameRate = tc.fps
		got, found := c.PreferredPipeline(source, "", 1080)
		if !found || got.Height != tc.height {
			t.Fatalf("%gfps source ceiling %+v, want %dp", tc.fps, got, tc.height)
		}
	}
	// The status summary has no source frame rate and must not show the 30 fps
	// clip's 1080p30 result as a sustained 60 fps-source ceiling.
	if len(c.Status().Samples) == 0 {
		t.Fatal("no summary samples")
	}
	for _, sample := range c.Status().Samples {
		if sample.Height == 1080 && sample.FPS == 30 {
			t.Fatalf("30 fps clip leaked into the summary: %+v", c.Status().Samples)
		}
	}
	if representativeComparison(SourceH264HD, 30, 1080) || !representativeComparison(SourceH264HD, 60, 1080) {
		t.Fatal("alternate backends should compare only the 60 fps H.264 clip")
	}
}

func TestFourKSDRHEVCUsesItsOwnClipAndHDKeepsTheCloserOne(t *testing.T) {
	hd := ProfileCapacity{SourceClass: SourceHEVCSDR, SourceFPS: 30, SourceWidth: 1920, SourceHeight: 1080,
		TargetHeight: 720, Height: 720, FPS: 30, Threads: 2, Verified: true, Streams: 4, SingleSpeed: 4, CPUCores: 1}
	uhd := hd
	uhd.SourceWidth, uhd.SourceHeight, uhd.Threads, uhd.Streams, uhd.SingleSpeed, uhd.CPUCores = 3840, 2160, 3, 2, 2, 2
	// Both clips share a class and frame rate, so their saved results must
	// not replace each other.
	if saved, _ := recordCalibrationResult([]ProfileCapacity{hd}, uhd, time.Now()); len(saved) != 2 {
		t.Fatalf("4K result replaced the 1080p result: %+v", saved)
	}
	c := &Capacity{calibrated: true, profiles: []ProfileCapacity{uhd, hd}, memory: func() uint64 { return 64 << 30 }}
	c.publishProfiles(c.profiles)
	source := func(width, height int) library.ProbeResult {
		s := sourceInfo()
		s.Streams[0].Codec, s.Streams[0].PixelFormat, s.Streams[0].FrameRate = "hevc", "yuv420p10le", 23.976
		s.Streams[0].Width, s.Streams[0].Height = width, height
		return s
	}
	job := func(s library.ProbeResult) Job {
		threads := c.ProfileThreads(s, "", false, 1)
		return Job{Source: s, Plan: Plan{Mode: "transcode", Height: 720, FPS: 24}, Threads: threads}
	}
	// Without its own clip a 4K SDR conversion is unmatched and fills the server.
	uhdJob := job(source(3840, 2144))
	if uhdJob.Threads != 3 {
		t.Fatalf("4K SDR threads %d, want the 4K clip's 3", uhdJob.Threads)
	}
	if _, err := c.calibratedAdmission([]Job{uhdJob}, uhdJob); err != nil {
		t.Fatalf("two 4K SDR conversions refused: %v", err)
	}
	// 1080p sources keep the cheaper 1080p clip, which allows four.
	hdJob := job(source(1920, 1080))
	if hdJob.Threads != 2 {
		t.Fatalf("1080p threads %d, want the 1080p clip's 2", hdJob.Threads)
	}
	if _, err := c.calibratedAdmission([]Job{hdJob, hdJob, hdJob}, hdJob); err != nil {
		t.Fatalf("four 1080p SDR HEVC conversions refused: %v", err)
	}
	if len(c.Status().Samples) == 0 {
		t.Fatal("no summary samples")
	}
	for _, sample := range c.Status().Samples {
		if sample.Speed != hd.SingleSpeed {
			t.Fatalf("4K clip leaked into the summary: %+v", c.Status().Samples)
		}
	}
}
