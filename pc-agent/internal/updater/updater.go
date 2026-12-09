package updater

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"phonetyping/pc-agent/internal/version"
)

const (
	defaultRequestTimeout = 8 * time.Second
	maxRedirects          = 5
	maxResponseBodyBytes  = 512 * 1024
	maxReleaseNotesRunes  = 2000
	pcAssetFileName       = "phoneTyping.exe"
)

var (
	allowedReleaseHosts = map[string]struct{}{
		"github.com":                           {},
		"api.github.com":                       {},
		"objects.githubusercontent.com":        {},
		"release-assets.githubusercontent.com": {},
	}
	releasePageURLPattern  = regexp.MustCompile(`^https://github\.com/Dorncy/phoneTyping/releases(/tag/[0-9A-Za-z._-]+)?$`)
	prereleaseIdentPattern = regexp.MustCompile(`^[0-9A-Za-z-]+$`)
	digitsOnlyPattern      = regexp.MustCompile(`^[0-9]+$`)
)

/**
 * SemVer represents a parsed semantic version with optional prerelease identifiers.
 */
type SemVer struct {
	Major      int
	Minor      int
	Patch      int
	Prerelease []string
}

/**
 * ParseSemVer parses a semantic version string such as "v2.0.0", "2.0.1-rc.1", or "2.0.0+2".
 */
func ParseSemVer(raw string) (SemVer, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return SemVer{}, errors.New("empty_version")
	}
	if strings.HasPrefix(s, "v") || strings.HasPrefix(s, "V") {
		s = s[1:]
	}
	if idx := strings.IndexByte(s, '+'); idx >= 0 {
		if idx == len(s)-1 {
			return SemVer{}, errors.New("empty_build_metadata")
		}
		s = s[:idx]
	}

	var preParts []string
	if idx := strings.IndexByte(s, '-'); idx >= 0 {
		preStr := s[idx+1:]
		s = s[:idx]
		if preStr == "" {
			return SemVer{}, errors.New("empty_prerelease")
		}
		preParts = strings.Split(preStr, ".")
		for _, p := range preParts {
			if p == "" || !prereleaseIdentPattern.MatchString(p) {
				return SemVer{}, errors.New("invalid_prerelease_segment")
			}
			if digitsOnlyPattern.MatchString(p) && len(p) > 1 && p[0] == '0' {
				return SemVer{}, errors.New("leading_zero_prerelease")
			}
		}
	}

	core := strings.Split(s, ".")
	if len(core) != 3 {
		return SemVer{}, fmt.Errorf("invalid_semver_core: %q", raw)
	}
	major, err := parseNonNegInt(core[0])
	if err != nil {
		return SemVer{}, fmt.Errorf("invalid_major: %w", err)
	}
	minor, err := parseNonNegInt(core[1])
	if err != nil {
		return SemVer{}, fmt.Errorf("invalid_minor: %w", err)
	}
	patch, err := parseNonNegInt(core[2])
	if err != nil {
		return SemVer{}, fmt.Errorf("invalid_patch: %w", err)
	}

	return SemVer{
		Major:      major,
		Minor:      minor,
		Patch:      patch,
		Prerelease: preParts,
	}, nil
}

func parseNonNegInt(raw string) (int, error) {
	if raw == "" {
		return 0, errors.New("empty_number")
	}
	if len(raw) > 1 && raw[0] == '0' {
		return 0, fmt.Errorf("leading_zero: %q", raw)
	}
	for i := 0; i < len(raw); i++ {
		if raw[i] < '0' || raw[i] > '9' {
			return 0, fmt.Errorf("non_digit: %q", raw)
		}
	}
	v, err := strconv.Atoi(raw)
	if err != nil || v < 0 {
		return 0, fmt.Errorf("out_of_range: %q", raw)
	}
	return v, nil
}

/**
 * Normalized returns the canonical semantic version string without leading v or +build metadata.
 */
func (v SemVer) Normalized() string {
	core := fmt.Sprintf("%d.%d.%d", v.Major, v.Minor, v.Patch)
	if len(v.Prerelease) == 0 {
		return core
	}
	return core + "-" + strings.Join(v.Prerelease, ".")
}

/**
 * CompareSemVer returns -1 if a < b, 0 if a == b, and 1 if a > b.
 */
func CompareSemVer(a, b SemVer) int {
	if a.Major != b.Major {
		return cmpInt(a.Major, b.Major)
	}
	if a.Minor != b.Minor {
		return cmpInt(a.Minor, b.Minor)
	}
	if a.Patch != b.Patch {
		return cmpInt(a.Patch, b.Patch)
	}
	aPre := len(a.Prerelease) > 0
	bPre := len(b.Prerelease) > 0
	if !aPre && !bPre {
		return 0
	}
	if !aPre && bPre {
		return 1
	}
	if aPre && !bPre {
		return -1
	}
	limit := len(a.Prerelease)
	if len(b.Prerelease) < limit {
		limit = len(b.Prerelease)
	}
	for i := 0; i < limit; i++ {
		c := comparePrereleaseIdent(a.Prerelease[i], b.Prerelease[i])
		if c != 0 {
			return c
		}
	}
	return cmpInt(len(a.Prerelease), len(b.Prerelease))
}

func comparePrereleaseIdent(a, b string) int {
	ai, aErr := parseNonNegInt(a)
	bi, bErr := parseNonNegInt(b)
	switch {
	case aErr == nil && bErr == nil:
		return cmpInt(ai, bi)
	case aErr == nil && bErr != nil:
		return -1
	case aErr != nil && bErr == nil:
		return 1
	default:
		return strings.Compare(a, b)
	}
}

func cmpInt(a, b int) int {
	if a < b {
		return -1
	}
	if a > b {
		return 1
	}
	return 0
}

/**
 * IsAllowedReleaseURL validates that a URL uses HTTPS on default port 443 with no userinfo
 * and targets an official GitHub host scoped to this repository when applicable.
 */
func IsAllowedReleaseURL(raw string) bool {
	trimmed := strings.TrimSpace(raw)
	u, err := url.Parse(trimmed)
	if err != nil || !u.IsAbs() {
		return false
	}
	if !strings.EqualFold(u.Scheme, "https") {
		return false
	}
	if u.User != nil {
		return false
	}
	if port := u.Port(); port != "" && port != "443" {
		return false
	}
	host := strings.ToLower(u.Hostname())
	if _, ok := allowedReleaseHosts[host]; !ok {
		return false
	}
	lowerPath := strings.ToLower(u.Path)
	switch host {
	case "github.com":
		return strings.HasPrefix(lowerPath, "/dorncy/phonetyping/")
	case "api.github.com":
		return strings.HasPrefix(lowerPath, "/repos/dorncy/phonetyping/")
	default:
		return true
	}
}

/**
 * IsAllowedReleasePageURL strictly validates a browser-openable GitHub Releases page URL
 * for this repository, rejecting whitespace, quotes, or non-release paths.
 */
func IsAllowedReleasePageURL(raw string) bool {
	trimmed := strings.TrimSpace(raw)
	if !IsAllowedReleaseURL(trimmed) {
		return false
	}
	return releasePageURLPattern.MatchString(trimmed)
}

/**
 * Status represents the latest known update check state exposed to the local UI and tray.
 */
type Status struct {
	CurrentVersion  string `json:"current_version"`
	LatestVersion   string `json:"latest_version,omitempty"`
	UpdateAvailable bool   `json:"update_available"`
	ReleaseURL      string `json:"release_url"`
	DownloadURL     string `json:"download_url,omitempty"`
	ReleaseNotes    string `json:"release_notes,omitempty"`
	CheckedAt       string `json:"checked_at,omitempty"`
	Checking        bool   `json:"checking"`
	Error           string `json:"error,omitempty"`
}

/**
 * HTTPDoer abstracts http.Client for deterministic unit tests.
 */
type HTTPDoer interface {
	Do(req *http.Request) (*http.Response, error)
}

type inFlightResult struct {
	done   chan struct{}
	status Status
	err    error
}

/**
 * Checker queries GitHub Releases and caches the latest update status.
 */
type Checker struct {
	currentVersion string
	apiURL         string
	client         HTTPDoer
	now            func() time.Time

	mu       sync.RWMutex
	status   Status
	inFlight *inFlightResult
}

func newHardenedHTTPClient() *http.Client {
	return &http.Client{
		Timeout: defaultRequestTimeout,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) >= maxRedirects {
				return errors.New("too_many_redirects")
			}
			if !IsAllowedReleaseURL(req.URL.String()) {
				return fmt.Errorf("disallowed_redirect_url")
			}
			return nil
		},
	}
}

/**
 * NewChecker creates a release update Checker with optional dependency overrides.
 */
func NewChecker(currentVersion, apiURL string, client HTTPDoer, now func() time.Time) *Checker {
	if strings.TrimSpace(currentVersion) == "" {
		currentVersion = version.Version
	}
	if strings.TrimSpace(apiURL) == "" {
		apiURL = version.LatestReleaseAPIURL
	}
	if client == nil {
		client = newHardenedHTTPClient()
	}
	if now == nil {
		now = time.Now
	}
	return &Checker{
		currentVersion: currentVersion,
		apiURL:         apiURL,
		client:         client,
		now:            now,
		status: Status{
			CurrentVersion: currentVersion,
			ReleaseURL:     version.ReleasesPageURL,
		},
	}
}

/**
 * Status returns a thread-safe snapshot of the last update check result.
 */
func (c *Checker) Status() Status {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.status
}

/**
 * StartBackgroundCheck runs a single non-blocking update check shortly after startup.
 */
func (c *Checker) StartBackgroundCheck(ctx context.Context, initialDelay time.Duration) {
	go func() {
		if initialDelay > 0 {
			timer := time.NewTimer(initialDelay)
			defer timer.Stop()
			select {
			case <-ctx.Done():
				return
			case <-timer.C:
			}
		}
		checkCtx, cancel := context.WithTimeout(ctx, defaultRequestTimeout)
		defer cancel()
		st, err := c.CheckNow(checkCtx)
		if err != nil {
			log.Printf("background update check failed: %v", err)
			return
		}
		log.Printf("background update check completed: current=%s latest=%s available=%v",
			st.CurrentVersion, st.LatestVersion, st.UpdateAvailable)
	}()
}

type githubReleaseDTO struct {
	TagName string `json:"tag_name"`
	HTMLURL string `json:"html_url"`
	Body    string `json:"body"`
	Draft   bool   `json:"draft"`
	Assets  []struct {
		Name               string `json:"name"`
		BrowserDownloadURL string `json:"browser_download_url"`
	} `json:"assets"`
}

/**
 * CheckNow queries the GitHub Releases API immediately (coalescing concurrent calls)
 * and updates the cached status.
 */
func (c *Checker) CheckNow(ctx context.Context) (Status, error) {
	c.mu.Lock()
	if existing := c.inFlight; existing != nil {
		c.mu.Unlock()
		select {
		case <-existing.done:
			return existing.status, existing.err
		case <-ctx.Done():
			return c.Status(), ctx.Err()
		}
	}
	call := &inFlightResult{done: make(chan struct{})}
	c.inFlight = call
	c.status.Checking = true
	c.mu.Unlock()

	st, err := c.fetchLatest(ctx)

	c.mu.Lock()
	st.Checking = false
	if err != nil {
		prev := c.status
		prev.Checking = false
		prev.CurrentVersion = c.currentVersion
		prev.CheckedAt = c.now().UTC().Format(time.RFC3339)
		prev.Error = err.Error()
		c.status = prev
		call.status = prev
		call.err = err
	} else {
		c.status = st
		call.status = st
	}
	c.inFlight = nil
	close(call.done)
	c.mu.Unlock()
	return call.status, call.err
}

func (c *Checker) fetchLatest(ctx context.Context) (Status, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.apiURL, nil)
	if err != nil {
		return Status{}, fmt.Errorf("build_request: %w", err)
	}
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("User-Agent", "phoneTyping-PC/"+c.currentVersion)

	resp, err := c.client.Do(req)
	if err != nil {
		return Status{}, fmt.Errorf("request_failed: %w", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusNotFound {
		return Status{
			CurrentVersion:  c.currentVersion,
			LatestVersion:   c.currentVersion,
			UpdateAvailable: false,
			ReleaseURL:      version.ReleasesPageURL,
			CheckedAt:       c.now().UTC().Format(time.RFC3339),
		}, nil
	}
	if resp.StatusCode != http.StatusOK {
		return Status{}, fmt.Errorf("unexpected_http_status_%d", resp.StatusCode)
	}

	rawBody, err := io.ReadAll(io.LimitReader(resp.Body, maxResponseBodyBytes))
	if err != nil {
		return Status{}, fmt.Errorf("read_body: %w", err)
	}

	var dto githubReleaseDTO
	if err := json.Unmarshal(rawBody, &dto); err != nil {
		return Status{}, fmt.Errorf("invalid_release_json: %w", err)
	}
	if dto.Draft || strings.TrimSpace(dto.TagName) == "" {
		return Status{}, errors.New("no_published_release")
	}

	curVer, err := ParseSemVer(c.currentVersion)
	if err != nil {
		return Status{}, fmt.Errorf("invalid_current_version: %w", err)
	}
	latestVer, err := ParseSemVer(dto.TagName)
	if err != nil {
		return Status{}, fmt.Errorf("invalid_latest_version: %w", err)
	}

	releaseURL := version.ReleasesPageURL
	if IsAllowedReleasePageURL(dto.HTMLURL) {
		releaseURL = strings.TrimSpace(dto.HTMLURL)
	}

	downloadURL := ""
	for _, a := range dto.Assets {
		if strings.EqualFold(strings.TrimSpace(a.Name), pcAssetFileName) && IsAllowedReleaseURL(a.BrowserDownloadURL) {
			downloadURL = strings.TrimSpace(a.BrowserDownloadURL)
			break
		}
	}

	notes := truncateRunes(strings.TrimSpace(dto.Body), maxReleaseNotesRunes)

	return Status{
		CurrentVersion:  c.currentVersion,
		LatestVersion:   latestVer.Normalized(),
		UpdateAvailable: CompareSemVer(latestVer, curVer) > 0,
		ReleaseURL:      releaseURL,
		DownloadURL:     downloadURL,
		ReleaseNotes:    notes,
		CheckedAt:       c.now().UTC().Format(time.RFC3339),
	}, nil
}

func truncateRunes(s string, max int) string {
	if max <= 0 {
		return ""
	}
	r := []rune(s)
	if len(r) <= max {
		return s
	}
	return string(r[:max]) + "..."
}
