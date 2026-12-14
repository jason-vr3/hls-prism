package server

import (
	"bytes"
	"io"
	"net/http"
	"slices"

	"github.com/jason-vr3/hls-prism/internal/cache"
)

func canStream(r *http.Request) bool {
	if r.Method != http.MethodGet {
		return false
	}
	for _, name := range []string{"If-Range", "If-Match", "If-None-Match", "If-Unmodified-Since", "If-Modified-Since"} {
		if r.Header.Get(name) != "" {
			return false
		}
	}
	h := r.Header.Get("Range")
	return h == "" || h == "bytes=0-"
}

// Only progressively forward ordinary MPEG-TS with validated sync bytes.
// Encrypted payloads, keys, maps and playlists keep the buffered path.
func readObject(body io.Reader, length int64, manifest bool, p *cache.Progress) ([]byte, error) {
	r := io.LimitReader(body, maxBodyBytes+1)
	if manifest || (length >= 0 && length < 64<<10) {
		return io.ReadAll(r)
	}
	const chunk = 16 << 10
	prefix, err := io.ReadAll(io.LimitReader(r, 188*3))
	if err != nil || len(prefix) < 188*3 {
		return prefix, err
	}
	if prefix[0] != 0x47 || prefix[188] != 0x47 || prefix[376] != 0x47 {
		return io.ReadAll(io.MultiReader(bytes.NewReader(prefix), r))
	}
	data := make([]byte, len(prefix), max(chunk, int(length)))
	copy(data, prefix)
	for {
		if length >= 0 && int64(len(data)) == length {
			return data, nil
		}
		if cap(data) == len(data) {
			data = slices.Grow(data, chunk)
		}
		start := len(data)
		n, err := r.Read(data[start:min(cap(data), start+chunk)])
		data = data[:start+n]
		if len(data) > maxBodyBytes {
			return data, nil
		}
		if n > 0 {
			p.Publish(data, length)
		}
		if err != nil {
			if err == io.EOF {
				if length >= 0 && int64(len(data)) != length {
					return data, io.ErrUnexpectedEOF
				}
				return data, nil
			}
			return data, err
		}
	}
}
