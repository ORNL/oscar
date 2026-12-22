package i18n

import (
	"embed"
	"encoding/json"
	"fmt"
	"os"
	"strings"
)

//go:embed locales/*.json
var embeddedLocales embed.FS

// LanguageMeta describes one supported OSCAR language entry from index.json.
type LanguageMeta struct {
	Code            string `json:"code"`
	NativeName      string `json:"nativeName"`
	EnglishName     string `json:"englishName"`
	Dir             string `json:"dir"`
	DefaultKeyboard string `json:"defaultKeyboard"`
	DefaultLocale   string `json:"defaultLocale"`
	DefaultTimezone string `json:"defaultTimezone"`
}

// KeyboardMeta describes a supported target keyboard layout.
type KeyboardMeta struct {
	Code  string `json:"code"`
	Label string `json:"label"`
}

// Index holds the locale registry and keyboard catalog.
type Index struct {
	Languages []LanguageMeta `json:"languages"`
	Keyboards []KeyboardMeta `json:"keyboards"`
}

// Bundle is the JSON-serializable payload exposed to the Wails v3 frontend and HTML handover generator.
type Bundle struct {
	Index Index                     `json:"index"`
	Packs map[string]map[string]any `json:"packs"`
}

// Catalog provides thread-safe read-only access to all embedded 11-language packs.
type Catalog struct {
	index   Index
	byCode  map[string]LanguageMeta
	packs   map[string]map[string]any
	flatKey map[string]map[string]string
}

// LoadEmbedded parses the embedded 11-language catalog.
func LoadEmbedded() (*Catalog, error) {
	idxBytes, err := embeddedLocales.ReadFile("locales/index.json")
	if err != nil {
		return nil, fmt.Errorf("read embedded locales/index.json: %w", err)
	}
	var idx Index
	if err := json.Unmarshal(idxBytes, &idx); err != nil {
		return nil, fmt.Errorf("parse locales/index.json: %w", err)
	}
	if len(idx.Languages) == 0 {
		return nil, fmt.Errorf("locales/index.json declares zero languages")
	}

	c := &Catalog{
		index:   idx,
		byCode:  make(map[string]LanguageMeta, len(idx.Languages)),
		packs:   make(map[string]map[string]any, len(idx.Languages)),
		flatKey: make(map[string]map[string]string, len(idx.Languages)),
	}
	for _, lang := range idx.Languages {
		code := strings.ToLower(strings.TrimSpace(lang.Code))
		if code == "" {
			return nil, fmt.Errorf("empty language code in locales/index.json")
		}
		if lang.Dir != "ltr" && lang.Dir != "rtl" {
			return nil, fmt.Errorf("invalid direction %q for language %q", lang.Dir, code)
		}
		raw, err := embeddedLocales.ReadFile("locales/" + code + ".json")
		if err != nil {
			return nil, fmt.Errorf("missing embedded locale pack %s.json: %w", code, err)
		}
		var pack map[string]any
		if err := json.Unmarshal(raw, &pack); err != nil {
			return nil, fmt.Errorf("parse locale pack %s.json: %w", code, err)
		}
		c.byCode[code] = lang
		c.packs[code] = pack
		flat := make(map[string]string)
		flattenJSON("", pack, flat)
		c.flatKey[code] = flat
	}
	if _, ok := c.packs["en"]; !ok {
		return nil, fmt.Errorf("canonical English (en) locale pack is missing")
	}
	return c, nil
}

// Languages returns all registered languages in canonical order.
func (c *Catalog) Languages() []LanguageMeta {
	out := make([]LanguageMeta, len(c.index.Languages))
	copy(out, c.index.Languages)
	return out
}

// Keyboards returns all registered target keyboard layouts.
func (c *Catalog) Keyboards() []KeyboardMeta {
	out := make([]KeyboardMeta, len(c.index.Keyboards))
	copy(out, c.index.Keyboards)
	return out
}

// HasLanguage reports whether code is a supported OSCAR locale.
func (c *Catalog) HasLanguage(code string) bool {
	_, ok := c.byCode[strings.ToLower(strings.TrimSpace(code))]
	return ok
}

// Meta returns metadata for code (falling back to English if unknown).
func (c *Catalog) Meta(code string) LanguageMeta {
	if m, ok := c.byCode[strings.ToLower(strings.TrimSpace(code))]; ok {
		return m
	}
	return c.byCode["en"]
}

// IsRTL returns true for right-to-left locales (ar, ur).
func (c *Catalog) IsRTL(code string) bool {
	return c.Meta(code).Dir == "rtl"
}

// T resolves a dotted translation key (e.g. "step1.serverTitle") for lang with English fallback.
func (c *Catalog) T(lang, dottedKey string) string {
	code := strings.ToLower(strings.TrimSpace(lang))
	if pack, ok := c.flatKey[code]; ok {
		if val, found := pack[dottedKey]; found {
			return val
		}
	}
	if val, found := c.flatKey["en"][dottedKey]; found {
		return val
	}
	return dottedKey
}

// ExportBundle returns the full index + packs map for Wails frontend hydration.
func (c *Catalog) ExportBundle() Bundle {
	return Bundle{
		Index: c.index,
		Packs: c.packs,
	}
}

// DetectSystemLanguage inspects OSCAR_INSTALLER_LANG / LC_ALL / LC_MESSAGES / LANG
// and returns a supported language code (defaulting to "en").
func (c *Catalog) DetectSystemLanguage() string {
	for _, envKey := range []string{"OSCAR_INSTALLER_LANG", "LC_ALL", "LC_MESSAGES", "LANG"} {
		raw := strings.TrimSpace(os.Getenv(envKey))
		if raw == "" {
			continue
		}
		norm := normalizeLocaleCode(raw)
		if c.HasLanguage(norm) {
			return norm
		}
	}
	return "en"
}

func normalizeLocaleCode(raw string) string {
	v := strings.SplitN(raw, ".", 2)[0]
	v = strings.SplitN(v, "_", 2)[0]
	v = strings.SplitN(v, "-", 2)[0]
	return strings.ToLower(strings.TrimSpace(v))
}

func flattenJSON(prefix string, m map[string]any, out map[string]string) {
	for k, v := range m {
		full := k
		if prefix != "" {
			full = prefix + "." + k
		}
		switch typed := v.(type) {
		case map[string]any:
			flattenJSON(full, typed, out)
		case string:
			out[full] = typed
		}
	}
}
