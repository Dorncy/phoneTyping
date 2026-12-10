package version

/**
 * Version holds the semantic version string of the PC agent.
 * Overridable at build time via -ldflags "-X phonetyping/pc-agent/internal/version.Version=3.0.2".
 */
var Version = "3.0.2"

const (
	/**
	 * RepoSlug identifies the public GitHub repository hosting official releases.
	 */
	RepoSlug = "Dorncy/phoneTyping"

	/**
	 * LatestReleaseAPIURL is the default GitHub Releases API endpoint for update checks.
	 */
	LatestReleaseAPIURL = "https://api.github.com/repos/Dorncy/phoneTyping/releases/latest"

	/**
	 * ReleasesPageURL is the fallback human-readable GitHub Releases page URL.
	 */
	ReleasesPageURL = "https://github.com/Dorncy/phoneTyping/releases"
)
