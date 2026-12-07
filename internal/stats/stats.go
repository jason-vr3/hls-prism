package stats

import (
	"sync"
	"sync/atomic"
	"time"
)

const viewerWindow = 5 * time.Minute

type viewerKey struct {
	scope string // channel outID or token user
	ip    string
}

type ChannelStat struct {
	Viewers   int    `json:"viewers"`
	BytesOut  int64  `json:"bytes_out"`
	Requests  int64  `json:"requests"`
	LastSeen  string `json:"last_seen,omitempty"`
}

type TokenStat struct {
	Viewers     int    `json:"viewers"`
	ActiveConns int64  `json:"active_conns"`
	BytesOut    int64  `json:"bytes_out"`
	Requests    int64  `json:"requests"`
	LastSeen    string `json:"last_seen,omitempty"`
}

type Snapshot struct {
	StartedAt     string                 `json:"started_at"`
	UptimeSeconds int64                  `json:"uptime_seconds"`
	TotalBytesIn  int64                  `json:"total_bytes_in"`
	TotalBytesOut int64                  `json:"total_bytes_out"`
	Channels      map[string]ChannelStat `json:"channels"`
	Tokens        map[string]TokenStat   `json:"tokens"`
}

type Tracker struct {
	startedAt time.Time
	bytesIn   atomic.Int64
	bytesOut  atomic.Int64

	mu            sync.Mutex
	chBytesOut    map[string]int64
	chReqs        map[string]int64
	chLastSeen    map[string]time.Time
	chViewers     map[viewerKey]time.Time
	tokBytesOut   map[string]int64
	tokReqs       map[string]int64
	tokLastSeen   map[string]time.Time
	tokViewers    map[viewerKey]time.Time
	tokActiveConn map[string]int64
}

func New() *Tracker {
	return &Tracker{
		startedAt:     time.Now(),
		chBytesOut:    make(map[string]int64),
		chReqs:        make(map[string]int64),
		chLastSeen:    make(map[string]time.Time),
		chViewers:     make(map[viewerKey]time.Time),
		tokBytesOut:   make(map[string]int64),
		tokReqs:       make(map[string]int64),
		tokLastSeen:   make(map[string]time.Time),
		tokViewers:    make(map[viewerKey]time.Time),
		tokActiveConn: make(map[string]int64),
	}
}

func (t *Tracker) AddBytesIn(n int64) {
	if n > 0 {
		t.bytesIn.Add(n)
	}
}

// AcquireConn increments active connections for a token user, returning false if limit exceeded.
func (t *Tracker) AcquireConn(user string, limit int) bool {
	if limit <= 0 {
		return true
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.tokActiveConn[user] >= int64(limit) {
		return false
	}
	t.tokActiveConn[user]++
	return true
}

func (t *Tracker) ReleaseConn(user string, limit int) {
	if limit <= 0 {
		return
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.tokActiveConn[user] > 0 {
		t.tokActiveConn[user]--
	}
}

func (t *Tracker) RecordDelivery(user, outID, clientIP string, bytesOut int64) {
	now := time.Now()
	if bytesOut > 0 {
		t.bytesOut.Add(bytesOut)
	}
	t.mu.Lock()
	defer t.mu.Unlock()

	if outID != "" {
		t.chBytesOut[outID] += bytesOut
		t.chReqs[outID]++
		t.chLastSeen[outID] = now
		if clientIP != "" {
			t.chViewers[viewerKey{scope: outID, ip: clientIP}] = now
		}
	}
	if user != "" {
		t.tokBytesOut[user] += bytesOut
		t.tokReqs[user]++
		t.tokLastSeen[user] = now
		if clientIP != "" {
			t.tokViewers[viewerKey{scope: user, ip: clientIP}] = now
		}
	}
}

func (t *Tracker) Snapshot() Snapshot {
	now := time.Now()
	cutoff := now.Add(-viewerWindow)

	t.mu.Lock()
	defer t.mu.Unlock()

	chViewerCount := make(map[string]int)
	for k, ts := range t.chViewers {
		if ts.Before(cutoff) {
			delete(t.chViewers, k)
		} else {
			chViewerCount[k.scope]++
		}
	}
	tokViewerCount := make(map[string]int)
	for k, ts := range t.tokViewers {
		if ts.Before(cutoff) {
			delete(t.tokViewers, k)
		} else {
			tokViewerCount[k.scope]++
		}
	}

	channels := make(map[string]ChannelStat, len(t.chReqs))
	for id, reqs := range t.chReqs {
		cs := ChannelStat{
			Viewers:  chViewerCount[id],
			BytesOut: t.chBytesOut[id],
			Requests: reqs,
		}
		if ts, ok := t.chLastSeen[id]; ok {
			cs.LastSeen = ts.Format(time.RFC3339)
		}
		channels[id] = cs
	}

	tokens := make(map[string]TokenStat, len(t.tokReqs))
	for u, reqs := range t.tokReqs {
		ts := TokenStat{
			Viewers:     tokViewerCount[u],
			ActiveConns: t.tokActiveConn[u],
			BytesOut:    t.tokBytesOut[u],
			Requests:    reqs,
		}
		if last, ok := t.tokLastSeen[u]; ok {
			ts.LastSeen = last.Format(time.RFC3339)
		}
		tokens[u] = ts
	}

	return Snapshot{
		StartedAt:     t.startedAt.Format(time.RFC3339),
		UptimeSeconds: int64(now.Sub(t.startedAt).Seconds()),
		TotalBytesIn:  t.bytesIn.Load(),
		TotalBytesOut: t.bytesOut.Load(),
		Channels:      channels,
		Tokens:        tokens,
	}
}
