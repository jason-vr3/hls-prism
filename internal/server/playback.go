package server

import (
	"errors"
	"fmt"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/jason-vr3/hls-prism/internal/cache"
)

func PlaybackMode(name string) (string, time.Duration) {
	switch name {
	case "low":
		return "low", 3 * time.Second
	case "smooth", "stable":
		return "stable", 16 * time.Second
	case "ultra":
		return "ultra", 24 * time.Second
	default:
		return "balanced", 8 * time.Second
	}
}

type upstreamStatus int

func (e upstreamStatus) Error() string { return fmt.Sprintf("HTTP %d", int(e)) }

type part struct {
	raw, key, init string
	length         time.Duration
	end            int
}
type window struct {
	first  int64
	parts  []part
	target time.Duration
}

// Only trim complete segments from the tail. Keep the original sequence,
// discontinuities, encryption and initialization tags for the visible prefix.
func parseWindow(body string, base *url.URL) (window, bool) {
	var w window
	if len(body) > 256<<10 || !strings.Contains(body, "#EXT-X-MEDIA-SEQUENCE:") {
		return w, false
	}
	for _, tag := range []string{"ENDLIST", "PLAYLIST-TYPE", "BYTERANGE", "PART", "PRELOAD-HINT", "SKIP", "SERVER-CONTROL", "START:", "I-FRAMES-ONLY", "RENDITION-REPORT", "GAP", "STREAM-INF", "DEFINE:"} {
		if strings.Contains(body, "#EXT-X-"+tag) {
			return w, false
		}
	}
	var key, init string
	var d time.Duration
	pos := 0
	size := 0
	seq := false
	for _, line := range strings.Split(body, "\n") {
		pos += len(line) + 1
		l := strings.TrimSpace(line)
		tag, val, _ := strings.Cut(l, ":")
		switch tag {
		case "#EXT-X-MEDIA-SEQUENCE":
			n, err := strconv.ParseInt(val, 10, 63)
			if err != nil || n < 0 || seq {
				return w, false
			}
			w.first = n
			seq = true
		case "#EXT-X-TARGETDURATION":
			n, err := strconv.Atoi(val)
			if err != nil || n < 1 || n > 60 {
				return w, false
			}
			w.target = time.Duration(n) * time.Second
		case "#EXT-X-KEY", "#EXT-X-MAP":
			if tag == "#EXT-X-KEY" && val == "METHOD=NONE" {
				key = ""
				continue
			}
			if strings.Contains(val, "BYTERANGE=") || strings.Contains(val, "KEYFORMAT=") && !strings.Contains(val, "KEYFORMAT=\"identity\"") {
				return w, false
			}
			_, tail, found := strings.Cut(val, "URI=\"")
			ref, _, closed := strings.Cut(tail, "\"")
			if !found || !closed || ref == "" {
				return w, false
			}
			u, err := base.Parse(ref)
			if err != nil || u.Host == "" || (u.Scheme != "http" && u.Scheme != "https") {
				return w, false
			}
			if tag == "#EXT-X-KEY" {
				key = u.String()
				size += len(key)
			} else {
				init = u.String()
				size += len(init)
			}
			if size > 256<<10 {
				return w, false
			}
		case "#EXTINF":
			v, _, _ := strings.Cut(val, ",")
			n, err := strconv.ParseFloat(v, 64)
			if err != nil || !(n > 0 && n <= 61) || d != 0 {
				return w, false
			}
			d = time.Duration(n * float64(time.Second))
		default:
			if l == "" || strings.HasPrefix(l, "#") {
				continue
			}
			u, err := base.Parse(l)
			if err != nil || u.Host == "" || (u.Scheme != "http" && u.Scheme != "https") || d == 0 || len(w.parts) >= 256 {
				return w, false
			}
			raw := u.String()
			size += len(raw)
			if size > 256<<10 {
				return w, false
			}
			w.parts = append(w.parts, part{raw, key, init, d, min(pos, len(body))})
			d = 0
		}
	}
	return w, seq && w.target > 0 && len(w.parts) > 0 && d == 0
}

type liveStream struct {
	queue                  []string
	filling                int
	scheduled              map[string]time.Time
	id                     string
	seen, advanced, expiry time.Time
	w                      window
	published              int64
	pending                []part
	failed                 bool
	latency                int64
}

type playback struct {
	sync.Mutex
	streams     map[string]*liveStream
	stop        chan struct{}
	polls       chan struct{}
	delay, idle time.Duration
	recovered   int64
}

func (s *Server) Close() {
	s.live.Lock()
	select {
	case <-s.live.stop:
	default:
		close(s.live.stop)
	}
	s.live.Unlock()
	s.client.CloseIdleConnections()
}

// Never move the advertised live edge backwards when a stalled source resumes.
func (t *liveStream) visible(now time.Time, delay time.Duration) int {
	w := t.w
	n := len(w.parts)
	var total, held time.Duration
	for _, p := range w.parts {
		total += p.length
	}
	for n > 3 && held < delay {
		d := w.parts[n-1].length
		if total-held-d < 3*w.target || held+d-delay > delay-held {
			break
		}
		held += d
		n--
	}
	elapsed := now.Sub(t.advanced)
	for n < len(w.parts) && elapsed >= w.parts[n].length {
		elapsed -= w.parts[n].length
		n++
	}
	if t.published > w.first {
		n = max(n, int(min(int64(len(w.parts)), t.published-w.first)))
	}
	t.published = w.first + int64(n)
	t.pending = w.parts[n:]
	return n
}

// Only a real downstream request may create or prolong a worker.
func (s *Server) track(raw, id string, item *cache.Item, body string, base *url.URL, viewer bool) (string, bool) {
	w, ok := parseWindow(body, base)
	if !ok {
		return body, false
	}
	l := &s.live
	l.Lock()
	defer l.Unlock()
	now := time.Now()
	t := l.streams[raw]
	if t == nil {
		if !viewer || len(l.streams) >= 32 || !now.Before(item.ExpiresAt) {
			return body, false
		}
		t = &liveStream{id: id}
		l.streams[raw] = t
		go s.poll(raw, t)
	}
	if viewer {
		t.seen = now
	}
	if item.ExpiresAt.Before(t.expiry) {
		return body, true
	}
	edge := w.first + int64(len(w.parts))
	previous := t.w.first + int64(len(t.w.parts))
	stale := !now.Before(item.ExpiresAt)
	if edge != previous || t.advanced.IsZero() {
		if edge < previous {
			t.published = 0
		}
		if t.failed && !stale {
			l.recovered++
			t.failed = false
		}
		t.advanced = now
	}
	if stale || now.Sub(t.advanced) > 2*w.target {
		t.failed = true
	}
	t.w = w
	t.expiry = item.ExpiresAt
	n := t.visible(now, l.delay)
	// Fill the next playable pieces first, bounded globally by the prefetch pool.
	// Avoid repeatedly downloading evicted or unavailable segments on small routers.
	t.queue = nil
	scheduled := make(map[string]time.Time)
	// Long segments in a three-entry live window have no hidden tail.
	// Players may start at any of the three positions. Never trim this window.
	first := n - 1
	if len(w.parts) <= 3 && w.target >= 6*time.Second {
		first = 0
	}
	for i := first; i < len(w.parts); i++ {
		p := w.parts[i]
		for _, key := range []string{p.key, p.init, p.raw} {
			if key == "" {
				continue
			}
			if _, ok := scheduled[key]; ok {
				continue
			}
			last := t.scheduled[key]
			if now.Sub(last) >= 12*time.Second && !s.cache.Fresh(key) {
				t.queue = append(t.queue, key)
			}
			scheduled[key] = last
		}
	}
	t.scheduled = scheduled
	for t.filling < min(2, len(t.queue)) {
		t.filling++
		go s.fill(raw, t)
	}
	if n < len(w.parts) {
		body = body[:w.parts[n-1].end]
	}
	return body, true
}

// Each active stream can wait for at most two slots. Pick work only after
// acquiring a slot, so a slow network never leaves a backlog of old windows.
func (s *Server) fill(raw string, t *liveStream) {
	l := &s.live
	for {
		select {
		case <-l.stop:
			return
		case s.prefetch <- struct{}{}:
		}
		l.Lock()
		if l.streams[raw] != t || len(t.queue) == 0 || time.Since(t.seen) >= l.idle {
			t.filling--
			l.Unlock()
			<-s.prefetch
			return
		}
		if s.foreground.Load() > 0 {
			l.Unlock()
			<-s.prefetch
			select {
			case <-l.stop:
				return
			case <-time.After(75 * time.Millisecond):
				continue
			}
		}
		key := t.queue[0]
		t.queue = t.queue[1:]
		t.scheduled[key] = time.Now()
		l.Unlock()
		if !s.cache.Fresh(key) {
			if _, hit, err := s.fetch(key, false); !hit && err == nil {
				s.warmed.Add(1)
			}
		}
		<-s.prefetch
	}
}

func (s *Server) poll(raw string, t *liveStream) {
	l := &s.live
	defer func() { l.Lock(); delete(l.streams, raw); l.Unlock() }()
	for {
		l.Lock()
		wait := min(mediaTTL, t.w.target/2)
		if t.failed {
			wait = 2 * time.Second
		}
		l.Unlock()
		select {
		case <-l.stop:
			return
		case <-time.After(wait):
		}
		l.Lock()
		idle := time.Since(t.seen) >= l.idle
		l.Unlock()
		if idle {
			return
		}
		select {
		case l.polls <- struct{}{}:
		default:
			continue
		}
		start := time.Now()
		item, hit, err := s.fetch(raw, true)
		<-l.polls
		l.Lock()
		if !hit {
			t.latency = time.Since(start).Milliseconds()
		}
		if err != nil {
			t.failed = true
		}
		l.Unlock()
		if err != nil {
			var status upstreamStatus
			if errors.As(err, &status) && status < 500 && status != 408 {
				return
			}
			continue
		}
		base, err := url.Parse(item.FinalURL)
		if err != nil {
			return
		}
		if _, ok := s.track(raw, "", item, string(item.Body), base, false); !ok {
			return
		}
	}
}

type StreamQuality struct {
	ID         string  `json:"id"`
	Cached     float64 `json:"cached_seconds"`
	Delay      float64 `json:"delay_seconds"`
	Latency    int64   `json:"refresh_ms"`
	Recovering bool    `json:"recovering"`
}
type QualitySnapshot struct {
	Mode      string          `json:"mode"`
	Target    float64         `json:"target_seconds"`
	Recovered int64           `json:"recovered"`
	Streams   []StreamQuality `json:"streams"`
}

func (s *Server) quality() QualitySnapshot {
	l := &s.live
	l.Lock()
	defer l.Unlock()
	q := QualitySnapshot{s.opts.PlaybackMode, l.delay.Seconds(), l.recovered, []StreamQuality{}}
	for _, t := range l.streams {
		v := StreamQuality{ID: t.id, Latency: t.latency, Recovering: t.failed}
		contiguous := true
		for _, p := range t.pending {
			v.Delay += p.length.Seconds()
			contiguous = contiguous && s.cache.Fresh(p.raw) && (p.key == "" || s.cache.Fresh(p.key)) && (p.init == "" || s.cache.Fresh(p.init))
			if contiguous {
				v.Cached += p.length.Seconds()
			}
		}
		q.Streams = append(q.Streams, v)
	}
	return q
}
