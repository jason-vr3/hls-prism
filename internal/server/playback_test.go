package server

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jason-vr3/hls-prism/internal/cache"
	"github.com/jason-vr3/hls-prism/internal/config"
	"github.com/jason-vr3/hls-prism/internal/stats"
)

func manifestAt(first, count int) string {
	body := fmt.Sprintf("#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXT-X-MEDIA-SEQUENCE:%d\n", first)
	for i := first; i < first+count; i++ {
		body += fmt.Sprintf("#EXTINF:1,\n%d.ts\n", i)
	}
	return body
}

func TestModeWindows(t *testing.T) {
	base, _ := url.Parse("https://example.org/list.m3u8")
	body := manifestAt(10, 32)
	w, ok := parseWindow(body, base)
	if !ok {
		t.Fatal("ordinary playlist")
	}
	now := time.Now()
	for mode, seconds := range map[string]int{"": 8, "invalid": 8, "low": 3, "balanced": 8, "smooth": 16, "stable": 16, "ultra": 24} {
		_, delay := PlaybackMode(mode)
		stream := liveStream{w: w, advanced: now}
		if n := stream.visible(now, delay); n != 32-seconds {
			t.Fatal(mode, n)
		}
		if n := stream.visible(now.Add(2*time.Second), delay); n != 34-seconds {
			t.Fatal("stalled", mode, n)
		}
	}
	for _, tag := range []string{"ENDLIST", "BYTERANGE:100", "PART:DURATION=0.2", "SKIP:", "START:", "PLAYLIST-TYPE:EVENT", "GAP"} {
		if _, ok := parseWindow(body+"#EXT-X-"+tag, base); ok {
			t.Fatal(tag)
		}
	}
	w, _ = parseWindow(manifestAt(1, 3), base)
	stream := liveStream{w: w, advanced: now}
	if stream.visible(now, 24*time.Second) != 3 {
		t.Fatal("short playlist trimmed")
	}
}

func TestEncryptedWindow(t *testing.T) {
	base, _ := url.Parse("https://example.org/live.m3u8")
	body := strings.Replace(manifestAt(1, 5), "#EXTINF", "#EXT-X-MAP:URI=\"init.mp4\"\n#EXT-X-KEY:METHOD=AES-128,URI=\"a.key\"\n#EXTINF", 1)
	body = strings.Replace(body, "4.ts\n", "4.ts\n#EXT-X-KEY:METHOD=AES-128,URI=\"b.key\"\n", 1)
	w, ok := parseWindow(body, base)
	if !ok {
		t.Fatal("encrypted media rejected")
	}
	s := New(Options{}, nil, cache.New(4<<20), stats.New())
	defer s.Close()
	s.live.streams["test"] = &liveStream{pending: w.parts[3:]}
	for i, name := range []string{"4.ts", "5.ts", "init.mp4", "a.key", "b.key"} {
		s.cache.Set("https://example.org/"+name, &cache.Item{Body: []byte("data"), ExpiresAt: time.Now().Add(time.Minute)})
		if got := s.quality().Streams[0].Cached; got != float64(max(0, i-2)) {
			t.Fatal(name, got)
		}
	}
}

func TestPlaybackOutage(t *testing.T) {
	var offline atomic.Bool
	var seq atomic.Int32
	seq.Store(10)
	src := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if offline.Load() {
			w.WriteHeader(503)
			return
		}
		if r.URL.Path == "/live.m3u8" {
			fmt.Fprint(w, manifestAt(int(seq.Load()), 6))
			return
		}
		fmt.Fprint(w, r.URL.Path)
	}))
	defer src.Close()
	raw := src.URL + "/live.m3u8"
	s := New(Options{}, nil, cache.New(8<<20), stats.New())
	defer s.Close()
	ep := &config.StreamEndpoint{Channel: &config.Channel{URL: raw}, OutID: "demo", Profile: "720p"}
	read := func(token string) string {
		r := httptest.NewRequest("GET", "/", nil)
		rec := httptest.NewRecorder()
		s.serveResource(rec, r, token, "viewer", ep, "localhost", raw, true)
		if rec.Code != 200 {
			t.Fatal(rec.Code)
		}
		return rec.Body.String()
	}
	wait := func(condition func() bool) {
		t.Helper()
		until := time.Now().Add(6 * time.Second)
		for !condition() {
			if time.Now().After(until) {
				t.Fatal(s.quality())
			}
			time.Sleep(15 * time.Millisecond)
		}
	}
	first := read("viewerA")
	second := read("viewerB")
	if strings.Count(first, "#EXTINF") != 3 || !strings.Contains(second, "/viewerB/") || strings.Contains(second, "viewerA") {
		t.Fatal(first, second)
	}
	wait(func() bool {
		q := s.quality()
		return q.Mode == "balanced" && len(q.Streams) == 1 && q.Streams[0].Cached == 3
	})
	offline.Store(true)
	wait(func() bool { return s.quality().Streams[0].Recovering })
	wait(func() bool { return strings.Count(read("viewerA"), "#EXTINF") > 3 })
	if p, hit, err := s.fetch(src.URL+"/13.ts", false); err != nil || !hit || string(p.Body) != "/13.ts" {
		t.Fatal("cached segment unavailable")
	}
	seq.Store(14)
	offline.Store(false)
	// No new downstream requests until the worker observes recovery.
	wait(func() bool { return s.quality().Recovered == 1 })
	if !strings.Contains(read("viewerA"), "SEQUENCE:14") {
		t.Fatal("did not resume")
	}
	s.live.Lock()
	s.live.streams[raw].seen = time.Now().Add(-time.Minute)
	s.live.Unlock()
	wait(func() bool { return len(s.quality().Streams) == 0 })
}

func TestBackoffAndForbidden(t *testing.T) {
	var calls atomic.Int32
	src := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		n := calls.Add(1)
		if r.URL.Path == "/denied" {
			w.WriteHeader(403)
			return
		}
		if n < 4 {
			w.WriteHeader(503)
			return
		}
		fmt.Fprint(w, "ok")
	}))
	defer src.Close()
	s := New(Options{}, nil, cache.New(4<<20), stats.New())
	defer s.Close()
	if _, _, err := s.fetch(src.URL, false); err != nil || s.retries.Load() != 3 {
		t.Fatal(err, calls.Load())
	}
	if _, _, err := s.fetch(src.URL+"/denied", false); err == nil || calls.Load() != 5 {
		t.Fatal("retried forbidden")
	}
}
