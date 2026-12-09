package transfer

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"unicode"
)

const (
	KindPhoto = "photo"
	KindVideo = "video"
	KindFile  = "file"

	maxFilenameRunes = 140
)

var windowsReservedNames = map[string]struct{}{
	"CON": {}, "PRN": {}, "AUX": {}, "NUL": {},
	"COM1": {}, "COM2": {}, "COM3": {}, "COM4": {}, "COM5": {},
	"COM6": {}, "COM7": {}, "COM8": {}, "COM9": {},
	"LPT1": {}, "LPT2": {}, "LPT3": {}, "LPT4": {}, "LPT5": {},
	"LPT6": {}, "LPT7": {}, "LPT8": {}, "LPT9": {},
}

var photoExts = map[string]struct{}{
	".jpg": {}, ".jpeg": {}, ".png": {}, ".gif": {}, ".webp": {},
	".heic": {}, ".heif": {}, ".bmp": {}, ".dng": {}, ".raw": {}, ".avif": {},
}

var videoExts = map[string]struct{}{
	".mp4": {}, ".mov": {}, ".mkv": {}, ".webm": {}, ".avi": {},
	".m4v": {}, ".3gp": {}, ".ts": {}, ".wmv": {},
}

/**
 * SanitizeFilename cleans an untrusted remote filename for safe storage on Windows.
 * It strips path traversal segments, control characters, forbidden Windows glyphs,
 * trailing dots/spaces, and neutralizes reserved DOS device names.
 */
func SanitizeFilename(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "file"
	}

	// Normalize separators and take only the final base name segment.
	s = strings.ReplaceAll(s, "\\", "/")
	if idx := strings.LastIndex(s, "/"); idx >= 0 {
		s = s[idx+1:]
	}

	var b strings.Builder
	b.Grow(len(s))
	for _, r := range s {
		if r < 0x20 || r == 0x7f || unicode.IsControl(r) {
			continue
		}
		switch r {
		case '<', '>', ':', '"', '/', '\\', '|', '?', '*':
			b.WriteByte('_')
		default:
			b.WriteRune(r)
		}
	}

	cleaned := strings.TrimRight(strings.TrimSpace(b.String()), ". ")
	if cleaned == "" || cleaned == "." || cleaned == ".." {
		return "file"
	}

	ext := filepath.Ext(cleaned)
	stem := strings.TrimSuffix(cleaned, ext)
	stem = strings.TrimRight(strings.TrimSpace(stem), ". ")
	if stem == "" {
		stem = "file"
	}

	// Windows treats any filename whose base segment before the FIRST dot matches a DOS
	// device name (e.g., "CON.tar.gz", "NUL.a.b") as a reserved device.
	firstDotSeg := stem
	if dotIdx := strings.IndexByte(stem, '.'); dotIdx >= 0 {
		firstDotSeg = stem[:dotIdx]
	}
	firstDotSeg = strings.TrimRight(strings.TrimSpace(firstDotSeg), " ")
	if _, reserved := windowsReservedNames[strings.ToUpper(stem)]; reserved {
		stem = "_" + stem
	} else if _, reservedFirst := windowsReservedNames[strings.ToUpper(firstDotSeg)]; reservedFirst {
		stem = "_" + stem
	}

	extRunes := []rune(ext)
	if len(extRunes) > 20 {
		extRunes = extRunes[:20]
	}
	maxStem := maxFilenameRunes - len(extRunes)
	if maxStem < 16 {
		maxStem = 16
	}
	stemRunes := []rune(stem)
	if len(stemRunes) > maxStem {
		stemRunes = stemRunes[:maxStem]
	}
	result := strings.TrimRight(string(stemRunes), ". ") + string(extRunes)
	if result == "" || result == "." || result == ".." {
		return "file"
	}
	return result
}

/**
 * ClassifyKind determines canonical media kind ("photo", "video", or "file").
 */
func ClassifyKind(fileName, mimeType, declaredKind string) string {
	switch strings.ToLower(strings.TrimSpace(declaredKind)) {
	case KindPhoto:
		return KindPhoto
	case KindVideo:
		return KindVideo
	case KindFile:
		// Still inspect MIME/extension only if declaredKind was empty.
	}

	m := strings.ToLower(strings.TrimSpace(mimeType))
	if strings.HasPrefix(m, "image/") {
		return KindPhoto
	}
	if strings.HasPrefix(m, "video/") {
		return KindVideo
	}
	ext := strings.ToLower(filepath.Ext(fileName))
	if _, ok := photoExts[ext]; ok {
		return KindPhoto
	}
	if _, ok := videoExts[ext]; ok {
		return KindVideo
	}
	return KindFile
}

/**
 * ResolveUniquePath computes a collision-free destination path strictly within rootDir.
 * Existing files are never overwritten; conflicts receive deterministic " (1)", " (2)" suffixes.
 */
func ResolveUniquePath(rootDir, rawName string, organizeByType bool, kind string) (string, string, error) {
	if strings.TrimSpace(rootDir) == "" {
		return "", "", errors.New("empty_root_dir")
	}
	absRoot, err := filepath.Abs(rootDir)
	if err != nil {
		return "", "", fmt.Errorf("abs_root_dir: %w", err)
	}
	cleanName := SanitizeFilename(rawName)

	targetDir := absRoot
	if organizeByType {
		switch kind {
		case KindPhoto:
			targetDir = filepath.Join(absRoot, "Photos")
		case KindVideo:
			targetDir = filepath.Join(absRoot, "Videos")
		default:
			targetDir = filepath.Join(absRoot, "Files")
		}
	}

	// Verify existing root/target directories do not escape rootDir via symlinks or junctions.
	resolvedRoot := absRoot
	if r, err := filepath.EvalSymlinks(absRoot); err == nil {
		resolvedRoot = r
	}
	if targetDir != absRoot {
		if info, err := os.Lstat(targetDir); err == nil {
			if info.Mode()&os.ModeSymlink != 0 {
				return "", "", errors.New("symlink_target_dir_rejected")
			}
			if resolvedTarget, err := filepath.EvalSymlinks(targetDir); err == nil {
				if !isStrictlyInside(resolvedRoot, resolvedTarget) {
					return "", "", errors.New("symlink_escape_detected")
				}
			}
		}
	}

	ext := filepath.Ext(cleanName)
	stem := strings.TrimSuffix(cleanName, ext)

	for i := 0; i < 10000; i++ {
		candidateName := cleanName
		if i > 0 {
			candidateName = fmt.Sprintf("%s (%d)%s", stem, i, ext)
		}
		candidatePath := filepath.Join(targetDir, candidateName)
		if !isStrictlyInside(absRoot, candidatePath) {
			return "", "", errors.New("path_escape_detected")
		}
		if _, err := os.Lstat(candidatePath); errors.Is(err, os.ErrNotExist) {
			if _, partErr := os.Lstat(candidatePath + ".part"); errors.Is(partErr, os.ErrNotExist) {
				return candidatePath, candidateName, nil
			}
		}
	}
	return "", "", errors.New("too_many_filename_collisions")
}

func isStrictlyInside(rootAbs, targetAbs string) bool {
	rel, err := filepath.Rel(rootAbs, targetAbs)
	if err != nil {
		return false
	}
	if rel == "." || rel == ".." {
		return false
	}
	if strings.HasPrefix(rel, ".."+string(filepath.Separator)) || filepath.IsAbs(rel) {
		return false
	}
	return true
}
