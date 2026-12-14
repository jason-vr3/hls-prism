package server

import (
	"bytes"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jason-vr3/hls-prism/internal/cache"
	"github.com/jason-vr3/hls-prism/internal/config"
	"github.com/jason-vr3/hls-prism/internal/stats"
)

func TestProgressiveSegment(t *testing.T) {
	for _, tc := range []string{"cold", "prefetch", "truncated", "chunked"} {
		t.Run(tc, func(t *testing.T) {
			data := make([]byte, 188*1024)
			for i := 0; i < len(data); i += 188 {
				data[i] = 0x47
			}
			var calls atomic.Int32
			release := make(chan struct{})
			first := make(chan struct{}, 2)
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				calls.Add(1)
				if tc != "chunked" {
					w.Header().Set("Content-Length", fmt.Sprint(len(data)))
				}
				w.Write(data[:8192])
				w.(http.Flusher).Flush()
				first <- struct{}{}
				select {
				case <-release:
				case <-r.Context().Done():
					return
				}
				if tc != "truncated" {
					w.Write(data[8192:])
				}
			}))
			defer upstream.Close()
			s := New(Options{}, nil, cache.New(8<<20), stats.New())
			defer s.Close()
			raw := upstream.URL + "/s.ts"
			proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				s.serveResource(w, r, "test", "viewer", &config.StreamEndpoint{OutID: "demo"}, "localhost", raw, false)
			}))
			defer proxy.Close()
			defer func() {
				select {
				case <-release:
				default:
					close(release)
				}
			}()
			if tc == "prefetch" {
				s.warm(raw, false)
				select {
				case <-first:
				case <-time.After(3 * time.Second):
					t.Fatal("prefetch blocked")
				}
			}
			get := func(rng string, status int) *http.Response {
				t.Helper()
				req, _ := http.NewRequest("GET", proxy.URL, nil)
				if rng != "" {
					req.Header.Set("Range", rng)
				}
				c := http.Client{Timeout: 4 * time.Second}
				r, err := c.Do(req)
				if err != nil {
					t.Fatal(err)
				}
				if r.StatusCode != status {
					t.Fatal(r.Status)
				}
				return r
			}
			a := get("", 200)
			defer a.Body.Close()
			var b *http.Response
			if tc == "chunked" {
				b = get("", 200)
			} else {
				b = get("bytes=0-", 206)
			}
			defer b.Body.Close()
			if a.Header.Get("X-Prism-Cache") != "STREAM" || s.cache.Fresh(raw) {
				t.Fatal("premature cache entry")
			}
			if tc == "prefetch" {
				a.Body.Close()
			}
			close(release)
			for _, r := range []*http.Response{a, b} {
				if r == a && tc == "prefetch" {
					continue
				}
				got, err := io.ReadAll(r.Body)
				if tc == "truncated" {
					if err == nil || s.cache.Fresh(raw) {
						t.Fatal("accepted partial object")
					}
				} else if err != nil || !bytes.Equal(got, data) {
					t.Fatal(len(got), err)
				}
			}
			if tc != "truncated" {
				part := get("bytes=185-192", 206)
				defer part.Body.Close()
				got, err := io.ReadAll(part.Body)
				if err != nil || !bytes.Equal(got, data[185:193]) {
					t.Fatal("Range corrupted")
				}
			}
			if calls.Load() != 1 {
				t.Fatal("duplicate download", calls.Load())
			}
		})
	}
}

func TestShortWindowPrefetch(t *testing.T) {
	src := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/live.m3u8" {
			fmt.Fprint(w, "#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXT-X-MEDIA-SEQUENCE:2\n#EXTINF:10,\na.ts\n#EXTINF:10,\nb.ts\n#EXTINF:10,\nc.ts\n")
			return
		}
		fmt.Fprint(w, "segment")
	}))
	defer src.Close()
	s := New(Options{}, nil, cache.New(4<<20), stats.New())
	defer s.Close()
	raw := src.URL + "/live.m3u8"
	s.foreground.Add(1)
	rec := httptest.NewRecorder()
	s.serveResource(rec, httptest.NewRequest("GET", "/", nil), "token", "viewer", &config.StreamEndpoint{OutID: "demo", Channel: &config.Channel{URL: raw}}, "localhost", raw, true)
	if bytes.Count(rec.Body.Bytes(), []byte("#EXTINF")) != 3 {
		t.Fatal("trimmed short window")
	}
	time.Sleep(100 * time.Millisecond)
	if s.warmed.Load() != 0 {
		t.Fatal("ignored foreground")
	}
	s.foreground.Add(-1)
	for _, name := range []string{"a", "b", "c"} {
		deadline := time.Now().Add(3 * time.Second)
		for !s.cache.Fresh(src.URL + "/" + name + ".ts") {
			if time.Now().After(deadline) {
				t.Fatal("missing", name)
			}
			time.Sleep(10 * time.Millisecond)
		}
	}
}
