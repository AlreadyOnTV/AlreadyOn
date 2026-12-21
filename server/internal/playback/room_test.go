package playback

import (
	"context"
	"errors"
	"testing"
	"time"
)

// newRoomManager admits conversions while the sum of their rungs stays within
// budget, a stand-in for the calibrated capacity model.
func newRoomManager(t *testing.T, budget int) (*Manager, *testClock) {
	t.Helper()
	clock := &testClock{now: time.Now()}
	settings := DefaultSettings()
	settings.MaxProcesses, settings.LeaseSeconds = 4, 120
	m, err := NewManager(t.TempDir(), clock, workerFunc(func(ctx context.Context, _ Job) error {
		<-ctx.Done()
		return ctx.Err()
	}), settings)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = m.Close() })
	m.SetAdmissionPolicy(func(active []Job, candidate Job) error {
		total := PlanQualityHeight(candidate.Plan)
		for _, job := range active {
			total += PlanQualityHeight(job.Plan)
		}
		if total > budget {
			return ErrBusy
		}
		return nil
	})
	return m, clock
}

func roomJob(owner string, height, requested int) Job {
	return Job{Path: "/media/a.mkv", Owner: owner, RequestedHeight: requested, Plan: sharedPlan(height*16/9/2*2, height, 4000000)}
}

func waitStopped(t *testing.T, m *Manager, processes int) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for {
		if active, _, _ := m.Counts(); active <= processes {
			return
		}
		if time.Now().After(deadline) {
			t.Fatal("conversion did not stop")
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestMakeRoomLowersAndHoldsCapacityUntilTheViewerSwitches(t *testing.T) {
	m, _ := newRoomManager(t, 2400)
	if _, err := m.Acquire(t.Context(), "tv", "tv-1", roomJob("tv/1", 2160, 2160)); err != nil {
		t.Fatal(err)
	}
	phone := roomJob("phone/1", 1080, 1080)
	if _, err := m.Acquire(t.Context(), "phone", "phone-1", phone); !errors.Is(err, ErrBusy) {
		t.Fatalf("phone admitted beside 4K: %v", err)
	}
	if height, err := m.MakeRoom(phone); !errors.Is(err, ErrMakingRoom) || height != 1080 {
		t.Fatalf("make room = %d, %v", height, err)
	}
	if tv, _ := m.Inspect("tv", "tv-1"); tv.ServerCeiling != 1080 {
		t.Fatalf("tv ceiling = %d", tv.ServerCeiling)
	}
	if m.RoomHeight("phone/1") != 1080 {
		t.Fatal("phone has no reservation")
	}
	// Until the TV switches, the waiting phone is not admitted and its
	// reserved place is not given to a third viewer.
	if _, err := m.Acquire(t.Context(), "phone", "phone-2", phone); !errors.Is(err, ErrBusy) {
		t.Fatalf("phone admitted before the TV lowered: %v", err)
	}
	if _, err := m.MakeRoom(phone); !errors.Is(err, ErrMakingRoom) {
		t.Fatalf("retry replanned: %v", err)
	}
	if _, err := m.Acquire(t.Context(), "web", "web-1", roomJob("web/2", 480, 1080)); !errors.Is(err, ErrBusy) {
		t.Fatalf("third viewer took the reserved place: %v", err)
	}
	// The TV follows its ceiling with a quality replacement, which keeps it.
	lowered, err := m.AcquireReplacement(t.Context(), "tv-1080", "tv-2", "tv", "tv-1", roomJob("tv/1", 1080, 2160))
	if err != nil {
		t.Fatalf("lowered replacement refused: %v", err)
	}
	if lowered.ServerCeiling != 1080 {
		t.Fatalf("replacement ceiling = %d", lowered.ServerCeiling)
	}
	m.Release("tv", "tv-1")
	waitStopped(t, m, 1)
	admitted, err := m.Acquire(t.Context(), "phone", "phone-3", phone)
	if err != nil {
		t.Fatalf("phone refused after the TV lowered: %v", err)
	}
	if admitted.ServerCeiling != 0 || m.RoomHeight("phone/1") != 0 {
		t.Fatalf("phone ceiling = %d, reservation = %d", admitted.ServerCeiling, m.RoomHeight("phone/1"))
	}
}

func TestMakeRoomWithdrawsUnfollowedCeilingsAndRefusesAtTheFloor(t *testing.T) {
	m, clock := newRoomManager(t, 1600)
	if _, err := m.Acquire(t.Context(), "tv", "tv-1", roomJob("tv/1", 1080, 1080)); err != nil {
		t.Fatal(err)
	}
	phone := roomJob("phone/1", 1080, 1080)
	if height, err := m.MakeRoom(phone); !errors.Is(err, ErrMakingRoom) || height != 720 {
		t.Fatalf("make room = %d, %v", height, err)
	}
	clock.advance(RoomTimeout + time.Second)
	m.Sweep()
	if tv, _ := m.Inspect("tv", "tv-1"); tv.ServerCeiling != 0 {
		t.Fatalf("expired ceiling kept: %d", tv.ServerCeiling)
	}
	// A viewer that ignored a ceiling is not asked again; the newcomer can
	// still reserve a lower rung that fits beside it.
	if height, err := m.MakeRoom(phone); !errors.Is(err, ErrMakingRoom) || height != 480 {
		t.Fatalf("make room beside an unresponsive viewer = %d, %v", height, err)
	}
	if tv, _ := m.Inspect("tv", "tv-1"); tv.ServerCeiling != 0 {
		t.Fatalf("unresponsive viewer lowered again: %d", tv.ServerCeiling)
	}

	m2, _ := newRoomManager(t, 900)
	if _, err := m2.Acquire(t.Context(), "tv", "tv-1", roomJob("tv/1", 720, 720)); err != nil {
		t.Fatal(err)
	}
	// 480 + 480 still exceeds the budget: refuse without lowering anyone.
	if _, err := m2.MakeRoom(roomJob("phone/1", 720, 720)); !errors.Is(err, ErrBusy) {
		t.Fatalf("admitted below the floor: %v", err)
	}
	if tv, _ := m2.Inspect("tv", "tv-1"); tv.ServerCeiling != 0 || m2.RoomHeight("phone/1") != 0 {
		t.Fatalf("refusal changed state: ceiling %d", tv.ServerCeiling)
	}
}

func TestLoweredViewerIsRaisedWhenCapacityFreesUp(t *testing.T) {
	m, clock := newRoomManager(t, 2400)
	if _, err := m.Acquire(t.Context(), "tv", "tv-1", roomJob("tv/1", 2160, 2160)); err != nil {
		t.Fatal(err)
	}
	phone := roomJob("phone/1", 1080, 1080)
	if _, err := m.MakeRoom(phone); !errors.Is(err, ErrMakingRoom) {
		t.Fatalf("make room: %v", err)
	}
	if _, err := m.AcquireReplacement(t.Context(), "tv-1080", "tv-2", "tv", "tv-1", roomJob("tv/1", 1080, 2160)); err != nil {
		t.Fatal(err)
	}
	m.Release("tv", "tv-1")
	waitStopped(t, m, 1)
	if _, err := m.Acquire(t.Context(), "phone", "phone-1", phone); err != nil {
		t.Fatal(err)
	}
	// While the phone watches there is no spare capacity to give back.
	clock.advance(RaiseCooldown + time.Second)
	m.Sweep()
	if tv, _ := m.Inspect("tv-1080", "tv-2"); tv.ServerCeiling != 1080 {
		t.Fatalf("raised while the phone still watches: %d", tv.ServerCeiling)
	}
	if _, err := m.MakeRoom(roomJob("web/1", 1080, 1080)); !errors.Is(err, ErrMakingRoom) {
		t.Fatalf("third viewer make room: %v", err)
	}
	m.Release("phone", "phone-1")
	waitStopped(t, m, 1)
	// A viewer waiting for room is not undone by a raise.
	m.Sweep()
	if tv, _ := m.Inspect("tv-1080", "tv-2"); tv.ServerCeiling > 1080 || tv.ServerCeiling == 0 {
		t.Fatalf("raised while a viewer waits for room: %d", tv.ServerCeiling)
	}
	m.CancelRoom("web/1")
	m.Sweep()
	if tv, _ := m.Inspect("tv-1080", "tv-2"); tv.ServerCeiling == 0 {
		t.Fatal("raised before the cooldown")
	}
	clock.advance(RaiseCooldown + time.Second)
	m.Sweep()
	tv, _ := m.Inspect("tv-1080", "tv-2")
	if tv.ServerCeiling != 0 {
		t.Fatalf("ceiling after the phone left = %d", tv.ServerCeiling)
	}
}

func TestUnfollowedRaiseIsNotRepeated(t *testing.T) {
	m, clock := newRoomManager(t, 1200)
	if _, err := m.Acquire(t.Context(), "web", "web-1", roomJob("web/1", 480, 480)); err != nil {
		t.Fatal(err)
	}
	// A manual 4K viewer joined a 360p rendition while the server was full.
	if _, err := m.Acquire(t.Context(), "tv", "tv-1", roomJob("tv/1", 360, 2160)); err != nil {
		t.Fatal(err)
	}
	m.mu.Lock()
	m.streams["tv"].ServerCeiling = 360
	m.mu.Unlock()
	clock.advance(RaiseCooldown + time.Second)
	m.Sweep()
	if tv, _ := m.Inspect("tv", "tv-1"); tv.ServerCeiling != 720 {
		t.Fatalf("raised ceiling = %d", tv.ServerCeiling)
	}
	m.mu.Lock()
	raised := m.raiseAfter
	m.mu.Unlock()
	// The viewer has not re-tuned yet; the same raise is neither repeated nor re-armed.
	clock.advance(RaiseCooldown + time.Second)
	m.Sweep()
	m.mu.Lock()
	again := m.raiseAfter
	m.mu.Unlock()
	if tv, _ := m.Inspect("tv", "tv-1"); tv.ServerCeiling != 720 || !again.Equal(raised) {
		t.Fatalf("ceiling %d, raise re-armed %v -> %v", tv.ServerCeiling, raised, again)
	}
}

func TestRaiseStopsAtTheAttainableHeight(t *testing.T) {
	m, clock := newRoomManager(t, 1500)
	// A manual 4K viewer of a source the server can only deliver at 1080p,
	// lowered to 720p for another viewer that has since left.
	tv := roomJob("tv/1", 720, 2160)
	tv.AttainableHeight = 1080
	if _, err := m.Acquire(t.Context(), "tv", "tv-1", tv); err != nil {
		t.Fatal(err)
	}
	m.mu.Lock()
	m.streams["tv"].ServerCeiling = 720
	m.mu.Unlock()
	clock.advance(RaiseCooldown + time.Second)
	m.Sweep()
	if got, _ := m.Inspect("tv", "tv-1"); got.ServerCeiling != 0 {
		t.Fatalf("ceiling = %d, want lifted at the 1080p the program reaches", got.ServerCeiling)
	}
	// A quality replacement of the same program keeps the learned limit.
	next := roomJob("tv/1", 1080, 2160)
	if _, err := m.AcquireReplacement(t.Context(), "tv-1080", "tv-2", "tv", "tv-1", next); err != nil {
		t.Fatal(err)
	}
	if got, _ := m.Inspect("tv-1080", "tv-2"); got.Job.AttainableHeight != 1080 {
		t.Fatalf("replacement attainable = %d", got.Job.AttainableHeight)
	}
	m.LimitAttainable("tv-1080", "tv-2", 720)
	if got, _ := m.Inspect("tv-1080", "tv-2"); got.Job.AttainableHeight != 720 {
		t.Fatalf("limited attainable = %d", got.Job.AttainableHeight)
	}
}

func TestSharedConversionIsLoweredAndRaisedTogether(t *testing.T) {
	m, clock := newRoomManager(t, 1500)
	if _, err := m.Acquire(t.Context(), "tv", "tv-1", roomJob("tv/1", 1080, 2160)); err != nil {
		t.Fatal(err)
	}
	if _, err := m.Join("tv", "phone-1", 1080); err != nil {
		t.Fatal(err)
	}
	if _, err := m.MakeRoom(roomJob("web/1", 1080, 1080)); !errors.Is(err, ErrMakingRoom) {
		t.Fatalf("shared conversion not lowered: %v", err)
	}
	tv, _ := m.Inspect("tv", "tv-1")
	if tv.ServerCeiling == 0 || tv.ServerCeiling >= 1080 || !m.MovesTogether("tv") {
		t.Fatalf("ceiling = %d, moving = %t", tv.ServerCeiling, m.MovesTogether("tv"))
	}
	// The first viewer to follow takes the shared conversion's capacity; the
	// other joins its replacement.
	lowered := roomJob("tv/1", tv.ServerCeiling, 2160)
	if _, err := m.AcquireReplacement(t.Context(), "tv-low", "tv-2", "tv", "tv-1", lowered); err != nil {
		t.Fatalf("shared replacement refused: %v", err)
	}
	if _, err := m.Join("tv-low", "phone-2", 1080); err != nil {
		t.Fatal(err)
	}
	m.Release("tv", "tv-1")
	m.Release("tv", "phone-1")
	waitStopped(t, m, 1)
	if _, err := m.Acquire(t.Context(), "web", "web-1", roomJob("web/1", 1500-tv.ServerCeiling, 1080)); err != nil {
		t.Fatalf("newcomer refused after the shared viewers lowered: %v", err)
	}
	m.Release("web", "web-1")
	waitStopped(t, m, 1)
	// The raise stops at the phone's 1080p limit instead of the TV's 4K.
	clock.advance(RaiseCooldown + time.Second)
	m.Sweep()
	if got, _ := m.Inspect("tv-low", "tv-2"); got.ServerCeiling != 1080 {
		t.Fatalf("raised ceiling = %d, want the joined phone's 1080p", got.ServerCeiling)
	}
}
