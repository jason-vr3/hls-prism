package config

import (
	"bufio"
	"bytes"
	"fmt"
	"io"
	"net/url"
	"os"
	"strings"
	"unicode"
	"unicode/utf8"
)

type importedChannel struct {
	id, name, group, address, profiles string
	meta                               TVGuide
}

func parseImportLine(line, name, group string) (importedChannel, error) {
	c := importedChannel{name: name, group: group, address: line}
	if strings.Contains(line, "|") {
		parts := strings.Split(line, "|")
		for i := range parts {
			parts[i] = strings.TrimSpace(parts[i])
		}
		if len(parts) < 3 || len(parts) > 6 || !validChannelID.MatchString(parts[0]) {
			return c, fmt.Errorf("频道配置格式或 ID 无效")
		}
		c.id, c.name, c.address = parts[0], parts[1], parts[2]
		if len(parts) >= 4 {
			c.group, c.address = parts[2], parts[3]
		}
		if len(parts) == 6 {
			a, e := attributes(parts[5])
			if e != nil {
				return c, e
			}
			c.meta = guide(a)
		}
		if len(parts) >= 5 {
			c.profiles = parts[4]
			for _, p := range strings.Split(c.profiles, ",") {
				switch p {
				case "480p", "720p", "1080p", "auto":
				default:
					return c, fmt.Errorf("清晰度无效")
				}
			}
		}
	} else if !strings.HasPrefix(line, "http://") && !strings.HasPrefix(line, "https://") {
		var ok bool
		c.name, c.address, ok = strings.Cut(line, ",")
		if !ok {
			return c, fmt.Errorf("需要 名称,地址 或 HTTP(S) 地址")
		}
	}
	c.address = strings.TrimSpace(c.address)
	u, err := url.Parse(c.address)
	if err != nil || u.Hostname() == "" || (u.Scheme != "http" && u.Scheme != "https") || strings.ContainsAny(c.address, " \t\r\n|") {
		return c, fmt.Errorf("无效的 HTTP(S) 地址")
	}
	c.name = strings.TrimSpace(c.name)
	if c.name == "" {
		c.name = u.Hostname()
	}
	c.group = strings.TrimSpace(c.group)
	if c.group == "" {
		c.group = "Live"
	}
	if strings.ContainsAny(c.name+c.group, "|\"") || strings.IndexFunc(c.name+c.group, unicode.IsControl) >= 0 {
		return c, fmt.Errorf("频道名或分组包含非法字符")
	}
	return c, nil
}

// ImportChannels prepares a candidate only. The menu commits it after review.
func ImportChannels(path, mode string, input io.Reader, output, preview io.Writer) error {
	if mode != "append" && mode != "merge" && mode != "replace" {
		return fmt.Errorf("无效的导入模式")
	}
	old, err := os.ReadFile(path)
	if err != nil && !os.IsNotExist(err) {
		return err
	}
	lines := []string{}
	ids := map[string]int{}
	urls := map[string]string{}
	names := map[string]string{}
	saved := map[string]importedChannel{}
	byGuide := map[string]string{}
	var epg string
	if len(old) > 0 {
		lines = strings.Split(strings.TrimSuffix(string(old), "\n"), "\n")
		for i, line := range lines {
			line = strings.TrimSpace(line)
			if strings.HasPrefix(line, "#EXTM3U") {
				epg, err = readEPG(line)
				if err != nil {
					return err
				}
				lines[i] = ""
			}
			if line == "" || strings.HasPrefix(line, "#") {
				continue
			}
			c, err := parseImportLine(line, "", "")
			if err != nil || c.id == "" {
				return fmt.Errorf("请先检查现有配置第 %d 行", i+1)
			}
			if _, ok := ids[c.id]; ok {
				return fmt.Errorf("现有频道 ID 重复: %s", c.id)
			}
			saved[c.id] = c
			if key := c.meta.ID; key != "" {
				if byGuide[key] != "" {
					byGuide[key] = "-"
				} else {
					byGuide[key] = c.id
				}
			}
			ids[c.id] = i
			urls[c.address] = c.id
			key := c.group + "\n" + c.name
			if _, ok := names[key]; ok {
				names[key] = "-"
			} else {
				names[key] = c.id
			}
		}
	}
	if mode == "replace" {
		lines = nil
		epg = ""
	}
	const limit = 4 << 20
	data, err := io.ReadAll(io.LimitReader(input, limit+1))
	if err != nil || len(data) > limit || !utf8.Valid(data) {
		return fmt.Errorf("请提供 4 MiB 以内的 UTF-8 清单")
	}
	data = bytes.TrimPrefix(data, []byte("\xef\xbb\xbf"))
	// EPG identifiers can be shared across multiple feeds. Only unique IDs
	// may identify a channel independently of its address or display name.
	frequency := map[string]int{}
	scanner := bufio.NewScanner(bytes.NewReader(data))
	for scanner.Scan() {
		if line := strings.TrimSpace(scanner.Text()); strings.HasPrefix(line, "#EXTINF:") {
			meta, _, _, e := parseTrack(line)
			if e != nil {
				return e
			}
			frequency[meta.ID]++
		}
	}
	if err := scanner.Err(); err != nil {
		return err
	}
	scanner = bufio.NewScanner(bytes.NewReader(data))
	var meta TVGuide
	pending := false
	group, name, trackGroup := "Live", "", ""
	seen := map[string]bool{}
	touched := map[string]bool{}
	next, count, skipped := 1, 0, 0
	for n := 1; scanner.Scan(); n++ {
		line := strings.TrimSpace(scanner.Text())
		switch {
		case line == "":
			continue
		case strings.HasPrefix(line, "#EXT-X-"):
			return fmt.Errorf("检测到 HLS 播放清单，请用单频道添加其地址")
		case strings.HasPrefix(line, "#EXTM3U"):
			value, e := readEPG(line)
			if e != nil {
				return e
			}
			if value != "" && (mode != "append" || epg == "") {
				epg = value
			}
			continue
		case strings.HasPrefix(line, "#EXTINF:"):
			if pending {
				return fmt.Errorf("第 %d 行之前缺少频道地址", n)
			}
			meta, name, trackGroup, err = parseTrack(line)
			if err != nil {
				return fmt.Errorf("第 %d 行: %w", n, err)
			}
			pending = true
			continue
		case strings.HasPrefix(line, "#"):
			continue
		case strings.HasSuffix(line, ",#genre#"):
			group = strings.TrimSpace(strings.TrimSuffix(line, ",#genre#"))
			continue
		}
		if trackGroup == "" {
			trackGroup = group
		}
		if pending && !strings.HasPrefix(line, "https://") && !strings.HasPrefix(line, "http://") {
			return fmt.Errorf("第 %d 行需要 HTTP(S) 直链", n)
		}
		c, err := parseImportLine(line, name, trackGroup)
		if pending {
			c.meta = meta
			pending = false
		}
		name, trackGroup = "", ""
		if err != nil {
			return fmt.Errorf("第 %d 行: %w", n, err)
		}
		existing := urls[c.address]
		if seen[c.address] || (mode == "append" && existing != "") {
			skipped++
			continue
		}
		seen[c.address] = true
		key := c.meta.ID
		unique := key != "" && frequency[key] == 1 && byGuide[key] != "-"
		if unique && c.id == "" && mode != "append" {
			c.id = byGuide[key]
			if old, ok := saved[key]; c.id == "" && ok && old.meta.ID == "" {
				c.id = key
			}
		}
		if c.id == "" {
			c.id = existing
		}
		if c.id == "" && mode != "append" {
			match := names[c.group+"\n"+c.name]
			if match == "-" && key == "" {
				return fmt.Errorf("第 %d 行同名频道不唯一，请指定 ID", n)
			}
			if match != "-" && (key == "" || saved[match].meta.ID == "" || saved[match].meta.ID == key) && !touched[match] {
				c.id = match
			}
		}
		if c.id == "" && unique && validChannelID.MatchString(key) {
			if _, taken := ids[key]; !taken && !strings.HasSuffix(key, "-sd") && !strings.HasSuffix(key, "-fhd") && !strings.HasSuffix(key, "-auto") {
				c.id = key
			}
		}
		if c.id == "" {
			for {
				c.id = fmt.Sprintf("ch%03d", next)
				next++
				if _, ok := ids[c.id]; !ok && frequency[c.id] == 0 {
					break
				}
			}
		}
		i, exists := ids[c.id]
		if touched[c.id] || (exists && mode == "append") || (existing != "" && existing != c.id) {
			return fmt.Errorf("第 %d 行频道 ID 或地址冲突", n)
		}
		touched[c.id] = true
		if c.profiles == "" {
			c.profiles = saved[c.id].profiles
		}
		if c.profiles == "" {
			c.profiles = "720p,1080p"
		}
		record := strings.Join([]string{c.id, c.name, c.group, c.address, c.profiles}, "|")
		if c.meta == (TVGuide{}) && mode == "merge" {
			c.meta = saved[c.id].meta
		}
		if attrs := c.meta.String(); attrs != "" {
			record += "|" + attrs
		}
		if len(record) >= 65535 {
			return fmt.Errorf("第 %d 行过长", n)
		}
		if exists && mode == "merge" {
			lines[i] = record
		} else {
			ids[c.id] = len(lines)
			lines = append(lines, record)
		}
		count++
		if count <= 12 {
			fmt.Fprintf(preview, "%s  %s / %s\n", c.id, c.group, c.name)
		}
	}
	if err := scanner.Err(); err != nil {
		return err
	}
	if pending || count == 0 {
		return fmt.Errorf("没有可导入的新频道或清单不完整")
	}
	fmt.Fprintf(preview, "待写入 %d 项，跳过重复地址 %d 项\n", count, skipped)
	result := strings.TrimLeft(strings.Join(lines, "\n"), "\n")
	if epg != "" {
		result = header(epg) + "\n" + result
	}
	_, err = fmt.Fprintln(output, result)
	return err
}
