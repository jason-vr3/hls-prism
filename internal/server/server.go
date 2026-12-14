package server

import (
	"bytes"
	"container/list"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/url"
	"path"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/jason-vr3/hls-prism/internal/cache"
	"github.com/jason-vr3/hls-prism/internal/config"
	"github.com/jason-vr3/hls-prism/internal/hls"
	"github.com/jason-vr3/hls-prism/internal/stats"
)

const (
	masterTTL    = 20 * time.Second
	mediaTTL     = 2 * time.Second
	segmentTTL   = 30 * time.Second
	keyTTL       = 60 * time.Second
	maxBodyBytes = 16 * 1024 * 1024 // 16 MB safety cap per upstream object
	maxExtMap    = 4096
)

type Options struct {
	ListenAddr       string
	AdminAddr        string
	PublicHost       string
	PublicPort       string
	MaxConnsPerToken int
	PlaybackMode     string
	UserAgent        string
}

type extEntry struct {
	rawURL    string
	channelID string
	node      *list.Element
}

type Server struct {
	opts   Options
	store  *config.Store
	cache  *cache.MicroCache
	stats  *stats.Tracker
	client *http.Client
	logf   func(string, ...any)

	extMu  sync.RWMutex
	extMap map[string]extEntry

	live       playback
	recent     list.List
	prefetch   chan struct{}
	retries    atomic.Int64
	stales     atomic.Int64
	failures   atomic.Int64
	limited    atomic.Int64
	foreground atomic.Int64
	streamed   atomic.Int64
	warmed     atomic.Int64
}

func New(opts Options, store *config.Store, mc *cache.MicroCache, tr *stats.Tracker) *Server {
	if opts.UserAgent == "" {
		opts.UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
	}
	transport := &http.Transport{
		Proxy: http.ProxyFromEnvironment,
		DialContext: (&net.Dialer{
			Timeout:   5 * time.Second,
			KeepAlive: 30 * time.Second,
		}).DialContext,
		MaxIdleConns:          100,
		MaxIdleConnsPerHost:   20,
		IdleConnTimeout:       60 * time.Second,
		TLSHandshakeTimeout:   5 * time.Second,
		ResponseHeaderTimeout: 10 * time.Second,
		ExpectContinueTimeout: 1 * time.Second,
	}
	mode, delay := PlaybackMode(opts.PlaybackMode)
	opts.PlaybackMode = mode
	return &Server{
		live:     playback{streams: make(map[string]*liveStream), stop: make(chan struct{}), polls: make(chan struct{}, 4), delay: delay, idle: 35 * time.Second},
		opts:     opts,
		store:    store,
		cache:    mc,
		stats:    tr,
		client:   &http.Client{Transport: transport, Timeout: 20 * time.Second},
		logf:     log.Printf,
		extMap:   make(map[string]extEntry),
		prefetch: make(chan struct{}, 4),
	}
}

func (s *Server) PublicHandler() http.Handler {
	return http.HandlerFunc(s.handlePublic)
}

func (s *Server) AdminHandler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok\n"))
	})
	mux.HandleFunc("/stats", func(w http.ResponseWriter, r *http.Request) {
		payload := struct {
			Stats     stats.Snapshot   `json:"stats"`
			Cache     cache.Snapshot   `json:"cache"`
			Channels  int              `json:"channels"`
			Endpoints int              `json:"endpoints"`
			Tokens    int              `json:"tokens"`
			Quality   QualitySnapshot  `json:"quality"`
			Playback  map[string]int64 `json:"playback"`
		}{
			Stats:     s.stats.Snapshot(),
			Cache:     s.cache.Stats(),
			Channels:  s.store.ChannelCount(),
			Endpoints: s.store.EndpointCount(),
			Tokens:    s.store.TokenCount(),
			Quality:   s.quality(),
			Playback:  map[string]int64{"retries": s.retries.Load(), "stale": s.stales.Load(), "errors": s.failures.Load(), "limited": s.limited.Load(), "prefetched": s.warmed.Load(), "streamed": s.streamed.Load()},
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(payload)
	})
	mux.HandleFunc("/reload", func(w http.ResponseWriter, r *http.Request) {
		if err := s.store.Reload(); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("reloaded\n"))
	})
	return mux
}

func (s *Server) handlePublic(w http.ResponseWriter, r *http.Request) {
	// CORS for web/mobile players
	w.Header().Set("Access-Control-Allow-Origin", "*")
	w.Header().Set("Access-Control-Allow-Methods", "GET, HEAD, OPTIONS")
	w.Header().Set("Access-Control-Allow-Headers", "Range, Origin, Accept")
	if r.Method == http.MethodOptions {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}

	// Expected paths:
	//   /<token>/playlist.m3u
	//   /<token>/<outID>/index.m3u8
	//   /<token>/<outID>/_ext/<hash>[.ext]
	// Child URIs are scoped to their output and source generation.
	trimmed := strings.TrimPrefix(r.URL.Path, "/")
	parts := strings.SplitN(trimmed, "/", 3)
	if len(parts) < 2 {
		// Quiet 404 against scanners (no 403 fingerprint)
		w.WriteHeader(http.StatusNotFound)
		return
	}
	tok := parts[0]
	user, ok := s.store.LookupToken(tok)
	if !ok {
		w.WriteHeader(http.StatusNotFound)
		return
	}

	if parts[1] == "playlist.m3u" && len(parts) == 2 {
		if !s.stats.AcquireConn(user, s.opts.MaxConnsPerToken) {
			s.limited.Add(1)
			http.Error(w, "too many connections", 429)
			return
		}
		defer s.stats.ReleaseConn(user, s.opts.MaxConnsPerToken)
		s.serveM3U(w, r, tok, user)
		return
	}
	if len(parts) < 3 || parts[2] == "" {
		w.WriteHeader(http.StatusNotFound)
		return
	}

	outID := parts[1]
	relPath := parts[2]
	ep, ok := s.store.UserEndpoint(user, outID)
	if !ok {
		w.WriteHeader(http.StatusNotFound)
		return
	}

	// Per-token concurrent connection guard
	if !s.stats.AcquireConn(user, s.opts.MaxConnsPerToken) {
		s.limited.Add(1)
		http.Error(w, "too many connections", http.StatusTooManyRequests)
		return
	}
	defer s.stats.ReleaseConn(user, s.opts.MaxConnsPerToken)

	clientIP := extractClientIP(r)

	raw := ep.Channel.URL
	if relPath != "index.m3u8" {
		if !strings.HasPrefix(relPath, "_ext/") {
			http.NotFound(w, r)
			return
		}
		id, _, _ := strings.Cut(strings.TrimPrefix(relPath, "_ext/"), ".")
		s.extMu.Lock()
		ent, found := s.extMap[id]
		if found {
			found = ent.channelID == scope(ep)
			if found {
				s.recent.MoveToFront(ent.node)
			}
		}
		s.extMu.Unlock()
		if !found {
			http.NotFound(w, r)
			return
		}
		raw = ent.rawURL
	}
	s.serveResource(w, r, tok, user, ep, clientIP, raw, relPath == "index.m3u8")
}

func (s *Server) serveM3U(w http.ResponseWriter, r *http.Request, tok, user string) {
	scheme := "http"
	if r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https") {
		scheme = "https"
	}
	host := r.Host
	if host == "" || strings.HasPrefix(host, "127.0.0.1") || strings.HasPrefix(host, "localhost") {
		if s.opts.PublicHost != "" {
			if s.opts.PublicPort != "" && s.opts.PublicPort != "80" && s.opts.PublicPort != "443" {
				host = net.JoinHostPort(s.opts.PublicHost, s.opts.PublicPort)
			} else {
				host = s.opts.PublicHost
			}
		}
	}

	var b strings.Builder
	eps := s.store.UserEndpoints(user)
	fmt.Fprintln(&b, config.PlaylistHeader(eps))
	available := s.renditions(r.Context(), eps)
	unlabelled := make(map[string]bool)
	for _, ep := range eps {
		if ep.Profile == "auto" {
			unlabelled[ep.Channel.ID] = true
		}
	}
	for _, ep := range eps {
		label := ep.Channel.Name
		profiles, probed := available[ep.Channel.URL]
		switch {
		case ep.Profile == "auto":
			if len(ep.Channel.Profiles) > 1 {
				label += " (auto)"
			}
		case !probed:
			// A failed or timed-out fetch cannot establish any resolution.
			continue
		case len(profiles) == 0:
			// Direct media playlists and masters without RESOLUTION have
			// only one meaningful output. Never invent a height for them.
			if unlabelled[ep.Channel.ID] {
				continue
			}
			unlabelled[ep.Channel.ID] = true
			label += " (清晰度未知)"
		case profiles[ep.Profile]:
			label = fmt.Sprintf("%s (%s)", ep.Channel.Name, ep.Profile)
		default:
			continue
		}
		fmt.Fprintln(&b, ep.Channel.Info(label))
		fmt.Fprintf(&b, "%s://%s/%s/%s/index.m3u8\n", scheme, host, tok, ep.OutID)
	}
	body := []byte(b.String())
	w.Header().Set("Content-Type", "audio/x-mpegurl; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Disposition", fmt.Sprintf("inline; filename=\"channels-%s.m3u\"", user))
	w.WriteHeader(http.StatusOK)
	if r.Method != http.MethodHead {
		_, _ = w.Write(body)
	}
}

// Probe only manifests, never media segments, while building subscriptions.
// An empty map denotes a successful fetch with no advertised resolution.
func (s *Server) renditions(ctx context.Context, eps []*config.StreamEndpoint) map[string]map[string]bool {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	type result struct {
		raw       string
		available map[string]bool
	}
	jobs := make(chan string, len(eps))
	seen := make(map[string]bool)
	for _, ep := range eps {
		if !seen[ep.Channel.URL] && ep.Profile != "auto" {
			seen[ep.Channel.URL] = true
			jobs <- ep.Channel.URL
		}
	}
	close(jobs)
	results := make(chan result, len(seen))
	for i := 0; i < min(5, len(seen)); i++ {
		go func() {
			for raw := range jobs {
				if ctx.Err() != nil {
					return
				}
				var available map[string]bool
				if item, _, err := s.fetch(raw, true); err == nil {
					available = hls.Resolutions(string(item.Body))
				}
				results <- result{raw, available}
			}
		}()
	}
	out := make(map[string]map[string]bool)
	for range seen {
		select {
		case <-ctx.Done():
			return out
		case res := <-results:
			if res.available != nil {
				out[res.raw] = res.available
			}
		}
	}
	return out
}

func (s *Server) writeResponse(w http.ResponseWriter, r *http.Request, code int, contentType, cacheControl string, hit bool, body []byte) {
	w.Header().Set("Content-Type", contentType)
	w.Header().Set("Cache-Control", cacheControl)
	if hit {
		w.Header().Set("X-Prism-Cache", "HIT")
	} else {
		w.Header().Set("X-Prism-Cache", "MISS")
	}
	w.Header().Set("Content-Length", fmt.Sprintf("%d", len(body)))
	w.WriteHeader(code)
	if r.Method != http.MethodHead {
		_, _ = w.Write(body)
	}
}

func isPlaylistPath(p string) bool {
	u, err := url.Parse(p)
	if err == nil {
		p = u.Path
	}
	return strings.HasSuffix(strings.ToLower(p), ".m3u8")
}

func ttlForPath(p string) time.Duration {
	u, err := url.Parse(p)
	if err == nil {
		p = u.Path
	}
	lp := strings.ToLower(p)
	switch {
	case strings.HasSuffix(lp, ".m3u8"):
		return mediaTTL
	case strings.HasSuffix(lp, ".key"):
		return keyTTL
	default:
		return segmentTTL
	}
}

func contentTypeForPath(p string) string {
	lp := strings.ToLower(p)
	switch {
	case strings.HasSuffix(lp, ".m3u8"):
		return "application/vnd.apple.mpegurl"
	case strings.HasSuffix(lp, ".ts"):
		return "video/mp2t"
	case strings.HasSuffix(lp, ".aac"):
		return "audio/aac"
	case strings.HasSuffix(lp, ".m4s"), strings.HasSuffix(lp, ".mp4"):
		return "video/mp4"
	case strings.HasSuffix(lp, ".key"):
		return "application/octet-stream"
	default:
		return "application/octet-stream"
	}
}

func safeExt(p string) string {
	ext := strings.ToLower(path.Ext(p))
	switch ext {
	case ".m3u8", ".ts", ".aac", ".m4s", ".mp4", ".key":
		return ext
	default:
		return ""
	}
}

func extractClientIP(r *http.Request) string {
	if xff := r.Header.Get("X-Forwarded-For"); xff != "" {
		if idx := strings.IndexByte(xff, ','); idx >= 0 {
			return strings.TrimSpace(xff[:idx])
		}
		return strings.TrimSpace(xff)
	}
	if xri := r.Header.Get("X-Real-IP"); xri != "" {
		return strings.TrimSpace(xri)
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

func scope(ep *config.StreamEndpoint) string {
	return ep.OutID + "|" + ep.Channel.URL
}

// A viewer can only request objects advertised by this particular output.
// The URL cache below still shares identical audio and video across users.
func (s *Server) link(tok string, ep *config.StreamEndpoint, u *url.URL) string {
	raw := u.String()
	key := scope(ep)
	sum := sha256.Sum256([]byte(key + "|" + raw))
	id := hex.EncodeToString(sum[:12])
	s.extMu.Lock()
	if old, ok := s.extMap[id]; ok {
		s.recent.MoveToFront(old.node)
	} else {
		if len(s.extMap) >= maxExtMap {
			old := s.recent.Back()
			delete(s.extMap, old.Value.(string))
			s.recent.Remove(old)
		}
		s.extMap[id] = extEntry{raw, key, s.recent.PushFront(id)}
	}
	s.extMu.Unlock()
	return fmt.Sprintf("/%s/%s/_ext/%s%s", tok, ep.OutID, id, safeExt(u.Path))
}

func playlist(data []byte) bool {
	return bytes.HasPrefix(bytes.TrimSpace(data), []byte("#EXTM3U"))
}

func duration(data []byte) time.Duration {
	for _, l := range strings.Split(string(data), "\n") {
		if val, ok := strings.CutPrefix(strings.TrimSpace(l), "#EXT-X-TARGETDURATION:"); ok {
			if n, err := strconv.Atoi(val); err == nil && n > 0 && n <= 60 {
				return time.Duration(n) * time.Second
			}
		}
	}
	return 4 * time.Second
}

func (s *Server) serveResource(w http.ResponseWriter, r *http.Request, tok, user string, ep *config.StreamEndpoint, ip, raw string, root bool) {
	s.live.Lock()
	active := s.live.streams[raw]
	if active != nil && r.Method == http.MethodGet {
		active.seen = time.Now()
	}
	s.live.Unlock()
	var send cache.Consumer
	var delivered int64
	started := false
	if !root && active == nil && !isPlaylistPath(raw) && canStream(r) {
		send = func(data []byte, total int64) error {
			if !started {
				started = true
				s.streamed.Add(1)
				w.Header().Set("Cache-Control", "private, no-store")
				w.Header().Set("Content-Type", "video/mp2t")
				w.Header().Set("X-Prism-Cache", "STREAM")
				if total > 0 {
					w.Header().Set("Content-Length", strconv.FormatInt(total, 10))
					w.Header().Set("Accept-Ranges", "bytes")
					if r.Header.Get("Range") == "bytes=0-" {
						w.Header().Set("Content-Range", fmt.Sprintf("bytes 0-%d/%d", total-1, total))
						w.WriteHeader(http.StatusPartialContent)
					}
				}
			}
			n, err := w.Write(data)
			delivered += int64(n)
			if err == nil && delivered == int64(n) {
				if f, ok := w.(http.Flusher); ok {
					f.Flush()
				}
			}
			return err
		}
	}
	item, hit, err := s.fetchFor(r.Context(), raw, root || active != nil, send)
	if started {
		s.stats.RecordDelivery(user, ep.OutID, ip, delivered)
		if err != nil {
			panic(http.ErrAbortHandler)
		}
		return
	}
	if err != nil {
		s.logf("upstream [%s]: %v", ep.OutID, err)
		http.Error(w, "upstream unavailable", http.StatusBadGateway)
		return
	}
	if !playlist(item.Body) {
		ct := item.ContentType
		if ct == "" {
			ct = contentTypeForPath(raw)
		}
		w.Header().Set("Cache-Control", "private, no-store")
		w.Header().Set("Content-Type", ct)
		if hit {
			w.Header().Set("X-Prism-Cache", "HIT")
		} else {
			w.Header().Set("X-Prism-Cache", "MISS")
		}
		counter := &countWriter{ResponseWriter: w}
		http.ServeContent(counter, r, "", time.Time{}, bytes.NewReader(item.Body))
		s.stats.RecordDelivery(user, ep.OutID, ip, counter.n)
		return
	}
	base, err := url.Parse(item.FinalURL)
	if err != nil {
		http.Error(w, "invalid upstream URL", 502)
		return
	}
	body := string(item.Body)
	master := strings.Contains(body, "#EXT-X-STREAM-INF:")
	if master && ep.Profile != "auto" {
		if available := hls.Resolutions(body); len(available) > 0 && !available[ep.Profile] {
			http.Error(w, "rendition unavailable", 404)
			return
		}
	}
	tracked := false
	if !master && r.Method == http.MethodGet {
		body, tracked = s.track(raw, ep.OutID, item, body, base, true)
	}
	var segments []string
	filtered := hls.ProcessPlaylist(body, base, ep.Profile, func(ref string, parent *url.URL) string {
		u, err := parent.Parse(ref)
		if err != nil || (u.Scheme != "https" && u.Scheme != "http") {
			return ref
		}
		return s.link(tok, ep, u)
	})
	if filtered == "" {
		http.Error(w, "no compatible rendition", http.StatusNotFound)
		return
	}
	if r.Method == http.MethodGet && !strings.Contains(body, "#EXT-X-BYTERANGE:") && !strings.Contains(body, "#EXT-X-ENDLIST") {
		if master && ep.Profile != "auto" {
			for _, l := range strings.Split(filtered, "\n") {
				if strings.HasPrefix(l, "/") {
					id, _, _ := strings.Cut(path.Base(l), ".")
					s.extMu.RLock()
					ent, ok := s.extMap[id]
					s.extMu.RUnlock()
					if ok {
						s.warm(ent.rawURL, true)
					}
				}
			}
		} else if !master && !tracked {
			for _, l := range strings.Split(body, "\n") {
				l = strings.TrimSpace(l)
				if l != "" && !strings.HasPrefix(l, "#") {
					segments = append(segments, l)
				}
			}
			n := 1
			if s.live.delay >= 16*time.Second {
				n = 2
			}
			for i := len(segments) - 1; i >= 0 && n > 0; i-- {
				if u, err := base.Parse(segments[i]); err == nil && (u.Scheme == "https" || u.Scheme == "http") {
					s.warm(u.String(), false)
				}
				n--
			}
		}
	}
	counter := &countWriter{ResponseWriter: w}
	s.writeResponse(counter, r, 200, "application/vnd.apple.mpegurl", "no-store", hit, []byte(filtered))
	s.stats.RecordDelivery(user, ep.OutID, ip, counter.n)
}

type countWriter struct {
	http.ResponseWriter
	n int64
}

func (w *countWriter) Write(p []byte) (int, error) {
	n, err := w.ResponseWriter.Write(p)
	w.n += int64(n)
	return n, err
}

// Never queue speculative work behind other prefetches.
func (s *Server) warm(raw string, manifest bool) {
	select {
	case s.prefetch <- struct{}{}:
		go func() {
			defer func() { <-s.prefetch }()
			if _, hit, err := s.fetch(raw, manifest); !hit && err == nil {
				s.warmed.Add(1)
			}
		}()
	default:
	}
}

func (s *Server) fetch(raw string, manifest bool) (*cache.Item, bool, error) {
	return s.fetchFor(context.Background(), raw, manifest, nil)
}

func (s *Server) fetchFor(viewer context.Context, raw string, manifest bool, send cache.Consumer) (*cache.Item, bool, error) {
	manifest = manifest || isPlaylistPath(raw)
	key := raw
	if manifest {
		key = "playlist:" + raw
	}
	return s.cache.Load(viewer, key, func(progress *cache.Progress) (*cache.Item, error) {
		if send != nil {
			s.foreground.Add(1)
			defer s.foreground.Add(-1)
		}
		timeout := 12 * time.Second
		if manifest {
			timeout = 5 * time.Second
		}
		ctx, cancel := context.WithTimeout(context.Background(), timeout)
		defer cancel()
		var err error
		for attempt, backoff := range []time.Duration{200 * time.Millisecond, 500 * time.Millisecond, time.Second, 2 * time.Second, 0} {
			var it *cache.Item
			var transient bool
			attemptCtx := ctx
			if attempt == 0 {
				var finish context.CancelFunc
				first := timeout * 2 / 3
				if _, ok := s.cache.GetStale(key); ok {
					first = 2 * time.Second
					s.live.Lock()
					if t := s.live.streams[raw]; t != nil && t.failed {
						first = timeout * 2 / 3
					}
					s.live.Unlock()
				}
				attemptCtx, finish = context.WithTimeout(ctx, first)
				defer finish()
			}
			it, transient, err = s.download(attemptCtx, raw, manifest, progress)
			if err == nil {
				return it, nil
			}
			if !progress.Reset() || !transient {
				s.cache.Forget(key)
				break
			}
			if stale, ok := s.cache.GetStale(key); ok {
				s.stales.Add(1)
				return stale, nil
			}
			if deadline, _ := ctx.Deadline(); backoff == 0 || time.Until(deadline) <= backoff {
				break
			}
			time.Sleep(backoff)
			if ctx.Err() != nil {
				break
			}
			s.retries.Add(1)
		}
		s.failures.Add(1)
		return nil, err
	}, send)
}

func (s *Server) download(ctx context.Context, raw string, manifest bool, progress *cache.Progress) (*cache.Item, bool, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, raw, nil)
	if err != nil {
		return nil, false, errors.New("invalid URL")
	}
	req.Header.Set("User-Agent", s.opts.UserAgent)
	req.Header.Set("Accept", "*/*")
	resp, err := s.client.Do(req)
	if err != nil {
		return nil, true, fmt.Errorf("transport failure (%T)", err)
	}
	defer resp.Body.Close()
	if code := resp.StatusCode; code != http.StatusOK {
		return nil, code == 408 || code >= 500, upstreamStatus(code)
	}
	if resp.ContentLength > maxBodyBytes {
		return nil, false, errors.New("object exceeds 16 MiB")
	}
	ct := resp.Header.Get("Content-Type")
	if strings.HasPrefix(strings.ToLower(ct), "text/html") {
		return nil, true, errors.New("invalid upstream content")
	}
	data, err := readObject(resp.Body, resp.ContentLength, manifest, progress)
	s.stats.AddBytesIn(int64(len(data)))
	if len(data) > maxBodyBytes {
		return nil, false, errors.New("object exceeds 16 MiB")
	}
	if err != nil || len(data) == 0 {
		return nil, true, errors.New("incomplete response")
	}
	if manifest && !playlist(data) {
		return nil, true, errors.New("invalid upstream content")
	}
	ttl := ttlForPath(raw)
	var stale time.Time
	now := time.Now()
	if playlist(data) {
		if bytes.Contains(data, []byte("#EXT-X-STREAM-INF:")) {
			ttl = masterTTL
		} else {
			target := duration(data)
			ttl = min(mediaTTL, target/2)
			grace := min(target, 4*time.Second)
			if _, ok := parseWindow(string(data), resp.Request.URL); ok {
				grace = s.live.delay + mediaTTL
			}
			stale = now.Add(ttl + grace)
		}
	}
	return &cache.Item{
		Body: data, ContentType: ct, StatusCode: 200,
		FinalURL: resp.Request.URL.String(), ExpiresAt: now.Add(ttl), StaleUntil: stale,
	}, false, nil
}
