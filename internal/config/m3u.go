package config

import (
	"fmt"
	"io"
	"net/url"
	"regexp"
	"strings"
	"unicode"
)

// Store only display metadata. Never carry arbitrary player directives or
// upstream request headers through to subscriber playlists.
type TVGuide struct{ ID, Name, Logo string }

var attrPattern = regexp.MustCompile(`(?:^|[ \t]+)([a-zA-Z0-9_-]+)[ \t]*=[ \t]*(?:"([^"]*)"|([^ \t"]+))`)

func attributes(s string) (map[string]string, error) {
	attrs := make(map[string]string)
	for _, m := range attrPattern.FindAllStringSubmatch(s, -1) {
		k, v := strings.ToLower(m[1]), m[2]+m[3]
		switch k {
		case "tvg-id", "tvg-name", "tvg-logo", "group-title", "x-tvg-url", "url-tvg":
		default:
			continue
		}
		if strings.ContainsAny(v, "|\"") || strings.IndexFunc(v, unicode.IsControl) >= 0 {
			return nil, fmt.Errorf("无效的 %s 属性", k)
		}
		attrs[k] = v
	}
	return attrs, nil
}

func guide(attrs map[string]string) TVGuide {
	return TVGuide{attrs["tvg-id"], attrs["tvg-name"], attrs["tvg-logo"]}
}

func (g TVGuide) String() string {
	var fields []string
	for _, a := range [][2]string{{"tvg-id", g.ID}, {"tvg-name", g.Name}, {"tvg-logo", g.Logo}} {
		if a[1] != "" {
			fields = append(fields, a[0]+`="`+a[1]+`"`)
		}
	}
	return strings.Join(fields, " ")
}

func readEPG(line string) (string, error) {
	a, err := attributes(line)
	if err != nil {
		return "", err
	}
	value := a["x-tvg-url"]
	if value == "" {
		value = a["url-tvg"]
	}
	if value != "" {
		for _, raw := range strings.Split(value, ",") {
			u, e := url.Parse(strings.TrimSpace(raw))
			if e != nil || u.Hostname() == "" || (u.Scheme != "http" && u.Scheme != "https") {
				return "", fmt.Errorf("无效的 EPG 地址")
			}
		}
	}
	return value, nil
}

func parseTrack(line string) (TVGuide, string, string, error) {
	quoted := false
	for i, r := range line {
		if r == '"' {
			quoted = !quoted
		}
		if r == ',' && !quoted {
			a, err := attributes(line[:i])
			if err != nil {
				return TVGuide{}, "", "", err
			}
			title := strings.TrimSpace(line[i+1:])
			if title == "" {
				title = a["tvg-name"]
			}
			return guide(a), title, a["group-title"], nil
		}
	}
	return TVGuide{}, "", "", fmt.Errorf("EXTINF 缺少分隔符或引号未闭合")
}

// TrackTitle reads the display label after the first unquoted comma.
func TrackTitle(line string) string {
	_, title, _, _ := parseTrack(line)
	return title
}

func header(epg string) string {
	if epg == "" {
		return "#EXTM3U"
	}
	return `#EXTM3U x-tvg-url="` + epg + `"`
}

func PlaylistHeader(eps []*StreamEndpoint) string {
	if len(eps) == 0 {
		return header("")
	}
	return header(eps[0].Channel.EPG)
}

func (c *Channel) Info(label string) string {
	meta := c.Guide.String()
	if meta != "" {
		meta += " "
	}
	return fmt.Sprintf(`#EXTINF:-1 %sgroup-title="%s",%s`, meta, c.Group, label)
}

// Export original URLs once per source, without user tokens or profile suffixes.
func ExportM3U(path string, w io.Writer) error {
	channels, _, _, err := parseChannelsFile(path)
	if err != nil {
		return err
	}
	if len(channels) == 0 {
		return fmt.Errorf("没有可导出的频道")
	}
	if _, err = fmt.Fprintln(w, header(channels[0].EPG)); err != nil {
		return err
	}
	for _, ch := range channels {
		if ch.Guide.ID == "" {
			ch.Guide.ID = ch.ID
		}
		if _, err = fmt.Fprintf(w, "%s\n%s\n", ch.Info(ch.Name), ch.URL); err != nil {
			return err
		}
	}
	return nil
}
