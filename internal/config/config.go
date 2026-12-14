package config

import (
	"bufio"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"
)

var (
	validChannelID = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,31}$`)
	validToken     = regexp.MustCompile(`^[A-Za-z0-9_-]{8,64}$`)
	validUserName  = regexp.MustCompile(`^[A-Za-z0-9_\-\p{Han}]{1,32}$`)
)

// Channel represents a single upstream HLS source defined in channels.conf.
type Channel struct {
	Guide    TVGuide
	EPG      string
	ID       string
	Name     string
	Group    string
	URL      string
	BaseURL  *url.URL
	Profiles []string // e.g. ["720p", "1080p"] or ["auto"]
}

// StreamEndpoint represents one exposed output stream (e.g. ch76 -> 720p, ch76-fhd -> 1080p).
type StreamEndpoint struct {
	OutID   string // e.g. "ch76", "ch76-fhd", "ch76-auto"
	Profile string // "720p", "1080p", "auto"
	Channel *Channel
}

// Store holds hot-reloadable channels and tokens.
type Store struct {
	mu           sync.RWMutex
	channelsPath string
	tokensDir    string

	channels  []*Channel
	endpoints map[string]*StreamEndpoint // outID -> endpoint
	epOrder   []string                   // stable ordering for playlists/menus
	tokens    map[string]string          // token -> username
	users     map[string]string          // username -> token

	lastSig  string
	reloadMu sync.Mutex
	custom   map[string][]*StreamEndpoint
}

func NewStore(channelsPath, tokensDir string) (*Store, error) {
	s := &Store{
		channelsPath: channelsPath,
		tokensDir:    tokensDir,
		endpoints:    make(map[string]*StreamEndpoint),
		tokens:       make(map[string]string),
		users:        make(map[string]string),
	}
	if err := s.Reload(); err != nil {
		return nil, err
	}
	return s, nil
}

// ValidateUserName checks whether a token username is safe (prevents path traversal).
func ValidateUserName(name string) bool {
	if name == "" || strings.Contains(name, "..") || strings.ContainsAny(name, `/\`) {
		return false
	}
	return validUserName.MatchString(name)
}

// ValidateToken checks whether a custom token is URL-safe and sufficiently strong.
func ValidateToken(tok string) bool {
	return validToken.MatchString(tok)
}

// EnsureMainToken creates tokens/main.txt if no tokens exist yet.
func EnsureMainToken(tokensDir string) (string, bool, error) {
	if err := os.MkdirAll(tokensDir, 0o700); err != nil {
		return "", false, err
	}
	entries, err := os.ReadDir(tokensDir)
	if err != nil {
		return "", false, err
	}
	for _, e := range entries {
		if !e.IsDir() && strings.HasSuffix(e.Name(), ".txt") {
			if e.Name() == "main.txt" {
				b, _ := os.ReadFile(filepath.Join(tokensDir, e.Name()))
				return strings.TrimSpace(string(b)), false, nil
			}
			return "", false, nil
		}
	}
	tok, err := GenerateToken()
	if err != nil {
		return "", false, err
	}
	p := filepath.Join(tokensDir, "main.txt")
	if err := os.WriteFile(p, []byte(tok+"\n"), 0o600); err != nil {
		return "", false, err
	}
	return tok, true, nil
}

// GenerateToken returns a 24-character hex token (96 bits of entropy).
func GenerateToken() (string, error) {
	b := make([]byte, 12)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return hex.EncodeToString(b), nil
}

// Reload reads channels.conf and tokens/*.txt atomically.
func (s *Store) Reload() error {
	s.reloadMu.Lock()
	defer s.reloadMu.Unlock()
	sig := s.computeSig()
	channels, endpoints, epOrder, err := parseChannelsFile(s.channelsPath)
	if err != nil {
		return err
	}
	tokens, users, err := parseTokensDir(s.tokensDir)
	if err != nil {
		return err
	}

	custom := make(map[string][]*StreamEndpoint)
	for user := range users {
		data, err := os.ReadFile(filepath.Join(s.tokensDir, user+".profiles"))
		if os.IsNotExist(err) {
			continue
		}
		if err != nil {
			return err
		}
		seen := make(map[string]bool)
		profiles := strings.Split(strings.TrimSpace(string(data)), ",")
		suffixes := map[string]string{"480p": "-sd", "720p": "", "1080p": "-fhd"}
		for _, p := range profiles {
			_, ok := suffixes[p]
			if !ok || seen[p] {
				return fmt.Errorf("invalid profile for %s: %q", user, p)
			}
			seen[p] = true
		}
		for _, ch := range channels {
			for _, p := range profiles {
				suffix := suffixes[p]
				id := ch.ID + suffix
				if ep := endpoints[id]; ep != nil && (ep.Channel != ch || ep.Profile != p) {
					return fmt.Errorf("duplicate output ID %s", id)
				}
				custom[user] = append(custom[user], &StreamEndpoint{OutID: id, Profile: p, Channel: ch})
			}
		}
	}
	s.mu.Lock()
	s.custom = custom
	s.channels = channels
	s.endpoints = endpoints
	s.epOrder = epOrder
	s.tokens = tokens
	s.users = users
	s.lastSig = sig
	s.mu.Unlock()
	return nil
}

// StartWatcher polls mtime/size changes every interval and hot-reloads automatically.
func (s *Store) StartWatcher(interval time.Duration, stop <-chan struct{}, logf func(string, ...any)) {
	ticker := time.NewTicker(interval)
	go func() {
		defer ticker.Stop()
		for {
			select {
			case <-stop:
				return
			case <-ticker.C:
				sig := s.computeSig()
				s.mu.RLock()
				changed := sig != s.lastSig
				s.mu.RUnlock()
				if changed {
					if err := s.Reload(); err != nil {
						logf("hot-reload failed: %v", err)
					} else {
						logf("hot-reloaded config (%d channels, %d endpoints, %d tokens)",
							s.ChannelCount(), s.EndpointCount(), s.TokenCount())
					}
				}
			}
		}
	}()
}

func (s *Store) computeSig() string {
	var b strings.Builder
	if fi, err := os.Stat(s.channelsPath); err == nil {
		fmt.Fprintf(&b, "c:%d:%d;", fi.ModTime().UnixNano(), fi.Size())
	}
	if entries, err := os.ReadDir(s.tokensDir); err == nil {
		names := make([]string, 0, len(entries))
		for _, e := range entries {
			if !e.IsDir() && (strings.HasSuffix(e.Name(), ".txt") || strings.HasSuffix(e.Name(), ".profiles")) {
				names = append(names, e.Name())
			}
		}
		sort.Strings(names)
		for _, n := range names {
			if fi, err := os.Stat(filepath.Join(s.tokensDir, n)); err == nil {
				fmt.Fprintf(&b, "t:%s:%d:%d;", n, fi.ModTime().UnixNano(), fi.Size())
			}
		}
	}
	return b.String()
}

func (s *Store) LookupToken(tok string) (string, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	u, ok := s.tokens[tok]
	return u, ok
}

// UserEndpoints returns an immutable snapshot. Overrides replace channel defaults.
func (s *Store) UserEndpoints(user string) []*StreamEndpoint {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if eps, ok := s.custom[user]; ok {
		return eps
	}
	out := make([]*StreamEndpoint, 0, len(s.epOrder))
	for _, id := range s.epOrder {
		out = append(out, s.endpoints[id])
	}
	return out
}

func (s *Store) UserEndpoint(user, id string) (*StreamEndpoint, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if eps, ok := s.custom[user]; ok {
		for _, ep := range eps {
			if ep.OutID == id {
				return ep, true
			}
		}
		return nil, false
	}
	ep, ok := s.endpoints[id]
	return ep, ok
}

func (s *Store) LookupEndpoint(outID string) (*StreamEndpoint, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	ep, ok := s.endpoints[outID]
	return ep, ok
}

func (s *Store) Endpoints() []*StreamEndpoint {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]*StreamEndpoint, 0, len(s.epOrder))
	for _, id := range s.epOrder {
		if ep, ok := s.endpoints[id]; ok {
			out = append(out, ep)
		}
	}
	return out
}

func (s *Store) Channels() []*Channel {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]*Channel, len(s.channels))
	copy(out, s.channels)
	return out
}

func (s *Store) ChannelCount() int {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return len(s.channels)
}

func (s *Store) EndpointCount() int {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return len(s.endpoints)
}

func (s *Store) TokenCount() int {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return len(s.tokens)
}

func (s *Store) Users() map[string]string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make(map[string]string, len(s.users))
	for k, v := range s.users {
		out[k] = v
	}
	return out
}

// parseChannelsFile reads pipe-separated lines:
//
//	id|name|url                       (defaults: group="Live", profiles="720p,1080p")
//	id|name|group|url                 (defaults: profiles="720p,1080p")
//	id|name|group|url|720p,1080p      (full 5-column format)
func parseChannelsFile(path string) ([]*Channel, map[string]*StreamEndpoint, []string, error) {
	f, err := os.Open(path)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, map[string]*StreamEndpoint{}, nil, nil
		}
		return nil, nil, nil, err
	}
	defer f.Close()

	var channels []*Channel
	endpoints := make(map[string]*StreamEndpoint)
	var epOrder []string

	sc := bufio.NewScanner(f)
	var epg string
	lineNo := 0
	for sc.Scan() {
		lineNo++
		line := strings.TrimSpace(sc.Text())
		if strings.HasPrefix(line, "#EXTM3U") {
			epg, err = readEPG(line)
			if err != nil {
				return nil, nil, nil, err
			}
		}
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		parts := strings.Split(line, "|")
		for i := range parts {
			parts[i] = strings.TrimSpace(parts[i])
		}
		var cid, name, group, rawURL, profStr string
		switch {
		case len(parts) >= 5:
			cid, name, group, rawURL, profStr = parts[0], parts[1], parts[2], parts[3], parts[4]
		case len(parts) == 4:
			cid, name, group, rawURL = parts[0], parts[1], parts[2], parts[3]
			profStr = "720p,1080p"
		case len(parts) == 3:
			cid, name, rawURL = parts[0], parts[1], parts[2]
			group = "Live"
			profStr = "720p,1080p"
		default:
			continue
		}
		if !validChannelID.MatchString(cid) {
			continue
		}
		u, err := url.Parse(rawURL)
		if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
			continue
		}
		if group == "" {
			group = "Live"
		}
		var profiles []string
		for _, p := range strings.Split(profStr, ",") {
			p = strings.ToLower(strings.TrimSpace(p))
			switch p {
			case "480p", "720p", "1080p", "auto":
				profiles = append(profiles, p)
			}
		}
		if len(profiles) == 0 {
			profiles = []string{"720p", "1080p"}
		}

		// Compute base directory URL (up to last '/')
		base := *u
		if idx := strings.LastIndex(base.Path, "/"); idx >= 0 {
			base.Path = base.Path[:idx+1]
		} else {
			base.Path = "/"
		}
		base.RawQuery = ""
		base.Fragment = ""

		ch := &Channel{
			ID:       cid,
			Name:     name,
			Group:    group,
			URL:      rawURL,
			BaseURL:  &base,
			Profiles: profiles,
		}
		ch.EPG = epg
		if len(parts) == 6 {
			a, e := attributes(parts[5])
			if e != nil {
				return nil, nil, nil, e
			}
			ch.Guide = guide(a)
		}
		channels = append(channels, ch)

		for _, prof := range profiles {
			var outID string
			switch prof {
			case "480p":
				outID = cid + "-sd"
			case "720p":
				outID = cid
			case "1080p":
				outID = cid + "-fhd"
			case "auto":
				outID = cid + "-auto"
			}
			if _, dup := endpoints[outID]; dup {
				continue
			}
			endpoints[outID] = &StreamEndpoint{
				OutID:   outID,
				Profile: prof,
				Channel: ch,
			}
			epOrder = append(epOrder, outID)
		}
	}
	return channels, endpoints, epOrder, sc.Err()
}

func parseTokensDir(dir string) (map[string]string, map[string]string, error) {
	tokens := make(map[string]string)
	users := make(map[string]string)
	entries, err := os.ReadDir(dir)
	if err != nil {
		if os.IsNotExist(err) {
			return tokens, users, nil
		}
		return nil, nil, err
	}
	for _, e := range entries {
		if e.IsDir() || !strings.HasSuffix(e.Name(), ".txt") {
			continue
		}
		user := strings.TrimSuffix(e.Name(), ".txt")
		if !ValidateUserName(user) {
			continue
		}
		b, err := os.ReadFile(filepath.Join(dir, e.Name()))
		if err != nil {
			continue
		}
		tok := strings.TrimSpace(string(b))
		if !validToken.MatchString(tok) {
			continue
		}
		tokens[tok] = user
		users[user] = tok
	}
	return tokens, users, nil
}
