package server

import (
	"io"
	"net/http/httptest"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/jason-vr3/hls-prism/internal/cache"
	"github.com/jason-vr3/hls-prism/internal/config"
	"github.com/jason-vr3/hls-prism/internal/stats"
)

// Explicit opt-in only. Neither channel addresses nor credentials go to test logs.
func TestLiveRelay(t *testing.T) {
	file := os.Getenv("PRISM_TEST_CHANNELS")
	if file == "" {
		t.Skip("offline")
	}
	dir := t.TempDir()
	token, _, err := config.EnsureMainToken(dir)
	if err != nil {
		t.Fatal(err)
	}
	store, err := config.NewStore(file, dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, mode := range []string{"balanced", "smooth"} {
		t.Run(mode, func(t *testing.T) {
			mc := cache.New(64 << 20)
			tr := stats.New()
			s := New(Options{PlaybackMode: mode, MaxConnsPerToken: 8}, store, mc, tr)
			t.Cleanup(s.Close)
			s.logf = func(string, ...any) {}
			ts := httptest.NewServer(s.PublicHandler())
			defer ts.Close()
			defer s.client.CloseIdleConnections()
			c := ts.Client()
			c.Timeout = 15 * time.Second
			prefix := "/" + token + "/"
			get := func(uri string) (string, int) {
				if !strings.HasPrefix(uri, prefix) {
					return "", -2
				}
				resp, err := c.Get(ts.URL + uri)
				if err != nil {
					return "", -1
				}
				defer resp.Body.Close()
				if resp.StatusCode != 200 {
					return "", resp.StatusCode
				}
				if strings.Contains(resp.Header.Get("Content-Type"), "mpegurl") {
					b, err := io.ReadAll(resp.Body)
					if err == nil && playlist(b) {
						return string(b), 200
					}
					return "", -3
				}
				n, err := io.Copy(io.Discard, resp.Body)
				if err != nil || n == 0 {
					return "", -4
				}
				return "", 200
			}
			for _, selection := range []struct {
				value string
				want  int
			}{{"1080p,720p,480p", 12}, {"720p,480p", 7}} {
				if err := os.WriteFile(filepath.Join(dir, "main.profiles"), []byte(selection.value), 0600); err != nil {
					t.Fatal(err)
				}
				if err := store.Reload(); err != nil {
					t.Fatal(err)
				}
				body, code := get(prefix + "playlist.m3u")
				n := strings.Count(body, "#EXTINF:")
				t.Logf("SUB %s HTTP=%d entries=%d expected=%d", selection.value, code, n, selection.want)
				if code != 200 || n != selection.want {
					t.Fail()
				}
			}
			if _, code := get(prefix + "ch76-fhd/index.m3u8"); code != 404 {
				t.Error("removed profile still accessible")
			}
			audio := regexp.MustCompile(`URI="([^"]+)"`)
			var wg sync.WaitGroup
			for _, id := range []string{"ch76", "ch77", "ch78", "r31-sd", "r32-sd"} {
				wg.Add(1)
				go func() {
					defer wg.Done()
					start := time.Now()
					m, code := get(prefix + id + "/index.m3u8")
					if code != 200 || !strings.Contains(m, "#EXT-X-STREAM-INF:") {
						t.Errorf("%s master=%d", id, code)
						return
					}
					video, sound := "", ""
					for _, line := range strings.Split(m, "\n") {
						if strings.HasPrefix(line, prefix) {
							video = line
						}
						if strings.HasPrefix(line, "#EXT-X-MEDIA:") && strings.Contains(line, "TYPE=AUDIO") && sound == "" {
							if match := audio.FindStringSubmatch(line); len(match) == 2 {
								sound = match[1]
							}
						}
					}
					if sound != "" {
						a, status := get(sound)
						seg, _, _ := liveEdge(a)
						if status == 200 {
							_, status = get(seg)
						}
						if status != 200 {
							t.Errorf("%s audio=%d", id, status)
						}
					}
					var times []int64
					var last string
					first, slow, failures := int64(-1), 0, 0
					for poll := 0; poll < 12 && len(times) < 4 && time.Since(start) < 45*time.Second; poll++ {
						pl, status := get(video)
						if status != 200 {
							t.Errorf("%s media=%d", id, status)
							break
						}
						seg, key, seconds := liveEdge(pl)
						if seg == "" || seconds <= 0 {
							t.Errorf("%s missing media", id)
							break
						}
						if seg != last {
							last = seg
							if key != "" {
								if _, st := get(key); st != 200 {
									t.Errorf("%s key=%d", id, st)
									break
								}
							}
							begin := time.Now()
							_, code := get(seg)
							elapsed := time.Since(begin)
							if code != 200 {
								failures++
								t.Errorf("%s segment=%d", id, code)
							} else {
								if first < 0 {
									first = time.Since(start).Milliseconds()
								}
								times = append(times, elapsed.Milliseconds())
								if elapsed.Seconds() >= seconds {
									slow++
								}
							}
						}
						if len(times) < 4 {
							time.Sleep(time.Duration(min(5.0, max(1.0, seconds/2)) * float64(time.Second)))
						}
					}
					slices.Sort(times)
					if len(times) < 2 {
						t.Errorf("%s insufficient distinct segments", id)
					}
					var worst int64
					if len(times) > 0 {
						worst = times[len(times)-1]
					}
					t.Logf("PLAY %s %s segments=%d first_ms=%d worst_ms=%d slow=%d errors=%d separate_audio=%t", mode, id, len(times), first, worst, slow, failures, sound != "")
				}()
			}
			wg.Wait()
			t.Logf("QUALITY %+v", s.quality())
			before := tr.Snapshot().TotalBytesIn
			time.Sleep(3 * time.Second)
			after := tr.Snapshot().TotalBytesIn
			t.Logf("TOTAL %s upstream_MiB=%.2f cache_MiB=%.2f retries=%d stale=%d limited=%d errors=%d tail_bytes=%d", mode, float64(after)/(1<<20), mc.Stats().UsedMB, s.retries.Load(), s.stales.Load(), s.limited.Load(), s.failures.Load(), after-before)
		})
	}
}

func liveEdge(body string) (seg, key string, seconds float64) {
	var active string
	var length float64
	for _, line := range strings.Split(body, "\n") {
		line = strings.TrimSpace(line)
		switch {
		case strings.HasPrefix(line, "#EXT-X-KEY:"):
			active = ""
			if _, value, ok := strings.Cut(line, `URI="`); ok {
				active, _, _ = strings.Cut(value, `"`)
			}
		case strings.HasPrefix(line, "#EXTINF:"):
			v, _, _ := strings.Cut(strings.TrimPrefix(line, "#EXTINF:"), ",")
			length, _ = strconv.ParseFloat(v, 64)
		case line != "" && !strings.HasPrefix(line, "#"):
			seg, key, seconds = line, active, length
		}
	}
	return
}
