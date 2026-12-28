package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"flag"
	"fmt"
	"html/template"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"os/signal"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	sessionCookieName        = "OSCAR_ACADEMY_SESSION"
	oscarSessionCookieName   = "OSCAR_SESSION"
	defaultAgentSocket       = "/run/oscar-academy/control/agent.sock"
	defaultListenAddr        = "edge:8445"
	defaultEdgeInterface     = "eth0"
	defaultCookieTTLSeconds  = 28800
	defaultLoginRatePerMin   = 5
	defaultTouchDebounce     = 30 * time.Second
	defaultRouteCacheTTL     = 10 * time.Second
	defaultRecentlyEndedTTL  = 15 * time.Second
	maxAgentResponseBytes    = 65536
	defaultMaxPostBodyBytes  = 16 << 20  // 16 MiB default POST/PUT/PATCH cap
	uploadMaxPostBodyBytes   = 256 << 20 // 256 MiB cap for /extensions and /admin uploads
	minAccessCodeLen         = 12
	minSharedSecretLen       = 16
	minCookieKeyLen          = 32
	// Matches dist/release/docker/gateway/default.conf for OSCAR Viewer routes.
	oscarViewerCSP = "default-src 'self'; script-src 'self' 'unsafe-inline' 'wasm-unsafe-eval' blob:; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob: https:; font-src 'self' data:; connect-src 'self' https: http: wss: ws: blob: data:; media-src 'self' blob: data: https:; worker-src 'self' blob:; child-src 'self' blob:; frame-src 'self' blob:; frame-ancestors 'self'; object-src 'none'; base-uri 'self'"
)

var traineeIDPattern = regexp.MustCompile(`^[A-Za-z0-9._-]{2,32}$`)
var userHashPattern = regexp.MustCompile(`^[0-9a-f]{12}$`)

type Config struct {
	AuthMode           string // "hub" | "standalone" | "proxy-headers"
	ListenAddr         string
	EdgeInterface      string
	AgentSocket        string
	TLSCertFile        string
	TLSKeyFile         string
	TrustHTTPS         bool
	HubSecret          []byte
	ProxySecretHeader  string
	ProxyUserHeader    string
	ProxyUIDHeader     string
	ProxyGroupsHeader  string
	AccessCode         []byte
	AccessCodeFile     string
	SelfSignedTLS      bool
	OscarVersion       string
	CookieKey          []byte
	CookieTTL          time.Duration
	LoginRateLimit     int
	TouchDebounce      time.Duration
	RouteCacheTTL      time.Duration
	RecentlyEndedTTL   time.Duration
	AgentTimeout       time.Duration
	Now                func() time.Time
}

type Identity struct {
	AuthMode     string
	CanonicalKey string
	UserHash     string
	Username     string
	Groups       string
}

type AgentRequest struct {
	Verb     string `json:"verb"`
	UserHash string `json:"userHash"`
	Username string `json:"username,omitempty"`
	Groups   string `json:"groups,omitempty"`
	AuthMode string `json:"authMode,omitempty"`
	Retry    bool   `json:"retry,omitempty"`
}

type AgentResponse struct {
	OK                    bool   `json:"ok"`
	Status                string `json:"status"` // ready | starting | stopped | capacity_full | maintenance | error
	Phase                 string `json:"phase"`
	UpstreamHost          string `json:"upstreamHost"`
	UpstreamPort          int    `json:"upstreamPort"`
	TunnelSecret          string `json:"tunnelSecret"`
	Username              string `json:"username"`
	UserHash              string `json:"userHash"`
	ActiveSessions        int    `json:"activeSessions"`
	MaxSessions           int    `json:"maxSessions"`
	ConfiguredMaxSessions int    `json:"configuredMaxSessions"`
	EffectiveMaxSessions  int    `json:"effectiveMaxSessions"`
	LimitingFactor        string `json:"limitingFactor"`
	CapacityReason        string `json:"capacityReason"`
	WaitingCount          int    `json:"waitingCount"`
	QueuePosition         int    `json:"queuePosition"`
	QueueLength           int    `json:"queueLength"`
	IdleTTLSeconds        int    `json:"idleTtlSeconds"`
	MaxTTLSeconds         int    `json:"maxTtlSeconds"`
	StartedAtEpoch        int64  `json:"startedAtEpoch"`
	ExpiresAtEpoch        int64  `json:"expiresAtEpoch"`
	IdleExpiresEpoch      int64  `json:"idleExpiresAtEpoch"`
	Draining              bool   `json:"draining"`
	DrainReason           string `json:"drainReason"`
	DrainDeadlineEpoch    int64  `json:"drainDeadlineEpoch"`
	OrgSopConfigured      bool   `json:"orgSopConfigured"`
	OscarVersion          string `json:"oscarVersion"`
	RetryAfterSeconds     int    `json:"retryAfterSeconds"`
	Error                 string `json:"error"`
}

// PublicStatusResponse intentionally omits internal routing fields such as
// upstreamHost and per-session tunnelSecret.
type PublicStatusResponse struct {
	AcademyMode           bool   `json:"academyMode"`
	AuthMode              string `json:"authMode"`
	Status                string `json:"status"`
	Phase                 string `json:"phase"`
	Username              string `json:"username"`
	ActiveSessions        int    `json:"activeSessions"`
	MaxSessions           int    `json:"maxSessions"`
	ConfiguredMaxSessions int    `json:"configuredMaxSessions,omitempty"`
	EffectiveMaxSessions  int    `json:"effectiveMaxSessions,omitempty"`
	LimitingFactor        string `json:"limitingFactor,omitempty"`
	CapacityReason        string `json:"capacityReason,omitempty"`
	WaitingCount          int    `json:"waitingCount,omitempty"`
	QueuePosition         int    `json:"queuePosition,omitempty"`
	QueueLength           int    `json:"queueLength,omitempty"`
	IdleTTLSeconds        int    `json:"idleTtlSeconds"`
	MaxTTLSeconds         int    `json:"maxTtlSeconds"`
	StartedAtEpoch        int64  `json:"startedAtEpoch"`
	ExpiresAtEpoch        int64  `json:"expiresAtEpoch"`
	IdleExpiresEpoch      int64  `json:"idleExpiresAtEpoch"`
	Draining              bool   `json:"draining,omitempty"`
	DrainReason           string `json:"drainReason,omitempty"`
	DrainDeadlineEpoch    int64  `json:"drainDeadlineEpoch,omitempty"`
	RetryAfterSeconds     int    `json:"retryAfterSeconds"`
	Error                 string `json:"error,omitempty"`
}

type AgentClient interface {
	Call(ctx context.Context, req AgentRequest) (AgentResponse, error)
}

type UnixAgentClient struct {
	SocketPath string
	Timeout    time.Duration
}

func (c *UnixAgentClient) Call(ctx context.Context, req AgentRequest) (AgentResponse, error) {
	if !userHashPattern.MatchString(req.UserHash) {
		return AgentResponse{}, errors.New("invalid userHash")
	}
	switch req.Verb {
	case "ensure", "reset", "stop", "status", "touch":
	default:
		return AgentResponse{}, fmt.Errorf("unsupported agent verb: %s", req.Verb)
	}

	timeout := c.Timeout
	if timeout <= 0 {
		timeout = 15 * time.Second
	}
	dialer := net.Dialer{Timeout: timeout}
	var (
		conn net.Conn
		err  error
	)
	retryBackoffs := []time.Duration{15 * time.Millisecond, 40 * time.Millisecond, 90 * time.Millisecond}
	for attempt := 0; ; attempt++ {
		conn, err = dialer.DialContext(ctx, "unix", c.SocketPath)
		if err == nil {
			break
		}
		transient := errors.Is(err, syscall.EAGAIN) || errors.Is(err, syscall.ECONNREFUSED) || errors.Is(err, syscall.EINTR)
		if !transient || attempt >= len(retryBackoffs) {
			return AgentResponse{}, fmt.Errorf("connect academy host agent: %w", err)
		}
		timer := time.NewTimer(retryBackoffs[attempt])
		select {
		case <-ctx.Done():
			timer.Stop()
			return AgentResponse{}, fmt.Errorf("connect academy host agent: %w", ctx.Err())
		case <-timer.C:
		}
	}
	defer conn.Close()

	deadline := time.Now().Add(timeout)
	if dl, ok := ctx.Deadline(); ok && dl.Before(deadline) {
		deadline = dl
	}
	_ = conn.SetDeadline(deadline)

	payload, err := json.Marshal(req)
	if err != nil {
		return AgentResponse{}, err
	}
	payload = append(payload, '\n')
	if _, err := conn.Write(payload); err != nil {
		return AgentResponse{}, fmt.Errorf("write academy host agent: %w", err)
	}

	reader := bufio.NewReader(io.LimitReader(conn, maxAgentResponseBytes))
	line, err := reader.ReadBytes('\n')
	if err != nil && !errors.Is(err, io.EOF) {
		return AgentResponse{}, fmt.Errorf("read academy host agent: %w", err)
	}
	if len(bytes.TrimSpace(line)) == 0 {
		return AgentResponse{}, errors.New("empty response from academy host agent")
	}
	var resp AgentResponse
	if err := json.Unmarshal(line, &resp); err != nil {
		return AgentResponse{}, fmt.Errorf("decode academy host agent response: %w", err)
	}
	return resp, nil
}

type ipBucket struct {
	tokens     float64
	lastRefill time.Time
}

type RateLimiter struct {
	mu       sync.Mutex
	capacity float64
	rate     float64 // tokens per second
	buckets  map[string]*ipBucket
	nowFn    func() time.Time
}

func NewRateLimiter(perMinute int, nowFn func() time.Time) *RateLimiter {
	if perMinute <= 0 {
		perMinute = defaultLoginRatePerMin
	}
	if nowFn == nil {
		nowFn = time.Now
	}
	return &RateLimiter{
		capacity: float64(perMinute),
		rate:     float64(perMinute) / 60.0,
		buckets:  make(map[string]*ipBucket),
		nowFn:    nowFn,
	}
}

func (rl *RateLimiter) refillLocked(ip string, now time.Time) *ipBucket {
	if len(rl.buckets) > 1024 {
		for k, b := range rl.buckets {
			if now.Sub(b.lastRefill) > 10*time.Minute {
				delete(rl.buckets, k)
			}
		}
	}
	b, ok := rl.buckets[ip]
	if !ok {
		b = &ipBucket{tokens: rl.capacity, lastRefill: now}
		rl.buckets[ip] = b
	}
	elapsed := now.Sub(b.lastRefill).Seconds()
	if elapsed > 0 {
		b.tokens += elapsed * rl.rate
		if b.tokens > rl.capacity {
			b.tokens = rl.capacity
		}
		b.lastRefill = now
	}
	return b
}

func (rl *RateLimiter) Allow(ip string) bool {
	rl.mu.Lock()
	defer rl.mu.Unlock()
	b := rl.refillLocked(ip, rl.nowFn())
	if b.tokens < 1.0 {
		return false
	}
	b.tokens -= 1.0
	return true
}

func (rl *RateLimiter) IsBlocked(ip string) bool {
	rl.mu.Lock()
	defer rl.mu.Unlock()
	b := rl.refillLocked(ip, rl.nowFn())
	return b.tokens < 1.0
}

func (rl *RateLimiter) RecordFailure(ip string) {
	rl.mu.Lock()
	defer rl.mu.Unlock()
	b := rl.refillLocked(ip, rl.nowFn())
	if b.tokens >= 1.0 {
		b.tokens -= 1.0
	} else {
		b.tokens = 0
	}
}

type cookiePayload struct {
	U   string `json:"u"`
	H   string `json:"h"`
	Iat int64  `json:"iat"`
	Exp int64  `json:"exp"`
}

func computeUserHash(authMode, canonicalKey string) string {
	sum := sha256.Sum256([]byte(authMode + ":" + canonicalKey))
	return hex.EncodeToString(sum[:])[:12]
}

func signSessionCookie(key []byte, payload cookiePayload) (string, error) {
	raw, err := json.Marshal(payload)
	if err != nil {
		return "", err
	}
	body := base64.RawURLEncoding.EncodeToString(raw)
	mac := hmac.New(sha256.New, key)
	_, _ = mac.Write([]byte("v1." + body))
	sig := base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
	return "v1." + body + "." + sig, nil
}

func verifySessionCookie(key []byte, value string, now time.Time) (cookiePayload, error) {
	parts := strings.Split(value, ".")
	if len(parts) != 3 || parts[0] != "v1" {
		return cookiePayload{}, errors.New("malformed cookie")
	}
	body := parts[1]
	sigBytes, err := base64.RawURLEncoding.Strict().DecodeString(parts[2])
	if err != nil {
		return cookiePayload{}, errors.New("invalid signature encoding")
	}
	mac := hmac.New(sha256.New, key)
	_, _ = mac.Write([]byte("v1." + body))
	expected := mac.Sum(nil)
	if subtle.ConstantTimeCompare(sigBytes, expected) != 1 {
		return cookiePayload{}, errors.New("invalid signature")
	}
	raw, err := base64.RawURLEncoding.Strict().DecodeString(body)
	if err != nil {
		return cookiePayload{}, errors.New("invalid payload encoding")
	}
	var payload cookiePayload
	if err := json.Unmarshal(raw, &payload); err != nil {
		return cookiePayload{}, errors.New("invalid payload json")
	}
	if !traineeIDPattern.MatchString(payload.U) || !userHashPattern.MatchString(payload.H) {
		return cookiePayload{}, errors.New("invalid identity claim")
	}
	if payload.Exp <= now.Unix() {
		return cookiePayload{}, errors.New("session expired")
	}
	expectedHash := computeUserHash("standalone", strings.ToLower(payload.U))
	if subtle.ConstantTimeCompare([]byte(payload.H), []byte(expectedHash)) != 1 {
		return cookiePayload{}, errors.New("hash mismatch")
	}
	return payload, nil
}

type cachedRoute struct {
	upstreamHost string
	upstreamPort int
	tunnelSecret string
	expiresAt    time.Time
}

type AcademyProxy struct {
	cfg       Config
	agent     AgentClient
	limiter   *RateLimiter
	transport http.RoundTripper

	touchMu           sync.Mutex
	lastTouch         map[string]time.Time
	routeMu           sync.RWMutex
	routeCache        map[string]cachedRoute
	endedMu           sync.Mutex
	recentlyEnded     map[string]time.Time
	accessCodeMu      sync.RWMutex
	accessCode        []byte
	accessCodeModTime time.Time
}

func NewAcademyProxy(cfg Config, agent AgentClient) (*AcademyProxy, error) {
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	if cfg.CookieTTL <= 0 {
		cfg.CookieTTL = defaultCookieTTLSeconds * time.Second
	}
	if cfg.TouchDebounce <= 0 {
		cfg.TouchDebounce = defaultTouchDebounce
	}
	if cfg.RouteCacheTTL == 0 {
		cfg.RouteCacheTTL = defaultRouteCacheTTL
	}
	if cfg.RecentlyEndedTTL <= 0 {
		cfg.RecentlyEndedTTL = defaultRecentlyEndedTTL
	}
	if cfg.AgentTimeout <= 0 {
		cfg.AgentTimeout = 15 * time.Second
	}
	if cfg.ProxySecretHeader == "" {
		cfg.ProxySecretHeader = "X-Oscar-Academy-Secret"
	}
	if cfg.ProxyUserHeader == "" {
		cfg.ProxyUserHeader = "X-Forwarded-User"
	}
	if cfg.ProxyGroupsHeader == "" {
		cfg.ProxyGroupsHeader = "X-Forwarded-Groups"
	}
	switch cfg.AuthMode {
	case "hub":
		if len(cfg.HubSecret) < minSharedSecretLen {
			return nil, fmt.Errorf("hub mode requires shared secret of at least %d bytes", minSharedSecretLen)
		}
	case "proxy-headers":
		if len(cfg.HubSecret) < minSharedSecretLen {
			return nil, fmt.Errorf("proxy-headers mode requires shared secret of at least %d bytes", minSharedSecretLen)
		}
	case "standalone":
		if len(cfg.AccessCode) < minAccessCodeLen {
			return nil, fmt.Errorf("standalone mode requires class access code of at least %d characters", minAccessCodeLen)
		}
		if len(cfg.CookieKey) < minCookieKeyLen {
			return nil, fmt.Errorf("standalone mode requires cookie HMAC key of at least %d bytes", minCookieKeyLen)
		}
	default:
		return nil, fmt.Errorf("unsupported ACADEMY_AUTH_MODE: %q (expected hub, standalone, or proxy-headers)", cfg.AuthMode)
	}

	transport := &http.Transport{
		Proxy: nil,
		DialContext: (&net.Dialer{
			Timeout:   10 * time.Second,
			KeepAlive: 30 * time.Second,
		}).DialContext,
		MaxIdleConns:          256,
		MaxIdleConnsPerHost:   64,
		IdleConnTimeout:       60 * time.Second,
		ExpectContinueTimeout: 1 * time.Second,
		ForceAttemptHTTP2:     false,
	}

	var accessModTime time.Time
	if cfg.AccessCodeFile != "" {
		if st, err := os.Stat(cfg.AccessCodeFile); err == nil {
			accessModTime = st.ModTime()
		}
	}
	codeCopy := append([]byte(nil), cfg.AccessCode...)

	return &AcademyProxy{
		cfg:               cfg,
		agent:             agent,
		limiter:           NewRateLimiter(cfg.LoginRateLimit, cfg.Now),
		transport:         transport,
		lastTouch:         make(map[string]time.Time),
		routeCache:        make(map[string]cachedRoute),
		recentlyEnded:     make(map[string]time.Time),
		accessCode:        codeCopy,
		accessCodeModTime: accessModTime,
	}, nil
}

func (p *AcademyProxy) getAccessCode() []byte {
	if p.cfg.AccessCodeFile != "" {
		if st, err := os.Stat(p.cfg.AccessCodeFile); err == nil {
			p.accessCodeMu.RLock()
			unchanged := st.ModTime().Equal(p.accessCodeModTime)
			code := p.accessCode
			p.accessCodeMu.RUnlock()
			if unchanged {
				return code
			}
			p.reloadAccessCode()
		}
	}
	p.accessCodeMu.RLock()
	defer p.accessCodeMu.RUnlock()
	return p.accessCode
}

func (p *AcademyProxy) reloadAccessCode() {
	if p.cfg.AccessCodeFile == "" {
		return
	}
	st, err := os.Stat(p.cfg.AccessCodeFile)
	if err != nil {
		log.Printf("access-code reload stat error: %v", err)
		return
	}
	raw, err := readTrimmedSecretFile(p.cfg.AccessCodeFile)
	if err != nil {
		log.Printf("access-code reload read error: %v", err)
		return
	}
	if len(raw) < minAccessCodeLen {
		log.Printf("access-code reload skipped: code shorter than %d characters", minAccessCodeLen)
		return
	}
	p.accessCodeMu.Lock()
	p.accessCode = append([]byte(nil), raw...)
	p.accessCodeModTime = st.ModTime()
	p.accessCodeMu.Unlock()
	log.Printf("reloaded standalone academy access code from %s", p.cfg.AccessCodeFile)
}

func isPassivePollingPath(path string) bool {
	if path == "/sensorhub/oscar/sandbox/active" ||
		path == "/sensorhub/oscar/sandbox/presence" ||
		path == "/sensorhub/oscar/health/summary" ||
		path == "/sensorhub/oscar/health/issues" ||
		strings.HasPrefix(path, "/sensorhub/oscar/diagnostics/") {
		return true
	}
	return false
}

func maxBodyBytesForPath(path string) int64 {
	if strings.HasPrefix(path, "/sensorhub/oscar/extensions") ||
		strings.HasPrefix(path, "/admin/") ||
		strings.HasPrefix(path, "/sensorhub/api/") {
		return uploadMaxPostBodyBytes
	}
	return defaultMaxPostBodyBytes
}

func effectiveMaxOrMax(resp AgentResponse) int {
	if resp.EffectiveMaxSessions > 0 {
		return resp.EffectiveMaxSessions
	}
	return resp.MaxSessions
}

func sanitizePublicError(status, rawErr string) string {
	if status == "capacity_full" {
		// Never expose raw host MiB / filesystem internals to trainees; localized copy uses capacityReason.
		return ""
	}
	return rawErr
}

func (p *AcademyProxy) now() time.Time {
	return p.cfg.Now()
}

func (p *AcademyProxy) isHTTPS(r *http.Request) bool {
	if p.cfg.TrustHTTPS || r.TLS != nil {
		return true
	}
	if p.cfg.AuthMode == "hub" || p.cfg.AuthMode == "proxy-headers" {
		if strings.EqualFold(strings.TrimSpace(r.Header.Get("X-Forwarded-Proto")), "https") {
			return true
		}
	}
	return false
}

func stripUntrustedInboundHeaders(r *http.Request, mode, secretHeader string) {
	// Always strip internal academy-to-oscar headers so clients can never spoof them.
	r.Header.Del("X-Oscar-Academy-User")
	r.Header.Del("X-Oscar-Academy-Groups")
	r.Header.Del("X-Oscar-Tunnel-Secret")
	if mode == "standalone" {
		r.Header.Del("X-Oscar-Academy-Secret")
		r.Header.Del("X-Authentik-Username")
		r.Header.Del("X-Authentik-Uid")
		r.Header.Del("X-Authentik-Groups")
		if secretHeader != "" {
			r.Header.Del(secretHeader)
		}
	}
}

func (p *AcademyProxy) authenticate(r *http.Request) (Identity, int, error) {
	switch p.cfg.AuthMode {
	case "hub":
		provided := strings.TrimSpace(r.Header.Get("X-Oscar-Academy-Secret"))
		r.Header.Del("X-Oscar-Academy-Secret")
		if subtle.ConstantTimeCompare([]byte(provided), p.cfg.HubSecret) != 1 {
			return Identity{}, http.StatusForbidden, errors.New("invalid hub shared secret")
		}
		username := sanitizeHeaderValue(r.Header.Get("X-Authentik-Username"), 64)
		uid := sanitizeHeaderValue(r.Header.Get("X-Authentik-Uid"), 128)
		groups := sanitizeHeaderValue(r.Header.Get("X-Authentik-Groups"), 256)
		if username == "" && uid == "" {
			return Identity{}, http.StatusUnauthorized, errors.New("missing Authentik identity headers")
		}
		if username == "" {
			username = uid
		}
		canonical := uid
		if canonical == "" {
			canonical = strings.ToLower(username)
		}
		return Identity{
			AuthMode:     "hub",
			CanonicalKey: canonical,
			UserHash:     computeUserHash("hub", canonical),
			Username:     username,
			Groups:       groups,
		}, http.StatusOK, nil

	case "proxy-headers":
		provided := strings.TrimSpace(r.Header.Get(p.cfg.ProxySecretHeader))
		r.Header.Del(p.cfg.ProxySecretHeader)
		if subtle.ConstantTimeCompare([]byte(provided), p.cfg.HubSecret) != 1 {
			return Identity{}, http.StatusForbidden, errors.New("invalid proxy shared secret")
		}
		username := sanitizeHeaderValue(r.Header.Get(p.cfg.ProxyUserHeader), 64)
		uid := ""
		if p.cfg.ProxyUIDHeader != "" {
			uid = sanitizeHeaderValue(r.Header.Get(p.cfg.ProxyUIDHeader), 128)
		}
		groups := sanitizeHeaderValue(r.Header.Get(p.cfg.ProxyGroupsHeader), 256)
		if username == "" && uid == "" {
			return Identity{}, http.StatusUnauthorized, errors.New("missing proxy identity headers")
		}
		if username == "" {
			username = uid
		}
		canonical := uid
		if canonical == "" {
			canonical = strings.ToLower(username)
		}
		return Identity{
			AuthMode:     "proxy-headers",
			CanonicalKey: canonical,
			UserHash:     computeUserHash("proxy-headers", canonical),
			Username:     username,
			Groups:       groups,
		}, http.StatusOK, nil

	case "standalone":
		c, err := r.Cookie(sessionCookieName)
		if err != nil || strings.TrimSpace(c.Value) == "" {
			return Identity{}, http.StatusUnauthorized, errors.New("missing session cookie")
		}
		payload, err := verifySessionCookie(p.cfg.CookieKey, c.Value, p.now())
		if err != nil {
			return Identity{}, http.StatusUnauthorized, err
		}
		return Identity{
			AuthMode:     "standalone",
			CanonicalKey: strings.ToLower(payload.U),
			UserHash:     payload.H,
			Username:     payload.U,
			Groups:       "oscar-trainees",
		}, http.StatusOK, nil
	}
	return Identity{}, http.StatusInternalServerError, errors.New("unsupported auth mode")
}

func sanitizeHeaderValue(val string, maxLen int) string {
	val = strings.TrimSpace(val)
	if val == "" {
		return ""
	}
	var b strings.Builder
	b.Grow(len(val))
	for _, r := range val {
		if r < 0x20 || r == 0x7f {
			continue
		}
		b.WriteRune(r)
		if b.Len() >= maxLen {
			break
		}
	}
	return strings.TrimSpace(b.String())
}

func wantsHTML(r *http.Request) bool {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		return false
	}
	if strings.EqualFold(strings.TrimSpace(r.Header.Get("Upgrade")), "websocket") {
		return false
	}
	if strings.TrimSpace(r.Header.Get("X-Requested-With")) != "" {
		return false
	}
	if r.URL.Path == "/sensorhub" || strings.HasPrefix(r.URL.Path, "/sensorhub/") || strings.HasPrefix(r.URL.Path, "/_academy/api/") {
		return false
	}
	if sfd := strings.TrimSpace(r.Header.Get("Sec-Fetch-Dest")); sfd != "" && !strings.EqualFold(sfd, "document") {
		return false
	}
	if sfm := strings.TrimSpace(r.Header.Get("Sec-Fetch-Mode")); sfm != "" && !strings.EqualFold(sfm, "navigate") {
		return false
	}
	if strings.TrimSpace(r.Header.Get("RSC")) != "" || strings.TrimSpace(r.Header.Get("Next-Router-Prefetch")) != "" {
		return false
	}
	accept := strings.ToLower(r.Header.Get("Accept"))
	return strings.Contains(accept, "text/html") || strings.Contains(accept, "application/xhtml+xml")
}

// isTopLevelHTMLNavigation returns true only for interactive GET document navigations
// that are permitted to provision a new sandbox container via Verb "ensure".
// Background API/XHR/fetch/WebSocket/prefetch requests return false so they can
// never silently respawn a stopped session.
func isTopLevelHTMLNavigation(r *http.Request) bool {
	if r.Method != http.MethodGet {
		return false
	}
	if !wantsHTML(r) {
		return false
	}
	if strings.HasPrefix(r.URL.Path, "/_next/") {
		return false
	}
	for _, hdr := range []string{"Purpose", "Sec-Purpose"} {
		if strings.Contains(strings.ToLower(r.Header.Get(hdr)), "prefetch") {
			return false
		}
	}
	return true
}

func writeJSON(w http.ResponseWriter, statusCode int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.WriteHeader(statusCode)
	_ = json.NewEncoder(w).Encode(v)
}

func (p *AcademyProxy) verifySameOriginCSRF(r *http.Request) bool {
	if r.Method != http.MethodPost {
		return false
	}
	if strings.TrimSpace(r.Header.Get("X-Requested-With")) == "" {
		return false
	}
	if sfs := strings.TrimSpace(r.Header.Get("Sec-Fetch-Site")); sfs != "" {
		if !strings.EqualFold(sfs, "same-origin") && !strings.EqualFold(sfs, "none") {
			return false
		}
	}
	source := strings.TrimSpace(r.Header.Get("Origin"))
	if source == "" {
		source = strings.TrimSpace(r.Header.Get("Referer"))
	}
	if source == "" {
		return false
	}
	u, err := url.Parse(source)
	if err != nil || u.Host == "" {
		return false
	}
	if p.isHTTPS(r) && !strings.EqualFold(u.Scheme, "https") {
		return false
	}
	if !strings.EqualFold(u.Scheme, "http") && !strings.EqualFold(u.Scheme, "https") {
		return false
	}
	return normalizeHostPort(u.Host, u.Scheme) == normalizeHostPort(r.Host, expectedScheme(p.isHTTPS(r)))
}

func expectedScheme(https bool) string {
	if https {
		return "https"
	}
	return "http"
}

func normalizeHostPort(hostPort, scheme string) string {
	hostPort = strings.ToLower(strings.TrimSpace(hostPort))
	if h, port, err := net.SplitHostPort(hostPort); err == nil {
		if (scheme == "https" && port == "443") || (scheme == "http" && port == "80") {
			return h
		}
		return net.JoinHostPort(h, port)
	}
	return hostPort
}

func (p *AcademyProxy) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	// Unauthenticated health probe for Docker and load balancers.
	if r.URL.Path == "/_academy/healthz" && (r.Method == http.MethodGet || r.Method == http.MethodHead) {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.Header().Set("Cache-Control", "no-store")
		w.WriteHeader(http.StatusOK)
		if r.Method == http.MethodGet {
			_, _ = w.Write([]byte("ok\n"))
		}
		return
	}

	stripUntrustedInboundHeaders(r, p.cfg.AuthMode, p.cfg.ProxySecretHeader)

	// Ended page is accessible even after cookies have been cleared.
	if r.URL.Path == "/_academy/ended" && (r.Method == http.MethodGet || r.Method == http.MethodHead) {
		loc := detectLocale(r)
		restartURL := "/_academy/starting"
		if p.cfg.AuthMode == "standalone" {
			restartURL = "/_academy/login?lang=" + loc.LangCode
		} else if loc.LangCode != "" && loc.LangCode != "en" {
			restartURL = "/_academy/starting?lang=" + loc.LangCode
		}
		renderHTML(w, http.StatusOK, endedTmpl, struct {
			Loc        localeStrings
			RestartURL string
		}{Loc: loc, RestartURL: restartURL})
		return
	}

	// Standalone login route.
	if r.URL.Path == "/_academy/login" {
		if p.cfg.AuthMode != "standalone" {
			http.NotFound(w, r)
			return
		}
		p.handleStandaloneLogin(w, r)
		return
	}

	// Read-only, secret-authenticated pool summary for Federation Hub host status publishing.
	// Uses the existing unprivileged "status" RPC verb with zero PII and zero SO_PEERCRED elevation.
	if r.URL.Path == "/_academy/api/pool" {
		p.handleAPIPool(w, r)
		return
	}

	// Authenticate every other route.
	ident, statusCode, authErr := p.authenticate(r)
	if authErr != nil {
		if p.cfg.AuthMode == "standalone" && wantsHTML(r) {
			http.Redirect(w, r, "/_academy/login", http.StatusFound)
			return
		}
		if p.cfg.AuthMode == "standalone" {
			writeJSON(w, http.StatusUnauthorized, map[string]any{
				"error":    "authentication_required",
				"loginUrl": "/_academy/login",
			})
			return
		}
		writeJSON(w, statusCode, map[string]any{
			"error": "authentication_failed",
		})
		return
	}

	// Handle authenticated /_academy/* control routes strictly inside proxy.
	if strings.HasPrefix(r.URL.Path, "/_academy/") {
		switch r.URL.Path {
		case "/_academy/starting":
			p.handleStartingPage(w, r, ident)
		case "/_academy/api/status":
			p.handleAPIStatus(w, r, ident)
		case "/_academy/api/session/reset":
			p.handleSessionReset(w, r, ident)
		case "/_academy/api/session/end":
			p.handleSessionEnd(w, r, ident)
		default:
			http.NotFound(w, r)
		}
		return
	}

	// Normal authenticated OSCAR traffic -> ensure session and proxy.
	p.handleProxyRequest(w, r, ident)
}

func (p *AcademyProxy) handleStandaloneLogin(w http.ResponseWriter, r *http.Request) {
	loc := detectLocale(r)
	if r.Method == http.MethodGet || r.Method == http.MethodHead {
		renderHTML(w, http.StatusOK, loginTmpl, struct {
			Loc          localeStrings
			TraineeID    string
			ErrorMessage string
		}{Loc: loc})
		return
	}
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "GET, POST")
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}

	clientIP := clientIPFromRemoteAddr(r.RemoteAddr)
	if p.limiter.IsBlocked(clientIP) {
		w.Header().Set("Retry-After", "60")
		renderHTML(w, http.StatusTooManyRequests, loginTmpl, struct {
			Loc          localeStrings
			TraineeID    string
			ErrorMessage string
		}{Loc: loc, ErrorMessage: loc.RateLimited})
		return
	}

	r.Body = http.MaxBytesReader(w, r.Body, 4096)
	if err := r.ParseForm(); err != nil {
		p.limiter.RecordFailure(clientIP)
		renderHTML(w, http.StatusBadRequest, loginTmpl, struct {
			Loc          localeStrings
			TraineeID    string
			ErrorMessage string
		}{Loc: loc, ErrorMessage: loc.InvalidTraineeID})
		return
	}

	traineeID := strings.TrimSpace(r.FormValue("trainee_id"))
	accessCode := strings.TrimSpace(r.FormValue("access_code"))

	if !traineeIDPattern.MatchString(traineeID) {
		p.limiter.RecordFailure(clientIP)
		renderHTML(w, http.StatusBadRequest, loginTmpl, struct {
			Loc          localeStrings
			TraineeID    string
			ErrorMessage string
		}{Loc: loc, TraineeID: traineeID, ErrorMessage: loc.InvalidTraineeID})
		return
	}
	if subtle.ConstantTimeCompare([]byte(accessCode), p.getAccessCode()) != 1 {
		p.limiter.RecordFailure(clientIP)
		renderHTML(w, http.StatusUnauthorized, loginTmpl, struct {
			Loc          localeStrings
			TraineeID    string
			ErrorMessage string
		}{Loc: loc, TraineeID: traineeID, ErrorMessage: loc.InvalidAccessCode})
		return
	}

	now := p.now()
	userHash := computeUserHash("standalone", strings.ToLower(traineeID))
	cookieVal, err := signSessionCookie(p.cfg.CookieKey, cookiePayload{
		U:   traineeID,
		H:   userHash,
		Iat: now.Unix(),
		Exp: now.Add(p.cfg.CookieTTL).Unix(),
	})
	if err != nil {
		http.Error(w, "session error", http.StatusInternalServerError)
		return
	}

	http.SetCookie(w, &http.Cookie{
		Name:     sessionCookieName,
		Value:    cookieVal,
		Path:     "/",
		HttpOnly: true,
		Secure:   p.isHTTPS(r),
		SameSite: http.SameSiteLaxMode,
		MaxAge:   int(p.cfg.CookieTTL.Seconds()),
	})
	http.SetCookie(w, &http.Cookie{
		Name:     "OSCAR_ACADEMY_LANG",
		Value:    loc.LangCode,
		Path:     "/",
		HttpOnly: false,
		Secure:   p.isHTTPS(r),
		SameSite: http.SameSiteLaxMode,
		MaxAge:   int(p.cfg.CookieTTL.Seconds()),
	})
	p.clearRecentlyEnded(userHash)
	http.Redirect(w, r, "/", http.StatusSeeOther)
}

func clientIPFromRemoteAddr(remoteAddr string) string {
	host, _, err := net.SplitHostPort(strings.TrimSpace(remoteAddr))
	if err == nil && host != "" {
		return host
	}
	if remoteAddr == "" {
		return "unknown"
	}
	return remoteAddr
}

func (p *AcademyProxy) handleAPIPool(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method_not_allowed"})
		return
	}
	if p.cfg.AuthMode != "hub" && p.cfg.AuthMode != "proxy-headers" {
		http.NotFound(w, r)
		return
	}
	secretHdr := "X-Oscar-Academy-Secret"
	if p.cfg.AuthMode == "proxy-headers" && p.cfg.ProxySecretHeader != "" {
		secretHdr = p.cfg.ProxySecretHeader
	}
	provided := strings.TrimSpace(r.Header.Get(secretHdr))
	r.Header.Del(secretHdr)
	if subtle.ConstantTimeCompare([]byte(provided), p.cfg.HubSecret) != 1 {
		writeJSON(w, http.StatusForbidden, map[string]string{"error": "authentication_failed"})
		return
	}
	resp, err := p.agent.Call(r.Context(), AgentRequest{
		Verb:     "status",
		UserHash: "000000000000",
	})
	if err != nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{
			"ok":    false,
			"error": "academy_agent_unavailable",
		})
		return
	}
	ver := resp.OscarVersion
	if ver == "" {
		ver = p.cfg.OscarVersion
	}
	configuredMax := resp.ConfiguredMaxSessions
	if configuredMax <= 0 {
		configuredMax = resp.MaxSessions
	}
	effectiveMax := effectiveMaxOrMax(resp)
	writeJSON(w, http.StatusOK, map[string]any{
		"activeSessions":        resp.ActiveSessions,
		"effectiveMaxSessions":  effectiveMax,
		"configuredMaxSessions": configuredMax,
		"waitingCount":          resp.WaitingCount,
		"draining":              resp.Draining,
		"drainReason":           resp.DrainReason,
		"orgSopConfigured":      resp.OrgSopConfigured,
		"version":               ver,
	})
}

func (p *AcademyProxy) renderCapacityWaitingRoom(w http.ResponseWriter, loc localeStrings, resp AgentResponse) {
	retryAfter := maxInt(resp.RetryAfterSeconds, 5)
	w.Header().Set("Retry-After", strconv.Itoa(retryAfter))
	effMax := effectiveMaxOrMax(resp)
	reasonLabels := map[string]string{
		"memory":       loc.CapacityReasonMemory,
		"disk":         loc.CapacityReasonDisk,
		"cpu":          loc.CapacityReasonCpu,
		"max_sessions": loc.CapacityReasonMaxSessions,
	}
	renderHTML(w, http.StatusServiceUnavailable, capacityTmpl, struct {
		Loc                  localeStrings
		ActiveSessions       int
		EffectiveMaxSessions int
		QueuePosition        int
		QueueLength          int
		ReasonText           string
		SlotsLabelJSON       template.JS
		QueuePrefixJSON      template.JS
		QueueWaitingJSON     template.JS
		ReasonLabelsJSON     template.JS
		MaintHeadingJSON     template.JS
		MaintDetailJSON      template.JS
	}{
		Loc:                  loc,
		ActiveSessions:       resp.ActiveSessions,
		EffectiveMaxSessions: effMax,
		QueuePosition:        resp.QueuePosition,
		QueueLength:          resp.QueueLength,
		ReasonText:           capacityReasonText(loc, resp.CapacityReason),
		SlotsLabelJSON:       mustJSONJS(loc.ActiveSlotsLabel),
		QueuePrefixJSON:      mustJSONJS(loc.QueuePositionPrefix),
		QueueWaitingJSON:     mustJSONJS(loc.QueueWaitingSuffix),
		ReasonLabelsJSON:     mustJSONJS(reasonLabels),
		MaintHeadingJSON:     mustJSONJS(loc.MaintenanceHeading),
		MaintDetailJSON:      mustJSONJS(loc.MaintenanceDetail),
	})
}

func (p *AcademyProxy) handleStartingPage(w http.ResponseWriter, r *http.Request, ident Identity) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	loc := detectLocale(r)
	p.clearRecentlyEnded(ident.UserHash)
	resp, err := p.agent.Call(r.Context(), AgentRequest{
		Verb:     "ensure",
		UserHash: ident.UserHash,
		Username: ident.Username,
		Groups:   ident.Groups,
		AuthMode: ident.AuthMode,
		Retry:    r.URL.Query().Get("retry") == "1",
	})
	if err == nil && resp.Status == "ready" {
		if resp.UpstreamHost != "" {
			port := resp.UpstreamPort
			if port <= 0 {
				port = 8282
			}
			p.setCachedRoute(ident.UserHash, resp.UpstreamHost, port, resp.TunnelSecret)
		}
		http.Redirect(w, r, "/", http.StatusFound)
		return
	}
	if err == nil && resp.Status == "maintenance" {
		retryAfter := maxInt(resp.RetryAfterSeconds, 30)
		w.Header().Set("Retry-After", strconv.Itoa(retryAfter))
		renderHTML(w, http.StatusServiceUnavailable, maintenanceTmpl, struct {
			Loc    localeStrings
			Reason string
		}{Loc: loc, Reason: resp.DrainReason})
		return
	}
	if err == nil && resp.Status == "capacity_full" {
		p.renderCapacityWaitingRoom(w, loc, resp)
		return
	}
	if err == nil && resp.Status == "error" {
		w.Header().Set("Retry-After", "5")
		renderHTML(w, http.StatusServiceUnavailable, sessionErrorTmpl, struct {
			Loc      localeStrings
			Detail   string
			RetryURL string
		}{Loc: loc, Detail: loc.ProvisionErrorDetail, RetryURL: "/_academy/starting?retry=1&lang=" + loc.LangCode})
		return
	}
	phase := "starting_oscar"
	active := 0
	maxSess := 0
	if err == nil {
		if resp.Phase != "" {
			phase = resp.Phase
		}
		active = resp.ActiveSessions
		maxSess = effectiveMaxOrMax(resp)
	}
	phaseLabels := map[string]string{
		"queued":            loc.PhaseQueued,
		"creating_network":  loc.PhaseNetwork,
		"starting_postgres": loc.PhasePostgres,
		"starting_oscar":    loc.PhaseOscar,
		"ready":             loc.PhaseReady,
		"generic":           loc.PhaseGeneric,
	}
	renderHTML(w, http.StatusOK, startingTmpl, struct {
		Loc               localeStrings
		InitialPhaseLabel string
		ActiveSessions    int
		MaxSessions       int
		PhaseLabelsJSON   template.JS
		CapHeadingJSON    template.JS
		CapDetailJSON     template.JS
		MaintHeadingJSON  template.JS
		MaintDetailJSON   template.JS
		ErrHeadingJSON    template.JS
		SlotsLabelJSON    template.JS
		RetryURLJSON      template.JS
	}{
		Loc:               loc,
		InitialPhaseLabel: phaseLabelFor(loc, phase),
		ActiveSessions:    active,
		MaxSessions:       maxSess,
		PhaseLabelsJSON:   mustJSONJS(phaseLabels),
		CapHeadingJSON:    mustJSONJS(loc.CapacityHeading),
		CapDetailJSON:     mustJSONJS(loc.CapacityDetail),
		MaintHeadingJSON:  mustJSONJS(loc.MaintenanceHeading),
		MaintDetailJSON:   mustJSONJS(loc.MaintenanceDetail),
		ErrHeadingJSON:    mustJSONJS(loc.ErrorHeading),
		SlotsLabelJSON:    mustJSONJS(loc.ActiveSlotsLabel),
		RetryURLJSON:      mustJSONJS("/_academy/starting?retry=1&lang=" + loc.LangCode),
	})
}

func (p *AcademyProxy) handleAPIStatus(w http.ResponseWriter, r *http.Request, ident Identity) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method_not_allowed"})
		return
	}
	verb := "status"
	if r.URL.Query().Get("ensure") == "1" && !p.isRecentlyEnded(ident.UserHash) {
		verb = "ensure"
	}
	resp, err := p.agent.Call(r.Context(), AgentRequest{
		Verb:     verb,
		UserHash: ident.UserHash,
		Username: ident.Username,
		Groups:   ident.Groups,
		AuthMode: ident.AuthMode,
		Retry:    r.URL.Query().Get("retry") == "1",
	})
	if err != nil {
		w.Header().Set("Retry-After", "5")
		writeJSON(w, http.StatusServiceUnavailable, PublicStatusResponse{
			AcademyMode:       true,
			AuthMode:          p.cfg.AuthMode,
			Status:            "error",
			Phase:             "agent_unavailable",
			Username:          ident.Username,
			RetryAfterSeconds: 5,
			Error:             "academy host agent unavailable",
		})
		return
	}
	if resp.Status == "ready" && resp.UpstreamHost != "" {
		port := resp.UpstreamPort
		if port <= 0 {
			port = 8282
		}
		p.setCachedRoute(ident.UserHash, resp.UpstreamHost, port, resp.TunnelSecret)
	} else {
		p.evictCachedRoute(ident.UserHash)
	}
	pub := PublicStatusResponse{
		AcademyMode:           true,
		AuthMode:              p.cfg.AuthMode,
		Status:                resp.Status,
		Phase:                 resp.Phase,
		Username:              ident.Username,
		ActiveSessions:        resp.ActiveSessions,
		MaxSessions:           resp.MaxSessions,
		ConfiguredMaxSessions: resp.ConfiguredMaxSessions,
		EffectiveMaxSessions:  effectiveMaxOrMax(resp),
		LimitingFactor:        resp.LimitingFactor,
		CapacityReason:        resp.CapacityReason,
		WaitingCount:          resp.WaitingCount,
		QueuePosition:         resp.QueuePosition,
		QueueLength:           resp.QueueLength,
		IdleTTLSeconds:        resp.IdleTTLSeconds,
		MaxTTLSeconds:         resp.MaxTTLSeconds,
		StartedAtEpoch:        resp.StartedAtEpoch,
		ExpiresAtEpoch:        resp.ExpiresAtEpoch,
		IdleExpiresEpoch:      resp.IdleExpiresEpoch,
		Draining:              resp.Draining,
		DrainReason:           resp.DrainReason,
		DrainDeadlineEpoch:    resp.DrainDeadlineEpoch,
		RetryAfterSeconds:     maxInt(resp.RetryAfterSeconds, 2),
		Error:                 sanitizePublicError(resp.Status, resp.Error),
	}
	writeJSON(w, http.StatusOK, pub)
}

func (p *AcademyProxy) handleSessionReset(w http.ResponseWriter, r *http.Request, ident Identity) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method_not_allowed"})
		return
	}
	if !p.verifySameOriginCSRF(r) {
		writeJSON(w, http.StatusForbidden, map[string]string{"error": "csrf_verification_failed"})
		return
	}
	p.clearRecentlyEnded(ident.UserHash)
	resp, err := p.agent.Call(r.Context(), AgentRequest{
		Verb:     "reset",
		UserHash: ident.UserHash,
		Username: ident.Username,
		Groups:   ident.Groups,
		AuthMode: ident.AuthMode,
	})
	if err != nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"ok": false, "error": "reset_failed"})
		return
	}
	p.clearTouch(ident.UserHash)
	p.evictCachedRoute(ident.UserHash)
	expireCookie(w, oscarSessionCookieName, p.isHTTPS(r))
	if resp.Status == "maintenance" {
		retryAfter := maxInt(resp.RetryAfterSeconds, 30)
		w.Header().Set("Retry-After", strconv.Itoa(retryAfter))
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{
			"ok":                false,
			"status":            "maintenance",
			"reason":            resp.DrainReason,
			"retryAfterSeconds": retryAfter,
		})
		return
	}
	if resp.Status == "capacity_full" {
		w.Header().Set("Retry-After", strconv.Itoa(maxInt(resp.RetryAfterSeconds, 5)))
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{
			"ok":                false,
			"status":            "capacity_full",
			"activeSessions":    resp.ActiveSessions,
			"maxSessions":       resp.MaxSessions,
			"retryAfterSeconds": maxInt(resp.RetryAfterSeconds, 5),
		})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":          true,
		"status":      resp.Status,
		"redirectUrl": "/_academy/starting",
	})
}

func (p *AcademyProxy) handleSessionEnd(w http.ResponseWriter, r *http.Request, ident Identity) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method_not_allowed"})
		return
	}
	if !p.verifySameOriginCSRF(r) {
		writeJSON(w, http.StatusForbidden, map[string]string{"error": "csrf_verification_failed"})
		return
	}
	// Mark ended and evict route BEFORE invoking stop so concurrent in-flight
	// SPA API/WebSocket/reload requests arriving during teardown cannot use
	// stale cached routes or respawn a ghost session.
	p.clearTouch(ident.UserHash)
	p.evictCachedRoute(ident.UserHash)
	p.markRecentlyEnded(ident.UserHash)
	_, err := p.agent.Call(r.Context(), AgentRequest{
		Verb:     "stop",
		UserHash: ident.UserHash,
	})
	if err != nil {
		p.clearRecentlyEnded(ident.UserHash)
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"ok": false, "error": "stop_failed"})
		return
	}
	// Refresh cooldown expiry from teardown completion so the full grace window applies.
	p.markRecentlyEnded(ident.UserHash)
	expireCookie(w, oscarSessionCookieName, p.isHTTPS(r))
	expireCookie(w, sessionCookieName, p.isHTTPS(r))
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":          true,
		"status":      "stopped",
		"redirectUrl": "/_academy/ended",
	})
}

func expireCookie(w http.ResponseWriter, name string, secure bool) {
	http.SetCookie(w, &http.Cookie{
		Name:     name,
		Value:    "",
		Path:     "/",
		HttpOnly: true,
		Secure:   secure,
		SameSite: http.SameSiteLaxMode,
		MaxAge:   -1,
		Expires:  time.Unix(0, 0),
	})
}

func (p *AcademyProxy) handleProxyRequest(w http.ResponseWriter, r *http.Request, ident Identity) {
	topLevelNav := isTopLevelHTMLNavigation(r)
	if topLevelNav && r.URL.Query().Get("fresh") == "1" {
		p.clearRecentlyEnded(ident.UserHash)
	}

	if !p.isRecentlyEnded(ident.UserHash) {
		if cached, ok := p.getCachedRoute(ident.UserHash); ok {
			if !isPassivePollingPath(r.URL.Path) {
				p.maybeTouchAsync(ident.UserHash)
			}
			p.forwardToSession(w, r, ident, cached.upstreamHost, cached.upstreamPort, cached.tunnelSecret)
			return
		}
	}

	if topLevelNav && p.isRecentlyEnded(ident.UserHash) {
		w.Header().Set("Cache-Control", "no-store")
		http.Redirect(w, r, "/_academy/ended", http.StatusFound)
		return
	}

	// Only top-level interactive HTML document navigations may provision a new
	// container via "ensure". All API/XHR/WebSocket/subresource requests query
	// "status" so in-flight background traffic after End Session can never
	// respawn a ghost container pair.
	verb := "status"
	if topLevelNav {
		verb = "ensure"
	}

	resp, err := p.agent.Call(r.Context(), AgentRequest{
		Verb:     verb,
		UserHash: ident.UserHash,
		Username: ident.Username,
		Groups:   ident.Groups,
		AuthMode: ident.AuthMode,
	})
	if err != nil {
		w.Header().Set("Retry-After", "5")
		if wantsHTML(r) {
			loc := detectLocale(r)
			renderHTML(w, http.StatusServiceUnavailable, sessionErrorTmpl, struct {
				Loc      localeStrings
				Detail   string
				RetryURL string
			}{Loc: loc, Detail: loc.AgentUnavailableDetail, RetryURL: "/_academy/starting?retry=1&lang=" + loc.LangCode})
			return
		}
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{
			"status":            "error",
			"retryAfterSeconds": 5,
			"error":             "academy_agent_unavailable",
		})
		return
	}

	switch resp.Status {
	case "ready":
		if p.isRecentlyEnded(ident.UserHash) {
			p.evictCachedRoute(ident.UserHash)
			writeJSON(w, http.StatusServiceUnavailable, map[string]any{
				"status": "session_ended",
				"error":  "session_not_active",
			})
			return
		}
		if resp.UpstreamHost == "" {
			w.Header().Set("Retry-After", "2")
			writeJSON(w, http.StatusServiceUnavailable, map[string]any{"status": "starting", "retryAfterSeconds": 2})
			return
		}
		port := resp.UpstreamPort
		if port <= 0 {
			port = 8282
		}
		p.setCachedRoute(ident.UserHash, resp.UpstreamHost, port, resp.TunnelSecret)
		if !isPassivePollingPath(r.URL.Path) {
			p.maybeTouchAsync(ident.UserHash)
		}
		p.forwardToSession(w, r, ident, resp.UpstreamHost, port, resp.TunnelSecret)

	case "starting":
		p.evictCachedRoute(ident.UserHash)
		retryAfter := maxInt(resp.RetryAfterSeconds, 2)
		if wantsHTML(r) {
			w.Header().Set("Cache-Control", "no-store")
			http.Redirect(w, r, "/_academy/starting", http.StatusFound)
			return
		}
		w.Header().Set("Retry-After", strconv.Itoa(retryAfter))
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{
			"status":            "starting",
			"phase":             resp.Phase,
			"retryAfterSeconds": retryAfter,
		})

	case "stopped", "none", "not_found":
		p.evictCachedRoute(ident.UserHash)
		if wantsHTML(r) {
			w.Header().Set("Cache-Control", "no-store")
			http.Redirect(w, r, "/_academy/ended", http.StatusFound)
			return
		}
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{
			"status": "session_ended",
			"error":  "session_not_active",
		})

	case "maintenance":
		p.evictCachedRoute(ident.UserHash)
		retryAfter := maxInt(resp.RetryAfterSeconds, 30)
		w.Header().Set("Retry-After", strconv.Itoa(retryAfter))
		if wantsHTML(r) {
			loc := detectLocale(r)
			renderHTML(w, http.StatusServiceUnavailable, maintenanceTmpl, struct {
				Loc    localeStrings
				Reason string
			}{Loc: loc, Reason: resp.DrainReason})
			return
		}
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{
			"status":            "maintenance",
			"reason":            resp.DrainReason,
			"retryAfterSeconds": retryAfter,
		})

	case "capacity_full":
		if wantsHTML(r) {
			loc := detectLocale(r)
			p.renderCapacityWaitingRoom(w, loc, resp)
			return
		}
		retryAfter := maxInt(resp.RetryAfterSeconds, 5)
		w.Header().Set("Retry-After", strconv.Itoa(retryAfter))
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{
			"status":                "capacity_full",
			"activeSessions":        resp.ActiveSessions,
			"maxSessions":           resp.MaxSessions,
			"configuredMaxSessions": resp.ConfiguredMaxSessions,
			"effectiveMaxSessions":  effectiveMaxOrMax(resp),
			"capacityReason":        resp.CapacityReason,
			"queuePosition":         resp.QueuePosition,
			"queueLength":           resp.QueueLength,
			"retryAfterSeconds":     retryAfter,
		})

	default:
		w.Header().Set("Retry-After", "5")
		if wantsHTML(r) {
			loc := detectLocale(r)
			renderHTML(w, http.StatusServiceUnavailable, sessionErrorTmpl, struct {
				Loc      localeStrings
				Detail   string
				RetryURL string
			}{Loc: loc, Detail: loc.ProvisionErrorDetail, RetryURL: "/_academy/starting?retry=1&lang=" + loc.LangCode})
			return
		}
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{
			"status":            "error",
			"retryAfterSeconds": 5,
			"error":             resp.Error,
		})
	}
}

func (p *AcademyProxy) maybeTouchAsync(userHash string) {
	now := p.now()
	p.touchMu.Lock()
	last, ok := p.lastTouch[userHash]
	if ok && now.Sub(last) < p.cfg.TouchDebounce {
		p.touchMu.Unlock()
		return
	}
	p.lastTouch[userHash] = now
	p.touchMu.Unlock()

	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_, _ = p.agent.Call(ctx, AgentRequest{
			Verb:     "touch",
			UserHash: userHash,
		})
	}()
}

func (p *AcademyProxy) clearTouch(userHash string) {
	p.touchMu.Lock()
	delete(p.lastTouch, userHash)
	p.touchMu.Unlock()
}

func (p *AcademyProxy) getCachedRoute(userHash string) (cachedRoute, bool) {
	if p.cfg.RouteCacheTTL <= 0 {
		return cachedRoute{}, false
	}
	now := p.now()
	p.routeMu.RLock()
	entry, ok := p.routeCache[userHash]
	p.routeMu.RUnlock()
	if !ok || !now.Before(entry.expiresAt) {
		return cachedRoute{}, false
	}
	return entry, true
}

func (p *AcademyProxy) setCachedRoute(userHash, host string, port int, tunnelSecret string) {
	if p.cfg.RouteCacheTTL <= 0 || host == "" {
		return
	}
	entry := cachedRoute{
		upstreamHost: host,
		upstreamPort: port,
		tunnelSecret: tunnelSecret,
		expiresAt:    p.now().Add(p.cfg.RouteCacheTTL),
	}
	p.routeMu.Lock()
	p.routeCache[userHash] = entry
	p.routeMu.Unlock()
}

func (p *AcademyProxy) evictCachedRoute(userHash string) {
	p.routeMu.Lock()
	delete(p.routeCache, userHash)
	p.routeMu.Unlock()
}

func (p *AcademyProxy) markRecentlyEnded(userHash string) {
	now := p.now()
	p.endedMu.Lock()
	if len(p.recentlyEnded) > 256 {
		for k, exp := range p.recentlyEnded {
			if !now.Before(exp) {
				delete(p.recentlyEnded, k)
			}
		}
	}
	p.recentlyEnded[userHash] = now.Add(p.cfg.RecentlyEndedTTL)
	p.endedMu.Unlock()
}

func (p *AcademyProxy) clearRecentlyEnded(userHash string) {
	p.endedMu.Lock()
	delete(p.recentlyEnded, userHash)
	p.endedMu.Unlock()
}

func (p *AcademyProxy) isRecentlyEnded(userHash string) bool {
	now := p.now()
	p.endedMu.Lock()
	defer p.endedMu.Unlock()
	exp, ok := p.recentlyEnded[userHash]
	if !ok {
		return false
	}
	if !now.Before(exp) {
		delete(p.recentlyEnded, userHash)
		return false
	}
	return true
}

func (p *AcademyProxy) forwardToSession(w http.ResponseWriter, r *http.Request, ident Identity, host string, port int, tunnelSecret string) {
	targetURL := &url.URL{
		Scheme: "http",
		Host:   net.JoinHostPort(host, strconv.Itoa(port)),
	}
	behindHTTPS := p.isHTTPS(r)
	publicHost := r.Host

	if r.Body != nil && (r.Method == http.MethodPost || r.Method == http.MethodPut || r.Method == http.MethodPatch) {
		r.Body = http.MaxBytesReader(w, r.Body, maxBodyBytesForPath(r.URL.Path))
	}

	rp := &httputil.ReverseProxy{
		Transport:     p.transport,
		FlushInterval: -1,
		Rewrite: func(pr *httputil.ProxyRequest) {
			pr.SetURL(targetURL)
			pr.Out.Host = publicHost
			pr.SetXForwarded()

			pr.Out.Header.Del("X-Oscar-Academy-Secret")
			pr.Out.Header.Del(p.cfg.ProxySecretHeader)
			pr.Out.Header.Set("X-Oscar-Tunnel-Secret", tunnelSecret)
			pr.Out.Header.Set("X-Oscar-Academy-User", ident.Username)
			pr.Out.Header.Set("X-Oscar-Academy-Groups", ident.Groups)
			pr.Out.Header.Set("X-Forwarded-Host", publicHost)
			if behindHTTPS {
				pr.Out.Header.Set("X-Forwarded-Proto", "https")
			} else {
				pr.Out.Header.Set("X-Forwarded-Proto", "http")
			}
			if _, ok := pr.Out.Header["User-Agent"]; !ok {
				pr.Out.Header.Set("User-Agent", "")
			}
		},
		ModifyResponse: func(resp *http.Response) error {
			if behindHTTPS {
				if loc := resp.Header.Get("Location"); len(loc) >= 7 && strings.EqualFold(loc[:7], "http://") {
					resp.Header.Set("Location", "https://"+loc[7:])
				}
				if !p.cfg.SelfSignedTLS && resp.Header.Get("Strict-Transport-Security") == "" {
					resp.Header.Set("Strict-Transport-Security", "max-age=31536000")
				}
			}
			if resp.Header.Get("X-Content-Type-Options") == "" {
				resp.Header.Set("X-Content-Type-Options", "nosniff")
			}
			if resp.Header.Get("Referrer-Policy") == "" {
				resp.Header.Set("Referrer-Policy", "no-referrer")
			}
			if resp.Header.Get("X-Frame-Options") == "" {
				resp.Header.Set("X-Frame-Options", "SAMEORIGIN")
			}
			reqPath := ""
			if resp.Request != nil && resp.Request.URL != nil {
				reqPath = resp.Request.URL.Path
			}
			if resp.StatusCode == http.StatusOK && strings.HasPrefix(reqPath, "/_next/static/") && resp.Header.Get("Cache-Control") == "" {
				resp.Header.Set("Cache-Control", "private, max-age=31536000, immutable")
			}
			isViewerPath := !strings.HasPrefix(reqPath, "/sensorhub/") && reqPath != "/sensorhub" && !strings.HasPrefix(reqPath, "/login") && reqPath != "/healthz"
			if isViewerPath && resp.Header.Get("Content-Security-Policy") == "" {
				resp.Header.Set("Content-Security-Policy", oscarViewerCSP)
			}
			return nil
		},
		ErrorHandler: func(rw http.ResponseWriter, req *http.Request, err error) {
			if errors.Is(req.Context().Err(), context.Canceled) {
				return
			}
			p.evictCachedRoute(ident.UserHash)
			if p.isRecentlyEnded(ident.UserHash) {
				if wantsHTML(req) {
					rw.Header().Set("Cache-Control", "no-store")
					http.Redirect(rw, req, "/_academy/ended", http.StatusFound)
					return
				}
				writeJSON(rw, http.StatusServiceUnavailable, map[string]any{
					"status": "session_ended",
					"error":  "session_not_active",
				})
				return
			}
			rw.Header().Set("Retry-After", "2")
			if wantsHTML(req) {
				http.Redirect(rw, req, "/_academy/starting", http.StatusFound)
				return
			}
			writeJSON(rw, http.StatusServiceUnavailable, map[string]any{
				"status":            "starting",
				"retryAfterSeconds": 2,
			})
		},
	}

	rp.ServeHTTP(w, r)
}

func maxInt(a, b int) int {
	if a > b {
		return a
	}
	return b
}

func readTrimmedSecretFile(path string) ([]byte, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return bytes.TrimSpace(raw), nil
}

func readRawKeyFile(path string) ([]byte, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	if len(raw) >= minCookieKeyLen {
		return raw, nil
	}
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) >= minCookieKeyLen {
		return trimmed, nil
	}
	return nil, fmt.Errorf("key file %s is shorter than %d bytes", path, minCookieKeyLen)
}

func resolveListenAddr(spec, edgeIface string) (string, error) {
	spec = strings.TrimSpace(spec)
	if spec == "" {
		spec = defaultListenAddr
	}
	if !strings.HasPrefix(spec, "edge:") {
		return spec, nil
	}
	port := strings.TrimPrefix(spec, "edge:")
	if port == "" {
		return "", errors.New("missing port in edge:<port> listen address")
	}
	if edgeIface == "" {
		edgeIface = defaultEdgeInterface
	}
	iface, err := net.InterfaceByName(edgeIface)
	if err != nil {
		return "", fmt.Errorf("lookup edge interface %q: %w", edgeIface, err)
	}
	addrs, err := iface.Addrs()
	if err != nil {
		return "", fmt.Errorf("list addresses on %q: %w", edgeIface, err)
	}
	for _, addr := range addrs {
		var ip net.IP
		switch v := addr.(type) {
		case *net.IPNet:
			ip = v.IP
		case *net.IPAddr:
			ip = v.IP
		}
		if ip == nil {
			continue
		}
		if v4 := ip.To4(); v4 != nil && !v4.IsLoopback() {
			return net.JoinHostPort(v4.String(), port), nil
		}
	}
	return "", fmt.Errorf("no non-loopback IPv4 address found on edge interface %q", edgeIface)
}

func isSelfSignedCertFile(path string) bool {
	raw, err := os.ReadFile(path)
	if err != nil {
		return false
	}
	block, _ := pem.Decode(raw)
	if block == nil {
		return false
	}
	cert, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		return false
	}
	if cert.Subject.String() != cert.Issuer.String() {
		return false
	}
	return cert.CheckSignatureFrom(cert) == nil
}

func loadConfigFromEnv() (Config, error) {
	mode := strings.ToLower(strings.TrimSpace(os.Getenv("ACADEMY_AUTH_MODE")))
	if mode == "" {
		mode = "standalone"
	}
	listenSpec := strings.TrimSpace(os.Getenv("ACADEMY_LISTEN_ADDR"))
	if listenSpec == "" {
		listenSpec = defaultListenAddr
	}
	edgeIface := strings.TrimSpace(os.Getenv("ACADEMY_EDGE_INTERFACE"))
	if edgeIface == "" {
		edgeIface = defaultEdgeInterface
	}
	agentSock := strings.TrimSpace(os.Getenv("ACADEMY_AGENT_SOCKET"))
	if agentSock == "" {
		agentSock = defaultAgentSocket
	}
	tlsCert := strings.TrimSpace(os.Getenv("ACADEMY_TLS_CERT_FILE"))
	tlsKey := strings.TrimSpace(os.Getenv("ACADEMY_TLS_KEY_FILE"))
	if (tlsCert == "") != (tlsKey == "") {
		return Config{}, errors.New("both ACADEMY_TLS_CERT_FILE and ACADEMY_TLS_KEY_FILE must be set together")
	}

	trustHTTPS := tlsCert != "" || mode == "hub"
	if v := strings.TrimSpace(os.Getenv("ACADEMY_TRUST_HTTPS")); v != "" {
		trustHTTPS = strings.EqualFold(v, "true") || v == "1"
	}

	cookieTTLSec := defaultCookieTTLSeconds
	if v := strings.TrimSpace(os.Getenv("ACADEMY_COOKIE_TTL_SECONDS")); v != "" {
		if parsed, err := strconv.Atoi(v); err == nil && parsed >= 300 {
			cookieTTLSec = parsed
		}
	}
	rateLimit := defaultLoginRatePerMin
	if v := strings.TrimSpace(os.Getenv("ACADEMY_LOGIN_RATE_LIMIT")); v != "" {
		if parsed, err := strconv.Atoi(v); err == nil && parsed >= 1 {
			rateLimit = parsed
		}
	}

	selfSignedTLS := mode == "standalone" && tlsCert != "" && isSelfSignedCertFile(tlsCert)
	if v := strings.TrimSpace(os.Getenv("ACADEMY_DISABLE_HSTS")); v != "" {
		selfSignedTLS = strings.EqualFold(v, "true") || v == "1"
	}

	cfg := Config{
		AuthMode:          mode,
		ListenAddr:        listenSpec,
		EdgeInterface:     edgeIface,
		AgentSocket:       agentSock,
		TLSCertFile:       tlsCert,
		TLSKeyFile:        tlsKey,
		TrustHTTPS:        trustHTTPS,
		SelfSignedTLS:     selfSignedTLS,
		OscarVersion:      strings.TrimSpace(os.Getenv("OSCAR_VERSION")),
		ProxySecretHeader: strings.TrimSpace(os.Getenv("ACADEMY_PROXY_SECRET_HEADER")),
		ProxyUserHeader:   strings.TrimSpace(os.Getenv("ACADEMY_PROXY_USER_HEADER")),
		ProxyUIDHeader:    strings.TrimSpace(os.Getenv("ACADEMY_PROXY_UID_HEADER")),
		ProxyGroupsHeader: strings.TrimSpace(os.Getenv("ACADEMY_PROXY_GROUPS_HEADER")),
		CookieTTL:         time.Duration(cookieTTLSec) * time.Second,
		LoginRateLimit:    rateLimit,
		TouchDebounce:     defaultTouchDebounce,
		AgentTimeout:      15 * time.Second,
	}

	switch mode {
	case "hub":
		path := strings.TrimSpace(os.Getenv("ACADEMY_HUB_SECRET_FILE"))
		if path == "" {
			return Config{}, errors.New("ACADEMY_HUB_SECRET_FILE is required in hub mode")
		}
		sec, err := readTrimmedSecretFile(path)
		if err != nil {
			return Config{}, fmt.Errorf("read ACADEMY_HUB_SECRET_FILE: %w", err)
		}
		cfg.HubSecret = sec
	case "proxy-headers":
		path := strings.TrimSpace(os.Getenv("ACADEMY_PROXY_SECRET_FILE"))
		if path == "" {
			path = strings.TrimSpace(os.Getenv("ACADEMY_HUB_SECRET_FILE"))
		}
		if path == "" {
			return Config{}, errors.New("ACADEMY_PROXY_SECRET_FILE is required in proxy-headers mode")
		}
		sec, err := readTrimmedSecretFile(path)
		if err != nil {
			return Config{}, fmt.Errorf("read ACADEMY_PROXY_SECRET_FILE: %w", err)
		}
		cfg.HubSecret = sec
	case "standalone":
		codePath := strings.TrimSpace(os.Getenv("ACADEMY_ACCESS_CODE_FILE"))
		if codePath == "" {
			return Config{}, errors.New("ACADEMY_ACCESS_CODE_FILE is required in standalone mode")
		}
		code, err := readTrimmedSecretFile(codePath)
		if err != nil {
			return Config{}, fmt.Errorf("read ACADEMY_ACCESS_CODE_FILE: %w", err)
		}
		cfg.AccessCode = code
		cfg.AccessCodeFile = codePath

		keyPath := strings.TrimSpace(os.Getenv("ACADEMY_COOKIE_KEY_FILE"))
		if keyPath == "" {
			keyPath = "/run/oscar-academy/cookie-key.bin"
		}
		key, err := readRawKeyFile(keyPath)
		if err != nil {
			return Config{}, fmt.Errorf("read ACADEMY_COOKIE_KEY_FILE: %w", err)
		}
		cfg.CookieKey = key
	}

	return cfg, nil
}

func runHealthcheck(customURL string) int {
	target := strings.TrimSpace(customURL)
	if target == "" {
		listenSpec := strings.TrimSpace(os.Getenv("ACADEMY_LISTEN_ADDR"))
		edgeIface := strings.TrimSpace(os.Getenv("ACADEMY_EDGE_INTERFACE"))
		addr, err := resolveListenAddr(listenSpec, edgeIface)
		if err != nil {
			log.Printf("healthcheck resolve error: %v", err)
			return 1
		}
		scheme := "http"
		if strings.TrimSpace(os.Getenv("ACADEMY_TLS_CERT_FILE")) != "" {
			scheme = "https"
		}
		host, port, err := net.SplitHostPort(addr)
		if err == nil && (host == "" || host == "0.0.0.0" || host == "::") {
			addr = net.JoinHostPort("127.0.0.1", port)
		}
		target = fmt.Sprintf("%s://%s/_academy/healthz", scheme, addr)
	}

	client := &http.Client{
		Timeout: 4 * time.Second,
		Transport: &http.Transport{
			TLSClientConfig: &tls.Config{InsecureSkipVerify: true}, // loopback self-probe only
		},
	}
	resp, err := client.Get(target)
	if err != nil {
		log.Printf("healthcheck request failed: %v", err)
		return 1
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		log.Printf("healthcheck unexpected status: %d", resp.StatusCode)
		return 1
	}
	return 0
}

func main() {
	healthcheck := flag.Bool("healthcheck", false, "probe /_academy/healthz on the configured listen address")
	healthcheckURL := flag.String("healthcheck-url", "", "optional explicit URL for -healthcheck")
	flag.Parse()

	if *healthcheck {
		os.Exit(runHealthcheck(*healthcheckURL))
	}

	cfg, err := loadConfigFromEnv()
	if err != nil {
		log.Fatalf("configuration error: %v", err)
	}

	bindAddr, err := resolveListenAddr(cfg.ListenAddr, cfg.EdgeInterface)
	if err != nil {
		log.Fatalf("listen address error: %v", err)
	}

	agent := &UnixAgentClient{
		SocketPath: cfg.AgentSocket,
		Timeout:    cfg.AgentTimeout,
	}
	handler, err := NewAcademyProxy(cfg, agent)
	if err != nil {
		log.Fatalf("proxy initialization error: %v", err)
	}

	srv := &http.Server{
		Addr:              bindAddr,
		Handler:           handler,
		ReadHeaderTimeout: 15 * time.Second,
		IdleTimeout:       120 * time.Second,
		TLSConfig: &tls.Config{
			MinVersion: tls.VersionTLS12,
		},
	}

	ln, err := net.Listen("tcp", bindAddr)
	if err != nil {
		log.Fatalf("failed to bind %s: %v", bindAddr, err)
	}

	sighupCh := make(chan os.Signal, 1)
	signal.Notify(sighupCh, syscall.SIGHUP)
	go func() {
		for range sighupCh {
			handler.reloadAccessCode()
		}
	}()

	stopCh := make(chan os.Signal, 1)
	signal.Notify(stopCh, syscall.SIGTERM, syscall.SIGINT)
	go func() {
		<-stopCh
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = srv.Shutdown(ctx)
	}()

	log.Printf("oscar-academy-proxy listening on %s (mode=%s, tls=%v)", bindAddr, cfg.AuthMode, cfg.TLSCertFile != "")
	if cfg.TLSCertFile != "" {
		err = srv.ServeTLS(ln, cfg.TLSCertFile, cfg.TLSKeyFile)
	} else {
		err = srv.Serve(ln)
	}
	if err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatalf("server error: %v", err)
	}
}
