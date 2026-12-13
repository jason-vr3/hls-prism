package config

import (
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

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
