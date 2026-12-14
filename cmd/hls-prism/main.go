package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/jason-vr3/hls-prism/internal/cache"
	"github.com/jason-vr3/hls-prism/internal/config"
	"github.com/jason-vr3/hls-prism/internal/server"
	"github.com/jason-vr3/hls-prism/internal/stats"
)

var version = "v2.6.1"

func envOr(key, def string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return def
}

func envIntOr(key string, def int) int {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		if n, err := strconv.Atoi(v); err == nil {
			return n
		}
	}
	return def
}

func main() {
	if len(os.Args) < 2 {
		cmdServe(nil)
		return
	}
	switch os.Args[1] {
	case "serve":
		cmdServe(os.Args[2:])
	case "token":
		cmdToken(os.Args[2:])
	case "stats":
		cmdStats(os.Args[2:])
	case "reload":
		cmdReload(os.Args[2:])
	case "export":
		if err := config.ExportM3U(filepath.Join(envOr("CONFIG_DIR", "./config"), "channels.conf"), os.Stdout); err != nil {
			log.Fatal(err)
		}
	case "import":
		if len(os.Args) != 3 {
			log.Fatal("usage: hls-prism import append|merge|replace")
		}
		path := filepath.Join(envOr("CONFIG_DIR", "./config"), "channels.conf")
		if err := config.ImportChannels(path, os.Args[2], os.Stdin, os.Stdout, os.Stderr); err != nil {
			log.Fatal(err)
		}
	case "version", "-v", "--version":
		fmt.Println("hls-prism", version)
	case "-h", "--help", "help":
		printHelp()
	default:
		// Allow passing flags directly (e.g. hls-prism --config-dir ...)
		if strings.HasPrefix(os.Args[1], "-") {
			cmdServe(os.Args[1:])
			return
		}
		fmt.Fprintf(os.Stderr, "Unknown command: %s\n", os.Args[1])
		printHelp()
		os.Exit(1)
	}
}

func printHelp() {
	fmt.Printf(`hls-prism %s - Lightweight on-demand HLS edge proxy & variant splitter

Usage:
  hls-prism serve [flags]          Start HTTP proxy server (default)
  hls-prism token <subcmd>         Manage tokens: list | add <user> | rm <user> | rotate [user] | m3u [user]
  hls-prism stats [--json]         Show real-time viewers, bandwidth, and cache stats
  hls-prism reload                 Trigger immediate config & token hot-reload
  hls-prism import <mode>          Preview append, merge or replace from stdin
  hls-prism export                 Export upstream channels as Extended M3U
  hls-prism version                Print version
`, version)
}

func cmdServe(args []string) {
	fs := flag.NewFlagSet("serve", flag.ExitOnError)
	configDir := fs.String("config-dir", envOr("CONFIG_DIR", "./config"), "Config directory containing channels.conf and tokens/")
	listen := fs.String("listen", envOr("LISTEN_ADDR", ":8080"), "Public HTTP listen address")
	admin := fs.String("admin", envOr("ADMIN_ADDR", "127.0.0.1:19090"), "Localhost admin/stats listen address")
	publicHost := fs.String("public-host", envOr("RELAY_HOST", "127.0.0.1"), "Public host/IP for generated links")
	publicPort := fs.String("public-port", envOr("RELAY_PORT", "8080"), "Public port for generated links")
	cacheMB := fs.Int("cache-mb", envIntOr("CACHE_MB", 128), "In-memory micro-cache size in MB")
	maxConns := fs.Int("max-conns", envIntOr("MAX_CONNS_PER_TOKEN", 8), "Max concurrent connections per token (0 = unlimited)")
	fs.String("loading-mode", "", "Deprecated compatibility flag for existing service scripts")
	_ = fs.Parse(args)

	channelsPath := filepath.Join(*configDir, "channels.conf")
	tokensDir := filepath.Join(*configDir, "tokens")

	// Auto-create main token on first run so it works out of the box
	_, created, err := config.EnsureMainToken(tokensDir)
	if err != nil {
		log.Fatalf("init tokens dir failed: %v", err)
	}
	if created {
		log.Printf("generated initial main token (%s)", filepath.Join(tokensDir, "main.txt"))
	}

	store, err := config.NewStore(channelsPath, tokensDir)
	if err != nil {
		log.Fatalf("load config failed: %v", err)
	}

	mc := cache.New(int64(*cacheMB) * 1024 * 1024)
	tr := stats.New()
	stop := make(chan struct{})
	mc.StartJanitor(30*time.Second, stop)
	store.StartWatcher(3*time.Second, stop, log.Printf)

	mode, _ := server.PlaybackMode(os.Getenv("PLAYBACK_MODE"))
	srv := server.New(server.Options{
		ListenAddr:       *listen,
		AdminAddr:        *admin,
		PublicHost:       *publicHost,
		PublicPort:       *publicPort,
		MaxConnsPerToken: *maxConns,
		PlaybackMode:     mode,
	}, store, mc, tr)
	defer srv.Close()

	pubHTTP := &http.Server{
		Addr:              *listen,
		Handler:           srv.PublicHandler(),
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       60 * time.Second,
		WriteTimeout:      45 * time.Second,
	}
	adminHTTP := &http.Server{
		Addr:              *admin,
		Handler:           srv.AdminHandler(),
		ReadHeaderTimeout: 5 * time.Second,
	}

	log.Printf("hls-prism %s started | listen=%s admin=%s cache=%dMB max_conns=%d mode=%s | channels=%d endpoints=%d tokens=%d",
		version, *listen, *admin, *cacheMB, *maxConns, mode, store.ChannelCount(), store.EndpointCount(), store.TokenCount())

	go func() {
		if err := adminHTTP.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Printf("admin server error: %v", err)
		}
	}()
	go func() {
		if err := pubHTTP.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Fatalf("public server error: %v", err)
		}
	}()

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	<-sigCh
	log.Printf("shutting down gracefully...")
	close(stop)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = pubHTTP.Shutdown(ctx)
	_ = adminHTTP.Shutdown(ctx)
}

// Ask the running service so the CLI sees exactly the same rendition filter
// as the player. Docker's internal listen port can differ from the host port.
func subscription(tok, hostPort, publicPort string) (string, error) {
	if !config.ValidateToken(tok) {
		return "", errors.New("无效 Token")
	}
	_, port, err := net.SplitHostPort(envOr("LISTEN_ADDR", ":"+publicPort))
	if err != nil {
		return "", errors.New("无效的监听端口")
	}
	req, err := http.NewRequest(http.MethodGet, "http://127.0.0.1:"+port+"/"+tok+"/playlist.m3u", nil)
	if err != nil {
		return "", errors.New("无效的本机订阅地址")
	}
	req.Host = hostPort
	client := &http.Client{Timeout: 6 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, err := client.Do(req)
	if err != nil {
		return "", errors.New("本机服务无法访问")
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	const limit = 32 << 20
	data, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil || len(data) > limit || !strings.HasPrefix(string(data), "#EXTM3U") {
		return "", errors.New("订阅响应无效或过大")
	}
	return string(data), nil
}

func printLinks(w io.Writer, tok, hostPort, publicPort string) {
	body, err := subscription(tok, hostPort, publicPort)
	if err != nil {
		fmt.Fprintf(w, "  无法读取实际订阅（%v），请稍后重试\n", err)
		return
	}
	lines := strings.Split(body, "\n")
	count := 0
	for i, line := range lines {
		if !strings.HasPrefix(line, "#EXTINF:") || i+1 >= len(lines) {
			continue
		}
		title := config.TrackTitle(line)
		fmt.Fprintf(w, "  %s: %s\n", title, lines[i+1])
		count++
	}
	fmt.Fprintf(w, "  订阅共 %d 条播放链接\n", count)
}

func cmdToken(args []string) {
	fs := flag.NewFlagSet("token", flag.ExitOnError)
	configDir := fs.String("config-dir", envOr("CONFIG_DIR", "./config"), "Config directory")
	publicHost := fs.String("public-host", envOr("RELAY_HOST", "127.0.0.1"), "Public host/IP")
	publicPort := fs.String("public-port", envOr("RELAY_PORT", "8080"), "Public port")
	admin := fs.String("admin", envOr("ADMIN_ADDR", "127.0.0.1:19090"), "Admin address for hot-reload")

	// Support both `hls-prism token add alice --config-dir ...` and `hls-prism token --config-dir ... add alice`
	var subArgs []string
	var flagArgs []string
	for i := 0; i < len(args); i++ {
		if strings.HasPrefix(args[i], "-") {
			flagArgs = append(flagArgs, args[i])
			if !strings.Contains(args[i], "=") && i+1 < len(args) {
				i++
				flagArgs = append(flagArgs, args[i])
			}
		} else {
			subArgs = append(subArgs, args[i])
		}
	}
	_ = fs.Parse(flagArgs)

	if len(subArgs) == 0 {
		fmt.Fprintln(os.Stderr, "Usage: hls-prism token <list|add|rm|rotate|m3u> [username]")
		os.Exit(1)
	}
	tokensDir := filepath.Join(*configDir, "tokens")
	channelsPath := filepath.Join(*configDir, "channels.conf")
	_ = os.MkdirAll(tokensDir, 0o700)

	hostPort := *publicHost
	if *publicPort != "" && *publicPort != "80" {
		hostPort = fmt.Sprintf("%s:%s", *publicHost, *publicPort)
	}

	sub := subArgs[0]
	switch sub {
	case "list":
		store, err := config.NewStore(channelsPath, tokensDir)
		if err != nil {
			log.Fatal(err)
		}
		users := store.Users()
		names := make([]string, 0, len(users))
		for u := range users {
			names = append(names, u)
		}
		sort.Strings(names)
		for _, u := range names {
			tok := users[u]
			fmt.Printf("=== %s ===\n", u)
			fmt.Printf("M3U 订阅: http://%s/%s/playlist.m3u\n", hostPort, tok)
			printLinks(os.Stdout, tok, hostPort, *publicPort)
			fmt.Println()
		}

	case "add":
		if len(subArgs) < 2 {
			fmt.Fprintln(os.Stderr, "Usage: hls-prism token add <username> [custom_token]")
			os.Exit(1)
		}
		user := subArgs[1]
		if !config.ValidateUserName(user) {
			fmt.Fprintf(os.Stderr, "无效用户名 %q（仅允许字母、数字、中文、下划线和短横线）\n", user)
			os.Exit(1)
		}
		p := filepath.Join(tokensDir, user+".txt")
		if _, err := os.Stat(p); err == nil {
			fmt.Fprintf(os.Stderr, "用户 %s 已存在，请先删除或轮换\n", user)
			os.Exit(1)
		}
		var tok string
		if len(subArgs) >= 3 && strings.TrimSpace(subArgs[2]) != "" {
			tok = strings.TrimSpace(subArgs[2])
			if !config.ValidateToken(tok) {
				fmt.Fprintln(os.Stderr, "无效 Token（长度需 8-64 位，仅允许字母、数字、下划线 _ 和短横线 -）")
				os.Exit(1)
			}
			if store, err := config.NewStore(channelsPath, tokensDir); err == nil {
				if owner, exists := store.LookupToken(tok); exists {
					fmt.Fprintf(os.Stderr, "该 Token 已被用户 %s 使用，请更换\n", owner)
					os.Exit(1)
				}
			}
		} else {
			var err error
			tok, err = config.GenerateToken()
			if err != nil {
				log.Fatal(err)
			}
		}
		if err := os.WriteFile(p, []byte(tok+"\n"), 0o600); err != nil {
			log.Fatal(err)
		}
		triggerReload(*admin)
		fmt.Printf("已创建用户 %s（热重载生效，不断现有连接）\n", user)
		fmt.Printf("M3U 订阅: http://%s/%s/playlist.m3u\n", hostPort, tok)
		printLinks(os.Stdout, tok, hostPort, *publicPort)

	case "rm", "remove", "del":
		if len(subArgs) < 2 {
			fmt.Fprintln(os.Stderr, "Usage: hls-prism token rm <username>")
			os.Exit(1)
		}
		user := subArgs[1]
		if !config.ValidateUserName(user) {
			fmt.Fprintf(os.Stderr, "无效用户名 %q\n", user)
			os.Exit(1)
		}
		p := filepath.Join(tokensDir, user+".txt")
		if err := os.Remove(p); err != nil {
			fmt.Fprintf(os.Stderr, "删除失败: %v\n", err)
			os.Exit(1)
		}
		_ = os.Remove(filepath.Join(tokensDir, user+".profiles"))
		triggerReload(*admin)
		fmt.Printf("已吊销用户 %s 的 token（立刻失效，其他用户不受影响）\n", user)

	case "rotate":
		user := "main"
		if len(subArgs) >= 2 {
			user = subArgs[1]
		}
		if !config.ValidateUserName(user) {
			fmt.Fprintf(os.Stderr, "无效用户名 %q\n", user)
			os.Exit(1)
		}
		var tok string
		if len(subArgs) >= 3 && strings.TrimSpace(subArgs[2]) != "" {
			tok = strings.TrimSpace(subArgs[2])
			if !config.ValidateToken(tok) {
				fmt.Fprintln(os.Stderr, "无效 Token（长度需 8-64 位，仅允许字母、数字、下划线 _ 和短横线 -）")
				os.Exit(1)
			}
			if store, err := config.NewStore(channelsPath, tokensDir); err == nil {
				if owner, exists := store.LookupToken(tok); exists && owner != user {
					fmt.Fprintf(os.Stderr, "该 Token 已被用户 %s 使用，请更换\n", owner)
					os.Exit(1)
				}
			}
		} else {
			var err error
			tok, err = config.GenerateToken()
			if err != nil {
				log.Fatal(err)
			}
		}
		p := filepath.Join(tokensDir, user+".txt")
		if err := os.WriteFile(p, []byte(tok+"\n"), 0o600); err != nil {
			log.Fatal(err)
		}
		triggerReload(*admin)
		fmt.Printf("已更新用户 %s 的 token（旧链接立刻失效，其他用户不受影响）\n", user)
		fmt.Printf("新 M3U 订阅: http://%s/%s/playlist.m3u\n", hostPort, tok)

	case "m3u":
		user := "main"
		if len(subArgs) >= 2 {
			user = subArgs[1]
		}
		if !config.ValidateUserName(user) {
			fmt.Fprintf(os.Stderr, "无效用户名 %q\n", user)
			os.Exit(1)
		}
		b, err := os.ReadFile(filepath.Join(tokensDir, user+".txt"))
		if err != nil {
			fmt.Fprintf(os.Stderr, "找不到用户 %s\n", user)
			os.Exit(1)
		}
		tok := strings.TrimSpace(string(b))
		body, err := subscription(tok, hostPort, *publicPort)
		if err != nil {
			log.Fatal(err)
		}
		fmt.Print(body)

	default:
		fmt.Fprintf(os.Stderr, "Unknown token subcommand: %s\n", sub)
		os.Exit(1)
	}
}

func cmdStats(args []string) {
	fs := flag.NewFlagSet("stats", flag.ExitOnError)
	admin := fs.String("admin", envOr("ADMIN_ADDR", "127.0.0.1:19090"), "Admin address")
	asJSON := fs.Bool("json", false, "Output raw JSON")
	menu := fs.Bool("menu", false, "Print channel, user, viewer and cache counters for hls-menu")
	_ = fs.Parse(args)

	c := &http.Client{Timeout: 3 * time.Second}
	resp, err := c.Get("http://" + *admin + "/stats")
	if err != nil {
		fmt.Fprintf(os.Stderr, "无法连接服务 (%s): %v\n", *admin, err)
		os.Exit(1)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	if *asJSON {
		fmt.Println(string(body))
		return
	}

	var data struct {
		Stats     stats.Snapshot         `json:"stats"`
		Cache     cache.Snapshot         `json:"cache"`
		Channels  int                    `json:"channels"`
		Endpoints int                    `json:"endpoints"`
		Tokens    int                    `json:"tokens"`
		Quality   server.QualitySnapshot `json:"quality"`
		Playback  map[string]int64       `json:"playback"`
	}
	if err := json.Unmarshal(body, &data); err != nil {
		if *menu {
			os.Exit(1)
		}
		fmt.Println(string(body))
		return
	}
	if *menu {
		if resp.StatusCode != http.StatusOK || data.Stats.StartedAt == "" {
			os.Exit(1)
		}
		viewers := 0
		for _, token := range data.Stats.Tokens {
			viewers += token.Viewers
		}
		fmt.Printf("%d %d %d %.1f %.0f\n", data.Channels, data.Tokens, viewers, data.Cache.UsedMB, data.Cache.MaxMB)
		return
	}

	fmt.Printf("运行时长: %s | 源频道: %d | 输出流: %d | Token 用户: %d\n",
		formatDuration(data.Stats.UptimeSeconds), data.Channels, data.Endpoints, data.Tokens)
	fmt.Printf("回源重试 %d | 过期兜底 %d | 回源失败 %d | 并发限制 %d | 预取成功 %d | 流式响应 %d\n",
		data.Playback["retries"], data.Playback["stale"], data.Playback["errors"], data.Playback["limited"], data.Playback["prefetched"], data.Playback["streamed"])
	q := data.Quality
	fmt.Printf("播放模式 %s | 目标 %.0f 秒 | 活跃流 %d | 恢复 %d 次\n", q.Mode, q.Target, len(q.Streams), q.Recovered)
	for _, v := range q.Streams {
		state := "正常"
		if v.Recovering {
			state = "恢复中"
		}
		fmt.Printf("  %s %s | 连续缓存 %.1fs / 延后 %.1fs | 清单刷新 %dms\n", v.ID, state, v.Cached, v.Delay, v.Latency)
	}
	fmt.Printf("累计流量: 回源 ↓ %s | 分发 ↑ %s\n",
		formatBytes(data.Stats.TotalBytesIn), formatBytes(data.Stats.TotalBytesOut))
	fmt.Printf("内存缓存: %.2f / %.0f MB (%d 项) | 命中率: %.1f%% (HIT %d / MISS %d)\n",
		data.Cache.UsedMB, data.Cache.MaxMB, data.Cache.Entries, data.Cache.HitRate, data.Cache.Hits, data.Cache.Misses)

	fmt.Println("\n--- 各用户流量与在线状态 (近 5 分钟) ---")
	if len(data.Stats.Tokens) == 0 {
		fmt.Println("  (暂无播放记录)")
	} else {
		keys := make([]string, 0, len(data.Stats.Tokens))
		for k := range data.Stats.Tokens {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, u := range keys {
			ts := data.Stats.Tokens[u]
			fmt.Printf("  %-12s  在线: %d  并发: %d  流量: %-10s  请求: %d\n",
				u, ts.Viewers, ts.ActiveConns, formatBytes(ts.BytesOut), ts.Requests)
		}
	}

	fmt.Println("\n--- 各频道在线状态 (近 5 分钟) ---")
	if len(data.Stats.Channels) == 0 {
		fmt.Println("  (暂无播放记录)")
	} else {
		keys := make([]string, 0, len(data.Stats.Channels))
		for k := range data.Stats.Channels {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, ch := range keys {
			cs := data.Stats.Channels[ch]
			fmt.Printf("  %-14s  在线: %d  流量: %-10s  请求: %d\n",
				ch, cs.Viewers, formatBytes(cs.BytesOut), cs.Requests)
		}
	}
}

func cmdReload(args []string) {
	fs := flag.NewFlagSet("reload", flag.ExitOnError)
	admin := fs.String("admin", envOr("ADMIN_ADDR", "127.0.0.1:19090"), "Admin address")
	_ = fs.Parse(args)
	if !triggerReload(*admin) {
		os.Exit(1)
	}
	fmt.Println("已触发热重载")
}

func triggerReload(admin string) bool {
	c := &http.Client{Timeout: 2 * time.Second}
	resp, err := c.Post("http://"+admin+"/reload", "text/plain", nil)
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	return resp.StatusCode == http.StatusOK
}

func formatBytes(b int64) string {
	const unit = 1024
	if b < unit {
		return fmt.Sprintf("%d B", b)
	}
	div, exp := int64(unit), 0
	for n := b / unit; n >= unit; n /= unit {
		div *= unit
		exp++
	}
	return fmt.Sprintf("%.2f %cB", float64(b)/float64(div), "KMGTPE"[exp])
}

func formatDuration(sec int64) string {
	d := sec / 86400
	h := (sec % 86400) / 3600
	m := (sec % 3600) / 60
	s := sec % 60
	if d > 0 {
		return fmt.Sprintf("%dd %dh %dm", d, h, m)
	}
	if h > 0 {
		return fmt.Sprintf("%dh %dm %ds", h, m, s)
	}
	if m > 0 {
		return fmt.Sprintf("%dm %ds", m, s)
	}
	return fmt.Sprintf("%ds", s)
}
