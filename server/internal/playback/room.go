package playback

import (
	"errors"
	"path/filepath"
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/logging"
)

// ErrMakingRoom means other viewers were asked to lower their quality so this
// one fits. The caller keeps a reservation and should retry shortly.
var ErrMakingRoom = errors.New("playback: lowering other streams to make room; retry shortly")

// RoomTimeout bounds how long a reservation waits for lowered viewers to
// switch. Ceilings that were not followed are then withdrawn.
var RoomTimeout = 30 * time.Second

// RaiseCooldown spaces automatic raises after a quality limit changes, so
// replacements and stopping conversions settle before capacity is replanned.
var RaiseCooldown = 15 * time.Second

// roomReservation holds capacity for a viewer while others lower their quality.
type roomReservation struct {
	job     Job
	height  int
	expires time.Time
	// lowered maps each stream given a ceiling to its previous ceiling.
	lowered map[*managed]int
}

// ceilingJob describes job as it would run at a lower quality rung. It is
// used only for capacity estimates; the viewer's next tune makes the real plan.
func ceilingJob(job Job, height int) Job {
	if height <= 0 || height >= PlanQualityHeight(job.Plan) {
		return job
	}
	p := job.Plan
	if p.Height > 0 {
		p.Width = p.Width * height / p.Height / 2 * 2
	}
	p.Height = height
	if height < ladderMinHeight {
		p.LowHeight, p.LowBitrate = 0, 0
	}
	job.Plan = p
	return job
}

// rungJob describes job at another quality rung, higher or lower. It is used
// only for capacity estimates; the viewer's next tune makes the real plan.
func rungJob(job Job, height int) Job {
	current := PlanQualityHeight(job.Plan)
	if height <= 0 || height == current {
		return job
	}
	if height < current {
		return ceilingJob(job, height)
	}
	p := job.Plan
	if p.Height > 0 {
		p.Width = p.Width * height / p.Height / 2 * 2
	}
	p.Height = height
	job.Plan = p
	return job
}

// shareFitsLocked plans fixed jobs plus each planned stream at its rung:
// running streams from their own job, the unnamed candidate from candidate.
func (m *Manager) shareFitsLocked(fixed []Job, byKey map[string]*managed, candidate Job) FitsFunc {
	return func(streams []PlannedStream) bool {
		jobs := append([]Job(nil), fixed...)
		for _, p := range streams {
			job := candidate
			if s := byKey[p.Key]; p.Key != "" && s != nil {
				job = s.Job
			}
			jobs = append(jobs, rungJob(job, p.Height))
		}
		if len(jobs) == 0 {
			return true
		}
		total := 0
		for _, job := range jobs {
			total += jobResourceCost(job)
		}
		if total > m.settings.MaxProcesses {
			return false
		}
		return m.admission == nil || m.admission(jobs[:len(jobs)-1], jobs[len(jobs)-1]) == nil
	}
}

func (m *Manager) liveRoom(owner string) *roomReservation {
	if owner == "" {
		return nil
	}
	if room := m.rooms[owner]; room != nil && m.clock.Now().Before(room.expires) {
		return room
	}
	return nil
}

// reservedJobs are the conversions held for waiting viewers other than owner.
func (m *Manager) reservedJobs(owner string) []Job {
	var jobs []Job
	now := m.clock.Now()
	for key, room := range m.rooms {
		if key != owner && now.Before(room.expires) {
			jobs = append(jobs, room.job)
		}
	}
	return jobs
}

// MakeRoom plans how candidate can join the running conversions by lowering
// the highest ones, never below ShareFloorHeight (see Admit). On success it
// sets each lowered stream's ServerCeiling, reserves the candidate's place
// for RoomTimeout and returns ErrMakingRoom with the candidate's rung. It
// returns ErrBusy when lowering cannot make room. A pending reservation for
// owner returns ErrMakingRoom again without replanning.
func (m *Manager) MakeRoom(candidate Job) (int, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed {
		return 0, ErrClosed
	}
	if room := m.liveRoom(candidate.Owner); room != nil {
		return room.height, ErrMakingRoom
	}
	cost := jobResourceCost(candidate)
	if candidate.Owner == "" || cost == 0 {
		return 0, ErrBusy
	}
	reserved := m.reservedJobs(candidate.Owner)
	if len(m.streams)+len(reserved) >= m.settings.MaxRenditions || m.viewerCount()+len(reserved) >= m.settings.MaxViewers {
		return 0, ErrBusy
	}
	now := m.clock.Now()
	fixed := append([]Job(nil), reserved...)
	byKey := map[string]*managed{}
	var active []PlannedStream
	for _, s := range m.streams {
		if s.cost == 0 || s.Done {
			continue
		}
		// Mid-switch conversions and viewers that ignored an earlier ceiling
		// keep their quality. Shared conversions are lowered as one stream.
		if s.closing || s.replacement != nil || s.replaces != nil || s.ignoresCeiling {
			fixed = append(fixed, ceilingJob(s.Job, s.ServerCeiling))
			continue
		}
		height := PlanQualityHeight(s.Job.Plan)
		if s.ServerCeiling > 0 {
			height = min(height, s.ServerCeiling)
		}
		byKey[s.key] = s
		active = append(active, PlannedStream{Key: s.key, Height: height, Ceiling: s.raiseCeiling(), Since: s.since, Client: s.Job.ClientKind})
	}
	fits := m.shareFitsLocked(fixed, byKey, candidate)
	result := Admit(active, PlannedStream{Height: PlanQualityHeight(candidate.Plan), Ceiling: candidate.RequestedHeight, Since: now}, fits)
	// A candidate that fits on its own at a lower rung reserves that rung too.
	if result.Decision == AdmitRefuse || result.Decision == AdmitFits && result.Candidate >= PlanQualityHeight(candidate.Plan) {
		return 0, ErrBusy
	}
	room := &roomReservation{job: ceilingJob(candidate, result.Candidate), height: result.Candidate, expires: now.Add(RoomTimeout), lowered: map[*managed]int{}}
	for _, lowered := range result.Ceilings {
		s := byKey[lowered.Key]
		room.lowered[s] = s.ServerCeiling
		logging.Info("capacity shared: asking the viewer of %s to lower %dp to %dp so another viewer fits",
			filepath.Base(s.Job.Path), PlanQualityHeight(s.Job.Plan), lowered.Height)
		s.ServerCeiling = lowered.Height
		s.moving = len(s.leases) > 1
	}
	m.rooms[candidate.Owner] = room
	m.raiseAfter = now.Add(RaiseCooldown)
	return room.height, ErrMakingRoom
}

// RoomHeight is the rung reserved for owner, or 0 without a reservation.
func (m *Manager) RoomHeight(owner string) int {
	m.mu.Lock()
	defer m.mu.Unlock()
	if room := m.liveRoom(owner); room != nil {
		return room.height
	}
	return 0
}

// CancelRoom withdraws owner's reservation, for example after it joined a
// running conversion instead. Ceilings set for it are restored.
func (m *Manager) CancelRoom(owner string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if room := m.rooms[owner]; room != nil {
		m.restoreRoomLocked(room, false)
		delete(m.rooms, owner)
	}
}

func (m *Manager) expireRoomsLocked(now time.Time) {
	for owner, room := range m.rooms {
		if now.Before(room.expires) {
			continue
		}
		logging.Warn("capacity shared: lowered viewers did not switch within %s; withdrawing their quality limits", RoomTimeout)
		m.restoreRoomLocked(room, true)
		delete(m.rooms, owner)
	}
}

// restoreRoomLocked reverts the ceilings of streams that still run at their
// old quality. With unresponsive set, those viewers are excluded from later
// plans so an older client cannot cause repeated reservations.
func (m *Manager) restoreRoomLocked(room *roomReservation, unresponsive bool) {
	for s, previous := range room.lowered {
		if m.streams[s.key] != s || s.closing || s.replacement != nil {
			continue
		}
		s.ServerCeiling = previous
		s.moving = false
		s.ignoresCeiling = s.ignoresCeiling || unresponsive
	}
}

// redistributeLocked raises streams that were lowered for other viewers once
// capacity is free again (see Redistribute). A raised stream's ceiling is
// cleared when it reaches its viewer's requested quality. Nothing is raised
// while a viewer waits for room or during RaiseCooldown after a change.
// raiseCeiling is the highest rung a capacity raise may give this job.
func (j Job) raiseCeiling() int {
	if j.AttainableHeight > 0 && (j.RequestedHeight == 0 || j.AttainableHeight < j.RequestedHeight) {
		return j.AttainableHeight
	}
	return j.RequestedHeight
}

func (m *Manager) redistributeLocked(now time.Time) {
	if len(m.rooms) > 0 || now.Before(m.raiseAfter) {
		return
	}
	var fixed []Job
	byKey := map[string]*managed{}
	var active []PlannedStream
	for _, s := range m.streams {
		if s.cost == 0 || s.Done {
			continue
		}
		height := PlanQualityHeight(s.Job.Plan)
		if s.ServerCeiling > 0 {
			height = min(height, s.ServerCeiling)
		}
		// Only a lowered viewer that can follow a new ceiling is raised.
		if s.ServerCeiling == 0 || s.raiseCeiling() <= height || s.closing ||
			s.replacement != nil || s.replaces != nil || s.ignoresCeiling {
			fixed = append(fixed, ceilingJob(s.Job, s.ServerCeiling))
			continue
		}
		byKey[s.key] = s
		active = append(active, PlannedStream{Key: s.key, Height: height, Ceiling: s.raiseCeiling(), Since: s.since, Client: s.Job.ClientKind})
	}
	if len(active) == 0 {
		return
	}
	for _, raised := range Redistribute(active, m.shareFitsLocked(fixed, byKey, Job{})) {
		s := byKey[raised.Key]
		ceiling := raised.Height
		// The ceiling is lifted only once nothing but the job's own limit
		// binds; a joined viewer's lower limit stays as the ceiling.
		if limit := s.raiseCeiling(); ceiling >= limit && limit == s.Job.raiseCeiling() {
			ceiling = 0
		}
		// A viewer that has not yet followed an earlier raise keeps it, unrepeated.
		if ceiling == s.ServerCeiling {
			continue
		}
		logging.Info("capacity shared: capacity is free again; raising the viewer of %s from %dp to %dp",
			filepath.Base(s.Job.Path), min(PlanQualityHeight(s.Job.Plan), s.ServerCeiling), raised.Height)
		s.ServerCeiling = ceiling
		s.moving = len(s.leases) > 1
		m.raiseAfter = now.Add(RaiseCooldown)
	}
}
