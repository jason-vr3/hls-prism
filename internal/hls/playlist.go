package hls

import (
	"net/url"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

var (
	reURI        = regexp.MustCompile(`URI="([^"]+)"`)
	reResolution = regexp.MustCompile(`RESOLUTION=(\d+)x(\d+)`)
	reBandwidth  = regexp.MustCompile(`[:,]BANDWIDTH=(\d+)`)
	reAudioGroup = regexp.MustCompile(`AUDIO="([^"]+)"`)
	reSubGroup   = regexp.MustCompile(`SUBTITLES="([^"]+)"`)
	reGroupID    = regexp.MustCompile(`GROUP-ID="([^"]+)"`)
	reMediaType  = regexp.MustCompile(`TYPE=([A-Z-]+)`)
)

// URIRewriter converts an upstream URI (relative or absolute) found inside a
// playlist into a client-safe URI served by hls-prism.
type URIRewriter func(rawURI string, playlistURL *url.URL) string

type variant struct {
	infLine    string
	uriLine    string
	height     int
	bandwidth  int
	audioGroup string
	subGroup   string
	origIndex  int
}

// ProcessPlaylist parses an RFC 8216 HLS playlist (master or media):
//   - If it is a Master Playlist and profile is "480p", "720p" or "1080p", filters
//     #EXT-X-STREAM-INF to keep only the matching quality variant plus its
//     referenced #EXT-X-MEDIA audio/subtitle tracks.
//   - If profile is "auto" or it is a Media Playlist, preserves all entries.
//   - Rewrites all URIs (segment lines, variant lines, and URI="..." attributes
//     in #EXT-X-KEY, #EXT-X-MAP, #EXT-X-MEDIA) through rewrite so clients never
//     hit upstream domains directly (including geo-blocked AES-128 keys).
func ProcessPlaylist(body string, playlistURL *url.URL, profile string, rewrite URIRewriter) string {
	rawLines := strings.Split(strings.ReplaceAll(body, "\r\n", "\n"), "\n")

	isMaster := false
	for _, l := range rawLines {
		if strings.HasPrefix(strings.TrimSpace(l), "#EXT-X-STREAM-INF:") {
			isMaster = true
			break
		}
	}

	if !isMaster || profile == "auto" {
		return rewriteAllLines(rawLines, playlistURL, rewrite)
	}

	var headers []string
	var mediaLines []string
	var variants []variant

	for i := 0; i < len(rawLines); i++ {
		line := strings.TrimSpace(rawLines[i])
		if line == "" {
			continue
		}
		if strings.HasPrefix(line, "#EXT-X-STREAM-INF:") {
			// Find next non-empty, non-comment URI line
			uri := ""
			for j := i + 1; j < len(rawLines); j++ {
				next := strings.TrimSpace(rawLines[j])
				if next == "" {
					continue
				}
				if strings.HasPrefix(next, "#") {
					break
				}
				uri = next
				i = j
				break
			}
			if uri == "" {
				continue
			}
			v := variant{
				infLine:   line,
				uriLine:   uri,
				origIndex: len(variants),
			}
			if m := reResolution.FindStringSubmatch(line); len(m) == 3 {
				v.height, _ = strconv.Atoi(m[2])
			}
			if m := reBandwidth.FindStringSubmatch(line); len(m) == 2 {
				v.bandwidth, _ = strconv.Atoi(m[1])
			}
			if m := reAudioGroup.FindStringSubmatch(line); len(m) == 2 {
				v.audioGroup = m[1]
			}
			if m := reSubGroup.FindStringSubmatch(line); len(m) == 2 {
				v.subGroup = m[1]
			}
			variants = append(variants, v)
		} else if strings.HasPrefix(line, "#EXT-X-MEDIA:") {
			mediaLines = append(mediaLines, line)
		} else if strings.HasPrefix(line, "#") {
			if !strings.HasPrefix(line, "#EXT-X-I-FRAME-STREAM-INF:") {
				headers = append(headers, line)
			}
		}
	}

	if len(variants) == 0 {
		return rewriteAllLines(rawLines, playlistURL, rewrite)
	}

	selected := selectVariant(variants, profile)
	if selected.uriLine == "" {
		return ""
	}

	var out []string
	for _, h := range headers {
		out = append(out, rewriteAttrURI(h, playlistURL, rewrite))
	}

	// Emit matching #EXT-X-MEDIA tracks (preserve all audio/subtitle tracks in selected group)
	for _, ml := range mediaLines {
		keep := true
		mt := ""
		gid := ""
		if m := reMediaType.FindStringSubmatch(ml); len(m) == 2 {
			mt = m[1]
		}
		if m := reGroupID.FindStringSubmatch(ml); len(m) == 2 {
			gid = m[1]
		}
		if mt == "AUDIO" && gid != "" && gid != selected.audioGroup {
			keep = false
		}
		if mt == "SUBTITLES" && gid != "" && gid != selected.subGroup {
			keep = false
		}
		if keep {
			out = append(out, rewriteAttrURI(ml, playlistURL, rewrite))
		}
	}

	out = append(out, selected.infLine)
	out = append(out, rewrite(selected.uriLine, playlistURL))

	return strings.Join(out, "\n") + "\n"
}

func selectVariant(variants []variant, profile string) variant {
	sorted := make([]variant, len(variants))
	copy(sorted, variants)
	sort.Slice(sorted, func(i, j int) bool {
		if sorted[i].height != sorted[j].height {
			return sorted[i].height < sorted[j].height
		}
		return sorted[i].bandwidth < sorted[j].bandwidth
	})

	limit := map[string]int{"480p": 480, "720p": 720, "1080p": 1080}[profile]
	for i := len(sorted)-1; i >= 0; i-- {
		if sorted[i].height == limit {
			return sorted[i]
		}
	}
	// Without resolution metadata, use the lowest advertised bandwidth.
	if sorted[len(sorted)-1].height == 0 {
		return sorted[0]
	}
	return variant{}
}

func rewriteAllLines(rawLines []string, playlistURL *url.URL, rewrite URIRewriter) string {
	out := make([]string, 0, len(rawLines))
	for _, raw := range rawLines {
		line := strings.TrimSpace(raw)
		if line == "" {
			continue
		}
		if strings.HasPrefix(line, "#") {
			out = append(out, rewriteAttrURI(line, playlistURL, rewrite))
		} else {
			out = append(out, rewrite(line, playlistURL))
		}
	}
	return strings.Join(out, "\n") + "\n"
}

func rewriteAttrURI(line string, playlistURL *url.URL, rewrite URIRewriter) string {
	if !strings.Contains(line, `URI="`) {
		return line
	}
	return reURI.ReplaceAllStringFunc(line, func(match string) string {
		sub := reURI.FindStringSubmatch(match)
		if len(sub) != 2 {
			return match
		}
		return `URI="` + rewrite(sub[1], playlistURL) + `"`
	})
}

func Resolutions(body string) map[string]bool {
	out := make(map[string]bool)
	for _, line := range strings.Split(body,"\n") {
		if strings.HasPrefix(strings.TrimSpace(line),"#EXT-X-STREAM-INF:") {
			if m := reResolution.FindStringSubmatch(line); len(m)==3 {
				out[m[2]+"p"] = true
			}
		}
	}
	return out
}
