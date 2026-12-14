package server

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jason-vr3/hls-prism/internal/cache"
	"github.com/jason-vr3/hls-prism/internal/config"
	"github.com/jason-vr3/hls-prism/internal/stats"
)

func TestGuideInUserPlaylist(t *testing.T) {
	dir := t.TempDir()
	file := filepath.Join(dir, "channels.conf")
	data := `#EXTM3U x-tvg-url="https://example.org/guide.xml"
ch76|HOY|HK|https://example.org/private.m3u8|auto|tvg-id="ch76" tvg-name="HOY 76" tvg-logo="https://example.org/76.png"
`
	if err := os.WriteFile(file, []byte(data), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "main.txt"), []byte("example123"), 0600); err != nil {
		t.Fatal(err)
	}
	store, err := config.NewStore(file, dir)
	if err != nil {
		t.Fatal(err)
	}
	w := httptest.NewRecorder()
	New(Options{}, store, cache.New(8<<20), stats.New()).PublicHandler().ServeHTTP(w, httptest.NewRequest("GET", "/example123/playlist.m3u", nil))
	got := w.Body.String()
	for _, want := range []string{`#EXTM3U x-tvg-url="https://example.org/guide.xml"`, `tvg-id="ch76" tvg-name="HOY 76" tvg-logo="https://example.org/76.png" group-title="HK",HOY`, "/example123/ch76-auto/index.m3u8"} {
		if !strings.Contains(got, want) || strings.Contains(got, "private.m3u8") {
			t.Fatal(got)
		}
	}
}

func TestProfileReloadAndPlayback(t *testing.T) {
	const master = "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a\",NAME=\"audio\",URI=\"audio.m3u8\"\n" +
		"#EXT-X-STREAM-INF:BANDWIDTH=5209600,RESOLUTION=1920x1080,AUDIO=\"a\"\nfhd.m3u8\n" +
		"#EXT-X-STREAM-INF:BANDWIDTH=1381600,RESOLUTION=1280x720,AUDIO=\"a\"\nhd.m3u8\n"
	var reads atomic.Int32
	cdn := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		reads.Add(1)
		fmt.Fprint(w, "0123456789")
	}))
	defer cdn.Close()
	src := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/hoy":
			fmt.Fprint(w, master)
		case "/rthk":
			fmt.Fprint(w, master+"#EXT-X-STREAM-INF:BANDWIDTH=2286031,RESOLUTION=854x480\nsd.m3u8\n")
		case "/broken":
			fmt.Fprint(w, "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=1280x720\n#missing variant URI\n")
		default:
			fmt.Fprintf(w, "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\n%s/segment.ts?sig=test\n", cdn.URL)
		}
	}))
	defer src.Close()
	dir := t.TempDir()
	write := func(name, data string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, name), []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
	}
	write("channels.conf", "h|HOY|"+src.URL+"/hoy\nr|RTHK|"+src.URL+"/rthk\n")
	write("tv.txt", "example123")
	write("other.txt", "other123")
	write("tv.profiles", "720p,480p")
	store, err := config.NewStore(filepath.Join(dir, "channels.conf"), dir)
	if err != nil {
		t.Fatal(err)
	}
	s := New(Options{}, store, cache.New(8<<20), stats.New())
	t.Cleanup(s.Close)
	get := func(uri string, code int) string {
		t.Helper()
		req := httptest.NewRequest("GET", uri, nil)
		if code == 206 {
			req.Header.Set("Range", "bytes=2-5")
		}
		w := httptest.NewRecorder()
		s.PublicHandler().ServeHTTP(w, req)
		if w.Code != code {
			t.Fatalf("%s: %d want %d: %s", uri, w.Code, code, w.Body.String())
		}
		return w.Body.String()
	}
	sub := get("/example123/playlist.m3u", 200)
	if strings.Contains(sub, "/h-sd/") || !strings.Contains(sub, "/r-sd/") || strings.Count(sub, "#EXTINF") != 3 {
		t.Fatal(sub)
	}
	get("/example123/h-fhd/index.m3u8", 404)
	get("/example123/h-sd/index.m3u8", 404)
	get("/other123/h-fhd/index.m3u8", 200)
	m := get("/example123/h/index.m3u8", 200)
	if !strings.Contains(m, "1280x720") || strings.Contains(m, "1920x1080") || !strings.Contains(m, "TYPE=AUDIO") {
		t.Fatal(m)
	}
	last := func(b string) string {
		lines := strings.Split(strings.TrimSpace(b), "\n")
		return lines[len(lines)-1]
	}
	child := last(m)
	media := get(child, 200)
	if strings.Contains(media, "sig=test") || get(last(media), 206) != "2345" || get(last(media), 200) != "0123456789" || reads.Load() != 1 {
		t.Fatal(media, reads.Load())
	}
	write("tv.profiles", "1080p")
	if err := store.Reload(); err != nil {
		t.Fatal(err)
	}
	get(child, 404)
	if strings.Count(get("/example123/playlist.m3u", 200), "-fhd/") != 2 {
		t.Fatal("subscription did not update")
	}
	write("channels.conf", "h|HOY|"+src.URL+"/broken\n")
	write("tv.profiles", "720p")
	if err := store.Reload(); err != nil {
		t.Fatal(err)
	}
	get("/example123/h/index.m3u8", 404)
}

func TestRefreshAndFailures(t *testing.T) {
	var calls atomic.Int32
	src := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/auth":
			w.WriteHeader(403)
		case "/retry":
			if calls.Add(1) == 1 {
				w.WriteHeader(503)
				return
			}
			fmt.Fprint(w, "segment")
		case "/bad":
			fmt.Fprint(w, "<html>unavailable</html>")
		case "/big":
			_, _ = w.Write(make([]byte, maxBodyBytes+1))
		default:
			w.WriteHeader(503)
		}
	}))
	defer src.Close()
	mc := cache.New(4 << 20)
	s := New(Options{}, nil, mc, stats.New())
	old := &cache.Item{Body: []byte("#EXTM3U\n"), ExpiresAt: time.Now().Add(-time.Second), StaleUntil: time.Now().Add(time.Minute)}
	for _, p := range []string{"/auth", "/stale"} {
		mc.Set("playlist:"+src.URL+p, old)
	}
	if item, _, err := s.fetch(src.URL+"/stale", true); err != nil || item != old {
		t.Fatal("no stale fallback")
	}
	if _, _, err := s.fetch(src.URL+"/auth", true); err == nil {
		t.Fatal("stale on forbidden")
	}
	if _, _, err := s.fetch(src.URL+"/retry", false); err != nil || calls.Load() != 2 {
		t.Fatal("failed retry")
	}
	for _, p := range []string{"/bad", "/big"} {
		if _, _, err := s.fetch(src.URL+p, false); err == nil {
			t.Fatal("invalid object accepted", p)
		}
	}
}
