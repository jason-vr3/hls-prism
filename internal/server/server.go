package server

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"path"
	"strings"
	"sync"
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
	UserAgent        string
}

type extEntry struct {
	rawURL    string
	channelID string
	addedAt   time.Time
}

type Server struct {
	opts    Options
	store   *config.Store
	cache   *cache.MicroCache
	stats   *stats.Tracker
	client  *http.Client
	logf    func(string, ...any)

	extMu   sync.RWMutex
	extMap  map[string]extEntry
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
	return &Server{
		opts:   opts,
		store:  store,
		cache:  mc,
		stats:  tr,
		client: &http.Client{Transport: transport, Timeout: 20 * time.Second},
		logf:   log.Printf,
		extMap: make(map[string]extEntry),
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
			Stats     stats.Snapshot `json:"stats"`
			Cache     cache.Snapshot `json:"cache"`
			Channels  int            `json:"channels"`
			Endpoints int            `json:"endpoints"`
			Tokens    int            `json:"tokens"`
		}{
			Stats:     s.stats.Snapshot(),
			Cache:     s.cache.Stats(),
			Channels:  s.store.ChannelCount(),
			Endpoints: s.store.EndpointCount(),
			Tokens:    s.store.TokenCount(),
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
	//   /<token>/<outID>/<relPath...>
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
		s.serveM3U(w, r, tok, user)
		return
	}
	if len(parts) < 3 || parts[2] == "" {
		w.WriteHeader(http.StatusNotFound)
		return
	}

	outID := parts[1]
	relPath := parts[2]
	ep, ok := s.store.LookupEndpoint(outID)
	if !ok {
		w.WriteHeader(http.StatusNotFound)
		return
	}

	// Per-token concurrent connection guard
	if !s.stats.AcquireConn(user, s.opts.MaxConnsPerToken) {
		http.Error(w, "too many connections", http.StatusTooManyRequests)
		return
	}
	defer s.stats.ReleaseConn(user, s.opts.MaxConnsPerToken)

	clientIP := extractClientIP(r)

	if relPath == "index.m3u8" {
		s.serveMaster(w, r, tok, user, ep, clientIP)
		return
	}

	if strings.HasPrefix(relPath, "_ext/") {
		s.serveExternal(w, r, tok, user, ep, strings.TrimPrefix(relPath, "_ext/"), clientIP)
		return
	}

	s.serveRelative(w, r, tok, user, ep, relPath, clientIP)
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
	b.WriteString("#EXTM3U\n")
	for _, ep := range s.store.Endpoints() {
		label := ep.Channel.Name
		if len(ep.Channel.Profiles) > 1 || ep.Profile != "auto" {
			label = fmt.Sprintf("%s (%s)", ep.Channel.Name, ep.Profile)
		}
		fmt.Fprintf(&b, "#EXTINF:-1 group-title=\"%s\",%s\n", ep.Channel.Group, label)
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

func (s *Server) serveMaster(w http.ResponseWriter, r *http.Request, tok, user string, ep *config.StreamEndpoint, clientIP string) {
	cacheKey := "master:" + ep.Channel.ID
	item, hit, err := s.fetchCached(cacheKey, ep.Channel.URL, masterTTL)
	if err != nil {
		s.logf("upstream master error [%s]: %v", ep.OutID, err)
		http.Error(w, "upstream unavailable", http.StatusBadGateway)
		return
	}

	finalURL, err := url.Parse(item.FinalURL)
	if err != nil {
		finalURL = ep.Channel.BaseURL
	}
	rewriter := s.makeRewriter(tok, ep, finalURL)
	filtered := hls.ProcessPlaylist(string(item.Body), finalURL, ep.Profile, rewriter)
	body := []byte(filtered)

	s.writeResponse(w, r, http.StatusOK, "application/vnd.apple.mpegurl", "no-store", hit, body)
	s.stats.RecordDelivery(user, ep.OutID, clientIP, int64(len(body)))
}

func (s *Server) serveRelative(w http.ResponseWriter, r *http.Request, tok, user string, ep *config.StreamEndpoint, relPath, clientIP string) {
	cleaned := path.Clean("/" + relPath)
	if strings.Contains(cleaned, "..") {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	cleaned = strings.TrimPrefix(cleaned, "/")

	targetURL := *ep.Channel.BaseURL
	targetURL.Path = ep.Channel.BaseURL.Path + cleaned
	targetURL.RawQuery = r.URL.RawQuery

	isM3U8 := isPlaylistPath(cleaned)
	ttl := ttlForPath(cleaned)
	// Cache key omits token and omits -fhd so multiple users & 720p/1080p audio share 1 upstream fetch!
	cacheKey := "rel:" + ep.Channel.ID + ":" + cleaned
	if r.URL.RawQuery != "" {
		cacheKey += "?" + r.URL.RawQuery
	}

	item, hit, err := s.fetchCached(cacheKey, targetURL.String(), ttl)
	if err != nil {
		s.logf("upstream rel error [%s/%s]: %v", ep.OutID, cleaned, err)
		http.Error(w, "upstream unavailable", http.StatusBadGateway)
		return
	}

	if isM3U8 {
		finalURL, err := url.Parse(item.FinalURL)
		if err != nil {
			finalURL = &targetURL
		}
		rewriter := s.makeRewriter(tok, ep, finalURL)
		rewritten := hls.ProcessPlaylist(string(item.Body), finalURL, "auto", rewriter)
		body := []byte(rewritten)
		s.writeResponse(w, r, http.StatusOK, "application/vnd.apple.mpegurl", "no-store", hit, body)
		s.stats.RecordDelivery(user, ep.OutID, clientIP, int64(len(body)))
		return
	}

	ct := item.ContentType
	if ct == "" {
		ct = contentTypeForPath(cleaned)
	}
	s.writeResponse(w, r, http.StatusOK, ct, "public, max-age=30", hit, item.Body)
	s.stats.RecordDelivery(user, ep.OutID, clientIP, int64(len(item.Body)))
}

func (s *Server) serveExternal(w http.ResponseWriter, r *http.Request, tok, user string, ep *config.StreamEndpoint, extToken, clientIP string) {
	// Strip optional extension suffix (.key / .m3u8 / .ts) to get the 16-hex ID
	id := extToken
	if dot := strings.IndexByte(id, '.'); dot >= 0 {
		id = id[:dot]
	}
	s.extMu.RLock()
	ent, ok := s.extMap[id]
	s.extMu.RUnlock()
	if !ok || ent.channelID != ep.Channel.ID {
		w.WriteHeader(http.StatusNotFound)
		return
	}

	isM3U8 := isPlaylistPath(ent.rawURL)
	ttl := ttlForPath(ent.rawURL)
	cacheKey := "ext:" + id

	item, hit, err := s.fetchCached(cacheKey, ent.rawURL, ttl)
	if err != nil {
		s.logf("upstream ext error [%s]: %v", ep.OutID, err)
		http.Error(w, "upstream unavailable", http.StatusBadGateway)
		return
	}

	if isM3U8 {
		finalURL, _ := url.Parse(item.FinalURL)
		rewriter := s.makeRewriter(tok, ep, finalURL)
		rewritten := hls.ProcessPlaylist(string(item.Body), finalURL, "auto", rewriter)
		body := []byte(rewritten)
		s.writeResponse(w, r, http.StatusOK, "application/vnd.apple.mpegurl", "no-store", hit, body)
		s.stats.RecordDelivery(user, ep.OutID, clientIP, int64(len(body)))
		return
	}

	ct := item.ContentType
	if ct == "" {
		ct = contentTypeForPath(ent.rawURL)
	}
	s.writeResponse(w, r, http.StatusOK, ct, "public, max-age=30", hit, item.Body)
	s.stats.RecordDelivery(user, ep.OutID, clientIP, int64(len(item.Body)))
}

func (s *Server) fetchCached(cacheKey, rawURL string, ttl time.Duration) (*cache.Item, bool, error) {
	item, hit, err := s.cache.Do(cacheKey, func() (*cache.Item, error) {
		req, err := http.NewRequest(http.MethodGet, rawURL, nil)
		if err != nil {
			return nil, err
		}
		req.Header.Set("User-Agent", s.opts.UserAgent)
		req.Header.Set("Accept", "*/*")

		resp, err := s.client.Do(req)
		if err != nil {
			return nil, err
		}
		defer resp.Body.Close()

		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			return nil, fmt.Errorf("upstream status %d", resp.StatusCode)
		}
		body, err := io.ReadAll(io.LimitReader(resp.Body, maxBodyBytes))
		if err != nil {
			return nil, err
		}
		s.stats.AddBytesIn(int64(len(body)))

		finalURL := rawURL
		if resp.Request != nil && resp.Request.URL != nil {
			finalURL = resp.Request.URL.String()
		}
		return &cache.Item{
			Body:        body,
			ContentType: resp.Header.Get("Content-Type"),
			StatusCode:  resp.StatusCode,
			FinalURL:    finalURL,
			ExpiresAt:   time.Now().Add(ttl),
		}, nil
	})
	if err != nil {
		// Stale-on-error resilience if upstream blips briefly
		if stale, ok := s.cache.GetStale(cacheKey); ok {
			return stale, true, nil
		}
		return nil, false, err
	}
	return item, hit, nil
}

// makeRewriter turns upstream URIs into client-safe paths under /<tok>/<outID>/:
//   - If resolved URI is inside ep.Channel.BaseURL, returns clean relative path under /<tok>/<outID>/
//   - Otherwise (e.g. cross-domain AES-128 key or redirected CDN host), registers in extMap
//     and returns /<tok>/<outID>/_ext/<hash><ext>.
func (s *Server) makeRewriter(tok string, ep *config.StreamEndpoint, playlistURL *url.URL) hls.URIRewriter {
	base := ep.Channel.BaseURL
	return func(rawURI string, plURL *url.URL) string {
		if plURL == nil {
			plURL = playlistURL
		}
		ref, err := url.Parse(rawURI)
		if err != nil {
			return rawURI
		}
		resolved := plURL.ResolveReference(ref)
		if resolved.Scheme == base.Scheme &&
			strings.EqualFold(resolved.Host, base.Host) &&
			strings.HasPrefix(resolved.Path, base.Path) {
			rel := strings.TrimPrefix(resolved.Path, base.Path)
			if resolved.RawQuery != "" {
				rel += "?" + resolved.RawQuery
			}
			return fmt.Sprintf("/%s/%s/%s", tok, ep.OutID, rel)
		}
		// External host / outside base dir (e.g. AES-128 key on another subdomain)
		id := s.registerExternal(ep.Channel.ID, resolved.String())
		ext := safeExt(resolved.Path)
		return fmt.Sprintf("/%s/%s/_ext/%s%s", tok, ep.OutID, id, ext)
	}
}

func (s *Server) registerExternal(channelID, targetURL string) string {
	sum := sha256.Sum256([]byte(channelID + "|" + targetURL))
	id := hex.EncodeToString(sum[:8]) // 16 hex chars

	s.extMu.Lock()
	if len(s.extMap) >= maxExtMap {
		cutoff := time.Now().Add(-15 * time.Minute)
		for k, v := range s.extMap {
			if v.addedAt.Before(cutoff) {
				delete(s.extMap, k)
			}
		}
		if len(s.extMap) >= maxExtMap {
			// Hard reset oldest half if still full
			for k := range s.extMap {
				delete(s.extMap, k)
				if len(s.extMap) < maxExtMap/2 {
					break
				}
			}
		}
	}
	s.extMap[id] = extEntry{rawURL: targetURL, channelID: channelID, addedAt: time.Now()}
	s.extMu.Unlock()
	return id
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
