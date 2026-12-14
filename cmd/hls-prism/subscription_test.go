package main

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/jason-vr3/hls-prism/internal/cache"
	"github.com/jason-vr3/hls-prism/internal/config"
	"github.com/jason-vr3/hls-prism/internal/server"
	"github.com/jason-vr3/hls-prism/internal/stats"
)

func TestLinksMatchSubscription(t *testing.T) {
	src := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720\nhd.m3u8\n")
		if r.URL.Path == "/4" || r.URL.Path == "/5" {
			fmt.Fprint(w, "#EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=854x480\nsd.m3u8\n")
		} else {
			fmt.Fprint(w, "#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080\nfhd.m3u8\n")
		}
	}))
	defer src.Close()
	dir := t.TempDir()
	write := func(file, body string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, file), []byte(body), 0600); err != nil {
			t.Fatal(err)
		}
	}
	var channels strings.Builder
	for i := 1; i <= 5; i++ {
		fmt.Fprintf(&channels, "ch%d|Station %d|HK, Live|%s/%d|720p,1080p\n", i, i, src.URL, i)
	}
	write("channels.conf", channels.String())
	write("main.txt", "example123")
	store, err := config.NewStore(filepath.Join(dir, "channels.conf"), dir)
	if err != nil {
		t.Fatal(err)
	}
	relay := httptest.NewServer(server.New(server.Options{}, store, cache.New(8<<20), stats.New()).PublicHandler())
	defer relay.Close()
	t.Setenv("LISTEN_ADDR", relay.Listener.Addr().String())
	const host = "tv.example.org:65444"
	for _, tc := range []struct {
		profiles string
		count    int
	}{
		{"", 8}, {"1080p", 3}, {"720p", 5}, {"480p", 2}, {"720p,480p", 7}, {"1080p,480p", 5},
	} {
		t.Run("profile_"+tc.profiles, func(t *testing.T) {
			if tc.profiles != "" {
				write("main.profiles", tc.profiles)
			}
			if err := store.Reload(); err != nil {
				t.Fatal(err)
			}
			body, err := subscription("example123", host, "65444")
			if err != nil {
				t.Fatal(err)
			}
			var display strings.Builder
			printLinks(&display, "example123", host, "65444")
			got := display.String()
			if strings.Count(got, "/index.m3u8") != tc.count || strings.Count(body, "#EXTINF:") != tc.count ||
				!strings.Contains(got, fmt.Sprintf("订阅共 %d 条", tc.count)) {
				t.Fatal(got, body)
			}
			for _, line := range strings.Split(body, "\n") {
				if strings.HasPrefix(line, "http") && (!strings.HasPrefix(line, "http://"+host+"/") || !strings.Contains(got, line+"\n")) {
					t.Fatal(line, got)
				}
			}
		})
	}
	var display strings.Builder
	printLinks(&display, "unknown123", host, "65444")
	if !strings.Contains(display.String(), "无法读取实际订阅") || strings.Contains(display.String(), "index.m3u8") {
		t.Fatal(display.String())
	}
}

func TestNewMixedUser(t *testing.T) {
	src := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/denied":
			w.WriteHeader(http.StatusForbidden)
		case "/direct":
			fmt.Fprint(w, "#EXTM3U\n#EXT-X-TARGETDURATION:3\n#EXTINF:3,\nx.ts\n")
		case "/unknown":
			fmt.Fprint(w, "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900000\nvariant.m3u8\n")
		case "/slow":
			time.Sleep(2800 * time.Millisecond)
			fmt.Fprint(w, "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2200000,RESOLUTION=1280x720\nhd.m3u8\n")
		}
	}))
	defer src.Close()
	dir := t.TempDir()
	write := func(name, body string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0600); err != nil {
			t.Fatal(err)
		}
	}
	var lines strings.Builder
	for _, name := range []string{"denied", "direct", "unknown", "slow"} {
		fmt.Fprintf(&lines, "%s|%s|%s/%s\n", name, name, src.URL, name)
	}
	write("channels.conf", lines.String())
	store, err := config.NewStore(filepath.Join(dir, "channels.conf"), dir)
	if err != nil {
		t.Fatal(err)
	}
	relay := httptest.NewServer(server.New(server.Options{}, store, cache.New(1<<20), stats.New()).PublicHandler())
	defer relay.Close()
	t.Setenv("LISTEN_ADDR", relay.Listener.Addr().String())
	write("new.txt", "mixed1234")
	write("new.profiles", "720p,480p")
	if err := store.Reload(); err != nil {
		t.Fatal(err)
	}
	body, err := subscription("mixed1234", "tv.example.org:65444", "65444")
	if err != nil {
		t.Fatal(err)
	}
	if strings.Count(body, "#EXTINF:") != 3 || !strings.Contains(body, "slow (720p)") ||
		strings.Contains(body, "480p") || strings.Contains(body, "-sd/") || strings.Contains(body, "denied") ||
		strings.Count(body, "清晰度未知") != 2 {
		t.Fatal(body)
	}
}
