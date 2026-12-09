package updater

import (
	"context"
	"io"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

type roundTripFunc func(req *http.Request) (*http.Response, error)

func (f roundTripFunc) Do(req *http.Request) (*http.Response, error) {
	return f(req)
}

func fakeJSONResponse(status int, body string) *http.Response {
	return &http.Response{
		StatusCode: status,
		Header:     http.Header{"Content-Type": []string{"application/json"}},
		Body:       io.NopCloser(strings.NewReader(body)),
	}
}

func fixedClock() time.Time {
	return time.Date(2026, 12, 9, 13, 0, 0, 0, time.UTC)
}

func TestParseAndCompareSemVer(t *testing.T) {
	cases := []struct {
		name string
		a    string
		b    string
		want int
	}{
		{"equal_plain", "2.0.0", "v2.0.0", 0},
		{"equal_with_build_meta", "2.0.0+1", "2.0.0+99", 0},
		{"major_higher", "3.0.0", "2.9.9", 1},
		{"minor_higher", "2.1.0", "2.0.9", 1},
		{"patch_higher", "2.0.2", "2.0.1", 1},
		{"release_beats_prerelease", "2.0.0", "2.0.0-rc.1", 1},
		{"prerelease_numeric_compare", "2.0.0-rc.10", "2.0.0-rc.2", 1},
		{"prerelease_numeric_below_alpha", "2.0.0-1", "2.0.0-alpha", -1},
		{"prerelease_lexical", "2.0.0-alpha", "2.0.0-beta", -1},
		{"older_version", "1.0.0", "2.0.0", -1},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			va, err := ParseSemVer(tc.a)
			if err != nil {
				t.Fatalf("ParseSemVer(%q) failed: %v", tc.a, err)
			}
			vb, err := ParseSemVer(tc.b)
			if err != nil {
				t.Fatalf("ParseSemVer(%q) failed: %v", tc.b, err)
			}
			got := CompareSemVer(va, vb)
			if got != tc.want {
				t.Fatalf("CompareSemVer(%q, %q) = %d, want %d", tc.a, tc.b, got, tc.want)
			}
		})
	}
}

func TestParseSemVerInvalid(t *testing.T) {
	invalid := []string{
		"",
		"v",
		"1.0",
		"1.0.0.1",
		"01.0.0",
		"1.02.0",
		"a.b.c",
		"1.0.0+",
		"1.0.0-",
		"1.0.0-alpha..1",
		"1.0.0-01",
		"1.0.0-bad_char",
	}
	for _, raw := range invalid {
		if _, err := ParseSemVer(raw); err == nil {
			t.Fatalf("expected error for invalid semver %q", raw)
		}
	}
}

func TestIsAllowedReleaseURLAndPageURL(t *testing.T) {
	allowed := []string{
		"https://github.com/Dorncy/phoneTyping/releases/tag/v2.1.0",
		"https://github.com:443/Dorncy/phoneTyping/releases/download/v2.1.0/phoneTyping.exe",
		"https://objects.githubusercontent.com/github-production-release-asset/123",
		"https://release-assets.githubusercontent.com/abc/phoneTyping.exe",
		"https://api.github.com/repos/Dorncy/phoneTyping/releases/latest",
	}
	for _, u := range allowed {
		if !IsAllowedReleaseURL(u) {
			t.Fatalf("expected URL to be allowed: %s", u)
		}
	}

	denied := []string{
		"",
		"http://github.com/Dorncy/phoneTyping/releases",
		"https://github.com:8443/Dorncy/phoneTyping/releases",
		"https://evil@github.com/Dorncy/phoneTyping/releases",
		"https://github.com/OtherUser/otherRepo/releases/tag/v2.1.0",
		"https://api.github.com/repos/OtherUser/otherRepo/releases/latest",
		"https://github.com.evil.example/releases",
		"https://evil.example/github.com/phoneTyping.exe",
		"javascript:alert(1)",
		"file:///C:/Windows/System32/calc.exe",
	}
	for _, u := range denied {
		if IsAllowedReleaseURL(u) {
			t.Fatalf("expected URL to be denied: %s", u)
		}
	}

	if !IsAllowedReleasePageURL("https://github.com/Dorncy/phoneTyping/releases") {
		t.Fatal("expected base releases page URL allowed")
	}
	if !IsAllowedReleasePageURL("https://github.com/Dorncy/phoneTyping/releases/tag/v2.1.0-rc.1") {
		t.Fatal("expected tag releases page URL allowed")
	}
	deniedPages := []string{
		"https://github.com/Dorncy/phoneTyping/releases/tag/v2.1.0\" --evil",
		"https://objects.githubusercontent.com/some-asset",
		"https://github.com/OtherOwner/phoneTyping/releases/tag/v2.1.0",
	}
	for _, u := range deniedPages {
		if IsAllowedReleasePageURL(u) {
			t.Fatalf("expected release page URL to be denied: %s", u)
		}
	}
}

func TestHardenedHTTPClientBlocksDisallowedRedirect(t *testing.T) {
	client := newHardenedHTTPClient()
	badURL, _ := url.Parse("http://github.com/Dorncy/phoneTyping/releases")
	req := &http.Request{URL: badURL}
	if err := client.CheckRedirect(req, []*http.Request{{}}); err == nil {
		t.Fatal("expected HTTP downgrade redirect to be rejected")
	}

	ssrfURL, _ := url.Parse("https://127.0.0.1/secret")
	if err := client.CheckRedirect(&http.Request{URL: ssrfURL}, []*http.Request{{}}); err == nil {
		t.Fatal("expected localhost SSRF redirect to be rejected")
	}

	goodURL, _ := url.Parse("https://objects.githubusercontent.com/asset/123")
	if err := client.CheckRedirect(&http.Request{URL: goodURL}, []*http.Request{{}}); err != nil {
		t.Fatalf("expected valid GitHub asset redirect allowed, got: %v", err)
	}
}

func TestCheckerDetectsNewerReleaseAndSanitizesURL(t *testing.T) {
	body := `{
		"tag_name": "v2.1.0+build5",
		"html_url": "https://github.com/Dorncy/phoneTyping/releases/tag/v2.1.0",
		"body": "Added auto-update support.",
		"draft": false,
		"assets": [
			{
				"name": "phoneTyping.exe",
				"browser_download_url": "https://github.com/Dorncy/phoneTyping/releases/download/v2.1.0/phoneTyping.exe"
			}
		]
	}`
	client := roundTripFunc(func(req *http.Request) (*http.Response, error) {
		if req.Header.Get("Accept") != "application/vnd.github+json" {
			t.Fatalf("missing github accept header")
		}
		return fakeJSONResponse(http.StatusOK, body), nil
	})

	chk := NewChecker("2.0.0", "https://api.github.com/repos/Dorncy/phoneTyping/releases/latest", client, fixedClock)
	st, err := chk.CheckNow(context.Background())
	if err != nil {
		t.Fatalf("CheckNow failed: %v", err)
	}
	if !st.UpdateAvailable {
		t.Fatalf("expected UpdateAvailable=true")
	}
	if st.LatestVersion != "2.1.0" {
		t.Fatalf("LatestVersion = %q, want 2.1.0 (normalized without +build)", st.LatestVersion)
	}
	if st.DownloadURL != "https://github.com/Dorncy/phoneTyping/releases/download/v2.1.0/phoneTyping.exe" {
		t.Fatalf("unexpected DownloadURL: %q", st.DownloadURL)
	}
	if st.CheckedAt != "2026-12-09T13:00:00Z" {
		t.Fatalf("unexpected CheckedAt: %q", st.CheckedAt)
	}
}

func TestCheckerRejectsUntrustedAssetAndHTMLURL(t *testing.T) {
	body := `{
		"tag_name": "v2.1.0",
		"html_url": "https://github.com/EvilOwner/other/releases/tag/v2.1.0",
		"body": "spoof",
		"draft": false,
		"assets": [
			{
				"name": "phoneTyping.exe",
				"browser_download_url": "http://evil.example/phoneTyping.exe"
			}
		]
	}`
	client := roundTripFunc(func(req *http.Request) (*http.Response, error) {
		return fakeJSONResponse(http.StatusOK, body), nil
	})

	chk := NewChecker("2.0.0", "https://api.github.com/repos/Dorncy/phoneTyping/releases/latest", client, fixedClock)
	st, err := chk.CheckNow(context.Background())
	if err != nil {
		t.Fatalf("CheckNow failed: %v", err)
	}
	if st.ReleaseURL != "https://github.com/Dorncy/phoneTyping/releases" {
		t.Fatalf("expected untrusted html_url to fall back to official releases URL, got %q", st.ReleaseURL)
	}
	if st.DownloadURL != "" {
		t.Fatalf("expected untrusted download URL to be dropped, got %q", st.DownloadURL)
	}
}

func TestCheckerCoalescesConcurrentCheckNow(t *testing.T) {
	var calls int32
	gate := make(chan struct{})
	client := roundTripFunc(func(req *http.Request) (*http.Response, error) {
		atomic.AddInt32(&calls, 1)
		<-gate
		return fakeJSONResponse(http.StatusOK, `{"tag_name":"v2.2.0","html_url":"https://github.com/Dorncy/phoneTyping/releases/tag/v2.2.0","draft":false}`), nil
	})

	chk := NewChecker("2.0.0", "https://api.github.com/repos/Dorncy/phoneTyping/releases/latest", client, fixedClock)
	var wg sync.WaitGroup
	results := make([]Status, 3)
	for i := 0; i < 3; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			st, err := chk.CheckNow(context.Background())
			if err != nil {
				t.Errorf("concurrent CheckNow[%d] failed: %v", idx, err)
			}
			results[idx] = st
		}(i)
	}

	time.Sleep(40 * time.Millisecond)
	close(gate)
	wg.Wait()

	if gotCalls := atomic.LoadInt32(&calls); gotCalls != 1 {
		t.Fatalf("expected concurrent CheckNow calls to coalesce into 1 HTTP call, got %d", gotCalls)
	}
	for i, r := range results {
		if !r.UpdateAvailable || r.LatestVersion != "2.2.0" {
			t.Fatalf("results[%d] unexpected: %+v", i, r)
		}
	}
}

func TestCheckerHandlesSameVersionAnd404(t *testing.T) {
	clientSame := roundTripFunc(func(req *http.Request) (*http.Response, error) {
		return fakeJSONResponse(http.StatusOK, `{"tag_name":"v2.0.0","html_url":"https://github.com/Dorncy/phoneTyping/releases/tag/v2.0.0","draft":false}`), nil
	})
	chk := NewChecker("2.0.0", "https://api.github.com/repos/Dorncy/phoneTyping/releases/latest", clientSame, fixedClock)
	st, err := chk.CheckNow(context.Background())
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if st.UpdateAvailable {
		t.Fatalf("expected UpdateAvailable=false when versions match")
	}

	client404 := roundTripFunc(func(req *http.Request) (*http.Response, error) {
		return fakeJSONResponse(http.StatusNotFound, `{"message":"Not Found"}`), nil
	})
	chk404 := NewChecker("2.0.0", "https://api.github.com/repos/Dorncy/phoneTyping/releases/latest", client404, fixedClock)
	st404, err := chk404.CheckNow(context.Background())
	if err != nil {
		t.Fatalf("expected 404 to succeed gracefully, got %v", err)
	}
	if st404.UpdateAvailable {
		t.Fatalf("expected UpdateAvailable=false on 404")
	}
}
