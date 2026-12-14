package cache

import (
	"container/list"
	"sync"
	"sync/atomic"
	"time"
)

// Item is a cached HTTP response payload stored purely in RAM.
type Item struct {
	Body        []byte
	ContentType string
	StatusCode  int
	FinalURL    string
	ExpiresAt   time.Time
	StaleUntil  time.Time
}

type entry struct {
	key  string
	item *Item
	size int64
}

type flight struct {
	done chan struct{}
	item *Item
	err  error
}

// MicroCache is a bounded, thread-safe in-memory LRU+TTL cache with singleflight
// request coalescing so multiple concurrent viewers trigger only 1 upstream fetch.
type MicroCache struct {
	mu       sync.Mutex
	maxBytes int64
	curBytes int64
	ll       *list.List
	items    map[string]*list.Element

	flightMu sync.Mutex
	flights  map[string]*flight

	hits   atomic.Int64
	misses atomic.Int64
}

func New(maxBytes int64) *MicroCache {
	if maxBytes < 4*1024*1024 {
		maxBytes = 4 * 1024 * 1024
	}
	return &MicroCache{
		maxBytes: maxBytes,
		ll:       list.New(),
		items:    make(map[string]*list.Element),
		flights:  make(map[string]*flight),
	}
}

// Fresh checks residency without altering LRU ordering or viewer statistics.
func (c *MicroCache) Fresh(key string) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	el := c.items[key]
	return el != nil && time.Now().Before(el.Value.(*entry).item.ExpiresAt)
}

func (c *MicroCache) Forget(key string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if el := c.items[key]; el != nil {
		c.removeElement(el)
	}
}

// Get returns a fresh cached item if present.
func (c *MicroCache) Get(key string) (*Item, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if el, ok := c.items[key]; ok {
		ent := el.Value.(*entry)
		if time.Now().Before(ent.item.ExpiresAt) {
			c.ll.MoveToFront(el)
			c.hits.Add(1)
			return ent.item, true
		}
		if !time.Now().Before(ent.item.StaleUntil) {
			c.removeElement(el)
		}
	}
	return nil, false
}

// GetStale returns an item even if expired (for stale-on-error resilience).
func (c *MicroCache) GetStale(key string) (*Item, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if el, ok := c.items[key]; ok {
		item := el.Value.(*entry).item
		if time.Now().Before(item.StaleUntil) {
			return item, true
		}
	}
	return nil, false
}

// Set stores an item in RAM, evicting oldest entries if over maxBytes.
func (c *MicroCache) Set(key string, item *Item) {
	if item == nil || len(item.Body) == 0 {
		return
	}
	size := int64(len(item.Body)) + int64(len(key)) + 128
	if size > c.maxBytes/2 {
		// Never let a single oversized object evict half the cache.
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if el, ok := c.items[key]; ok {
		c.removeElement(el)
	}
	ent := &entry{key: key, item: item, size: size}
	el := c.ll.PushFront(ent)
	c.items[key] = el
	c.curBytes += size
	for c.curBytes > c.maxBytes {
		back := c.ll.Back()
		if back == nil {
			break
		}
		c.removeElement(back)
	}
}

func (c *MicroCache) removeElement(el *list.Element) {
	c.ll.Remove(el)
	ent := el.Value.(*entry)
	delete(c.items, ent.key)
	c.curBytes -= ent.size
}

// Do returns the cached item or coalesces concurrent misses for the same key into
// a single loader invocation (singleflight). Returns (item, cacheHit, err).
func (c *MicroCache) Do(key string, loader func() (*Item, error)) (*Item, bool, error) {
	if item, ok := c.Get(key); ok {
		return item, true, nil
	}

	c.flightMu.Lock()
	if fl, ok := c.flights[key]; ok {
		c.flightMu.Unlock()
		<-fl.done
		if fl.err == nil && fl.item != nil {
			c.hits.Add(1)
			return fl.item, true, nil
		}
		return fl.item, false, fl.err
	}
	if item, ok := c.Get(key); ok {
		c.flightMu.Unlock()
		return item, true, nil
	}
	fl := &flight{done: make(chan struct{})}
	c.flights[key] = fl
	c.flightMu.Unlock()

	c.misses.Add(1)
	item, err := loader()
	if err == nil && item != nil && time.Now().Before(item.ExpiresAt) {
		c.Set(key, item)
	}
	fl.item = item
	fl.err = err

	c.flightMu.Lock()
	delete(c.flights, key)
	close(fl.done)
	c.flightMu.Unlock()

	return item, false, err
}

// PurgeExpired sweeps expired entries periodically to keep RAM tidy when idle.
func (c *MicroCache) StartJanitor(interval time.Duration, stop <-chan struct{}) {
	ticker := time.NewTicker(interval)
	go func() {
		defer ticker.Stop()
		for {
			select {
			case <-stop:
				return
			case <-ticker.C:
				now := time.Now()
				c.mu.Lock()
				for el := c.ll.Back(); el != nil; {
					prev := el.Prev()
					ent := el.Value.(*entry)
					if now.After(ent.item.ExpiresAt) && now.After(ent.item.StaleUntil) {
						c.removeElement(el)
					}
					el = prev
				}
				c.mu.Unlock()
			}
		}
	}()
}

// Snapshot returns current cache telemetry.
type Snapshot struct {
	Entries int     `json:"entries"`
	UsedMB  float64 `json:"used_mb"`
	MaxMB   float64 `json:"max_mb"`
	Hits    int64   `json:"hits"`
	Misses  int64   `json:"misses"`
	HitRate float64 `json:"hit_rate"`
}

func (c *MicroCache) Stats() Snapshot {
	c.mu.Lock()
	entries := len(c.items)
	used := c.curBytes
	maxB := c.maxBytes
	c.mu.Unlock()

	h := c.hits.Load()
	m := c.misses.Load()
	rate := 0.0
	if h+m > 0 {
		rate = float64(h) * 100.0 / float64(h+m)
	}
	return Snapshot{
		Entries: entries,
		UsedMB:  float64(used) / (1024 * 1024),
		MaxMB:   float64(maxB) / (1024 * 1024),
		Hits:    h,
		Misses:  m,
		HitRate: rate,
	}
}
