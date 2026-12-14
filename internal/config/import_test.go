package config

import (
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestM3URoundTrip(t *testing.T) {
	path := filepath.Join(t.TempDir(), "channels.conf")
	apply := func(mode, body string) string {
		t.Helper()
		var b strings.Builder
		if err := ImportChannels(path, mode, strings.NewReader(body), &b, io.Discard); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(b.String()), 0600); err != nil {
			t.Fatal(err)
		}
		return b.String()
	}
	playlist := `#EXTM3U x-tvg-url="https://example.org/guide.xml"
#EXTINF:-1 tvg-id="ch76" tvg-name="HOY, TV" tvg-logo="https://example.org/a.png" group-title="HK, Live",HOY, 76
https://example.org/one.m3u8?x=a,b
#EXTINF:-1 tvg-id="News.HK" tvg-name="News" group-title="Live",News
https://example.org/news
`
	initial := apply("replace", playlist)
	if !strings.Contains(initial, "ch76|HOY, 76|HK, Live|") || !strings.Contains(initial, "ch001|News|") {
		t.Fatal(initial)
	}
	var b strings.Builder
	if err := ExportM3U(path, &b); err != nil || b.String() != playlist {
		t.Fatalf("%v: %s", err, b.String())
	}
	if got := apply("replace", b.String()); got != initial {
		t.Fatal(got)
	}
	updated := apply("merge", strings.NewReplacer("org/one", "org/new", "org/news", "org/two", "HOY, 76", "Renamed", ",News", ",Other").Replace(playlist))
	if !strings.Contains(updated, "ch76|Renamed|") || !strings.Contains(updated, "ch001|Other|") || strings.Count(updated, "#EXTM3U") != 1 {
		t.Fatal(updated)
	}
	got := apply("append", `#EXTM3U
#EXTINF:-1 tvg-id="shared",A
https://example.org/a
#EXTINF:-1 tvg-id="shared",B
https://example.org/b
#EXTINF:-1,C
https://example.org/c`)
	if strings.Count(got, `tvg-id="shared"`) != 2 || strings.Contains(got, "shared|") || !strings.Contains(got, "|C|Live|") {
		t.Fatal(got)
	}
	for _, bad := range []string{"#EXTINF:-1,missing\n#EXTINF:-1,B\nhttps://example.org/b", "#EXTM3U\n#EXTINF:-1,", "https://example.org/d\n#EXT-X-STREAM-INF:BANDWIDTH=1\nhttps://example.org/e"} {
		var out strings.Builder
		if ImportChannels(path, "replace", strings.NewReader(bad), &out, io.Discard) == nil || out.Len() != 0 {
			t.Fatal("partial write")
		}
	}
}

func TestChannelImport(t *testing.T) {
	path := filepath.Join(t.TempDir(), "channels.conf")
	original := "old|News|Live|https://example.org/old|480p\n"
	if err := os.WriteFile(path, []byte(original), 0600); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct{ mode, in, want string }{
		{"append", "频道,#genre#\n中文,https://example.org/a?sig=x,y\n中文,https://example.org/a?sig=x,y", "ch001|中文|频道|https://example.org/a?sig=x,y|720p,1080p"},
		{"merge", "News,https://example.org/new", "old|News|Live|https://example.org/new|480p"},
		{"replace", "\ufeff#EXTM3U\r\n#EXTINF:-1 group-title=\"香港\",台一\r\nhttps://example.org/1", "ch001|台一|香港|https://example.org/1|720p,1080p"},
		{"replace", "a|A|https://example.org/a", "a|A|Live|https://example.org/a|720p,1080p"},
		{"replace", "#EXTM3U\n#EXT-X-TARGETDURATION:4\nhttps://example.org/seg.ts", ""},
		{"replace", "News,file:///tmp/x", ""},
		{"append", "old|News|https://example.org/2", ""},
	} {
		var out strings.Builder
		err := ImportChannels(path, tc.mode, strings.NewReader(tc.in), &out, io.Discard)
		if tc.want == "" {
			if err == nil || out.Len() != 0 {
				t.Fatal(tc.in)
			}
			continue
		}
		if err != nil || strings.Count(out.String(), tc.want) != 1 {
			t.Fatalf("%v %s", err, out.String())
		}
		if (tc.mode == "append") != strings.Contains(out.String(), original) {
			t.Fatal(out.String())
		}
	}
}
