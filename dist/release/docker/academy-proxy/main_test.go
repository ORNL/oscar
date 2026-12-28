package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"html"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"
)

type fakeAgent struct {
	mu      sync.Mutex
	calls   []AgentRequest
	handler func(req AgentRequest) (AgentResponse, error)
}

func (f *fakeAgent) Call(_ context.Context, req AgentRequest) (AgentResponse, error) {
	f.mu.Lock()
	f.calls = append(f.calls, req)
	h := f.handler
	f.mu.Unlock()
	if h != nil {
		return h(req)
	}
	return AgentResponse{OK: true, Status: "starting", Phase: "starting_oscar", RetryAfterSeconds: 2}, nil
}

func (f *fakeAgent) countVerb(verb string) int {
	f.mu.Lock()
	defer f.mu.Unlock()
	n := 0
	for _, c := range f.calls {
		if c.Verb == verb {
			n++
		}
	}
	return n
}

func (f *fakeAgent) lastCall() (AgentRequest, bool) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if len(f.calls) == 0 {
		return AgentRequest{}, false
	}
	return f.calls[len(f.calls)-1], true
}

func testCookieKey() []byte {
	return []byte("0123456789abcdef0123456789abcdef0123456789abcdef")
}

func TestConfigFailClosed(t *testing.T) {
	if _, err := NewAcademyProxy(Config{AuthMode: "invalid"}, &fakeAgent{}); err == nil {
		t.Fatal("expected error for invalid auth mode")
	}
	if _, err := NewAcademyProxy(Config{AuthMode: "hub", HubSecret: []byte("too-short")}, &fakeAgent{}); err == nil {
		t.Fatal("expected error for short hub secret")
	}
	if _, err := NewAcademyProxy(Config{AuthMode: "standalone", AccessCode: []byte("short"), CookieKey: testCookieKey()}, &fakeAgent{}); err == nil {
		t.Fatal("expected error for short class access code")
	}
	if _, err := NewAcademyProxy(Config{AuthMode: "standalone", AccessCode: []byte("class-code-2026!"), CookieKey: []byte("short")}, &fakeAgent{}); err == nil {
		t.Fatal("expected error for short cookie key")
	}
}

func TestHealthzUnauthenticated(t *testing.T) {
	proxy, err := NewAcademyProxy(Config{
		AuthMode:  "hub",
		HubSecret: []byte("super-secret-hub-key-2026"),
	}, &fakeAgent{})
	if err != nil {
		t.Fatal(err)
	}
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/_academy/healthz", nil)
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 OK, got %d", rec.Code)
	}
	if strings.TrimSpace(rec.Body.String()) != "ok" {
		t.Fatalf("unexpected healthz body: %q", rec.Body.String())
	}
}

func TestHubAuthConstantTimeAndSpoofedHeaderStripping(t *testing.T) {
	var seenHeaders http.Header
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seenHeaders = r.Header.Clone()
		w.Header().Set("Location", "http://academy.example.org/dashboard/")
		w.WriteHeader(http.StatusFound)
	}))
	defer upstream.Close()
	u, _ := url.Parse(upstream.URL)
	host, portStr, _ := net.SplitHostPort(u.Host)
	var port int
	_, _ = json.Marshal(portStr)
	port = mustAtoi(t, portStr)

	agent := &fakeAgent{
		handler: func(req AgentRequest) (AgentResponse, error) {
			return AgentResponse{
				OK:           true,
				Status:       "ready",
				Phase:        "ready",
				UpstreamHost: host,
				UpstreamPort: port,
				TunnelSecret: "session-ephemeral-secret-999999",
				Username:     req.Username,
				UserHash:     req.UserHash,
			}, nil
		},
	}

	proxy, err := NewAcademyProxy(Config{
		AuthMode:   "hub",
		HubSecret:  []byte("super-secret-hub-key-2026"),
		TrustHTTPS: true,
	}, agent)
	if err != nil {
		t.Fatal(err)
	}

	// 1. Wrong Hub secret -> 403 Forbidden and ZERO agent calls.
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "https://academy.example.org/", nil)
	req.Header.Set("X-Oscar-Academy-Secret", "wrong-secret-hub-key-2026")
	req.Header.Set("X-Authentik-Username", "alice")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for wrong hub secret, got %d", rec.Code)
	}
	if agent.countVerb("ensure") != 0 {
		t.Fatalf("expected 0 agent ensure calls on failed secret")
	}

	// 2. Valid Hub secret but missing Authentik identity -> 401.
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "https://academy.example.org/", nil)
	req.Header.Set("X-Oscar-Academy-Secret", "super-secret-hub-key-2026")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for missing username/uid, got %d", rec.Code)
	}

	// 3. Valid Hub secret + spoofed internal headers -> stripped and replaced with verified values.
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "https://academy.example.org/dashboard", nil)
	req.Header.Set("X-Oscar-Academy-Secret", "super-secret-hub-key-2026")
	req.Header.Set("X-Authentik-Username", "Alice.Operator")
	req.Header.Set("X-Authentik-Uid", "uid-alice-42")
	req.Header.Set("X-Authentik-Groups", "oscar-trainees|shift-a")
	req.Header.Set("X-Oscar-Academy-User", "spoofed-root")
	req.Header.Set("X-Oscar-Academy-Groups", "spoofed-admins")
	req.Header.Set("X-Oscar-Tunnel-Secret", "spoofed-secret")
	proxy.ServeHTTP(rec, req)

	if rec.Code != http.StatusFound {
		t.Fatalf("expected 302 from upstream, got %d", rec.Code)
	}
	if got := rec.Header().Get("Location"); got != "https://academy.example.org/dashboard/" {
		t.Fatalf("expected http->https Location rewrite, got %q", got)
	}
	if got := seenHeaders.Get("X-Oscar-Academy-Secret"); got != "" {
		t.Fatalf("hub secret must never be forwarded upstream, got %q", got)
	}
	if got := seenHeaders.Get("X-Oscar-Academy-User"); got != "Alice.Operator" {
		t.Fatalf("expected verified user header Alice.Operator, got %q", got)
	}
	if got := seenHeaders.Get("X-Oscar-Academy-Groups"); got != "oscar-trainees|shift-a" {
		t.Fatalf("expected verified groups header, got %q", got)
	}
	if got := seenHeaders.Get("X-Oscar-Tunnel-Secret"); got != "session-ephemeral-secret-999999" {
		t.Fatalf("expected per-session tunnel secret, got %q", got)
	}

	expectedHash := computeUserHash("hub", "uid-alice-42")
	call, ok := agent.lastCall()
	if !ok {
		t.Fatal("expected agent call")
	}
	// Either ensure or async touch has the exact deterministic userHash.
	if call.UserHash != expectedHash {
		t.Fatalf("expected deterministic hash %s, got %s", expectedHash, call.UserHash)
	}
}

func TestProxyHeadersAuthMode(t *testing.T) {
	agent := &fakeAgent{
		handler: func(req AgentRequest) (AgentResponse, error) {
			return AgentResponse{OK: true, Status: "starting", Phase: "starting_postgres", RetryAfterSeconds: 2}, nil
		},
	}
	proxy, err := NewAcademyProxy(Config{
		AuthMode:          "proxy-headers",
		HubSecret:         []byte("custom-proxy-secret-987654"),
		ProxySecretHeader: "X-Custom-Edge-Secret",
		ProxyUserHeader:   "X-Remote-User",
		ProxyGroupsHeader: "X-Remote-Groups",
	}, agent)
	if err != nil {
		t.Fatal(err)
	}

	// Wrong secret -> 403
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/_academy/api/status", nil)
	req.Header.Set("X-Custom-Edge-Secret", "wrong-secret-0000000")
	req.Header.Set("X-Remote-User", "bob")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("expected 403, got %d", rec.Code)
	}

	// Valid secret + headers -> 200 sanitized status JSON (no tunnelSecret leaked)
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "/_academy/api/status", nil)
	req.Header.Set("X-Custom-Edge-Secret", "custom-proxy-secret-987654")
	req.Header.Set("X-Remote-User", "bob")
	req.Header.Set("X-Remote-Groups", "instructors")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d", rec.Code)
	}
	if strings.Contains(rec.Body.String(), "tunnelSecret") || strings.Contains(rec.Body.String(), "upstreamHost") {
		t.Fatalf("internal routing fields leaked in /_academy/api/status: %s", rec.Body.String())
	}
}

func TestStandaloneLoginCookieTamperExpiryAndRateLimit(t *testing.T) {
	now := time.Unix(1800000000, 0)
	agent := &fakeAgent{
		handler: func(req AgentRequest) (AgentResponse, error) {
			return AgentResponse{OK: true, Status: "starting", Phase: "creating_network", ActiveSessions: 1, MaxSessions: 4, RetryAfterSeconds: 2}, nil
		},
	}
	proxy, err := NewAcademyProxy(Config{
		AuthMode:       "standalone",
		AccessCode:     []byte("Academy-2026-Class!"),
		CookieKey:      testCookieKey(),
		CookieTTL:      1 * time.Hour,
		LoginRateLimit: 5,
		TrustHTTPS:     true,
		Now:            func() time.Time { return now },
	}, agent)
	if err != nil {
		t.Fatal(err)
	}

	// 1. Unauthenticated HTML request redirects to /_academy/login
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "https://academy.local/", nil)
	req.Header.Set("Accept", "text/html")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusFound || rec.Header().Get("Location") != "/_academy/login" {
		t.Fatalf("expected redirect to /_academy/login, got %d %q", rec.Code, rec.Header().Get("Location"))
	}

	// 2. GET /_academy/login supports 4 locales (e.g. Spanish)
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "https://academy.local/_academy/login?lang=es", nil)
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `lang="es"`) {
		t.Fatalf("expected Spanish login page, got %d", rec.Code)
	}

	// 3. Invalid trainee_id rejected (400)
	form := url.Values{"trainee_id": {"bad/id;rm"}, "access_code": {"Academy-2026-Class!"}}
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodPost, "https://academy.local/_academy/login", strings.NewReader(form.Encode()))
	req.RemoteAddr = "198.51.100.10:12345"
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid trainee_id, got %d", rec.Code)
	}

	// 4. Valid login mints HttpOnly; Secure; SameSite=Lax HMAC cookie
	form = url.Values{"trainee_id": {"trainee_01"}, "access_code": {"Academy-2026-Class!"}}
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodPost, "https://academy.local/_academy/login", strings.NewReader(form.Encode()))
	req.RemoteAddr = "198.51.100.11:22222"
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusSeeOther || rec.Header().Get("Location") != "/" {
		t.Fatalf("expected 303 redirect to /, got %d %q", rec.Code, rec.Header().Get("Location"))
	}
	var sessionCookie *http.Cookie
	for _, c := range rec.Result().Cookies() {
		if c.Name == sessionCookieName {
			sessionCookie = c
		}
	}
	if sessionCookie == nil {
		t.Fatal("missing OSCAR_ACADEMY_SESSION cookie")
	}
	if !sessionCookie.HttpOnly || !sessionCookie.Secure || sessionCookie.SameSite != http.SameSiteLaxMode {
		t.Fatalf("cookie missing security flags: HttpOnly=%v Secure=%v SameSite=%v", sessionCookie.HttpOnly, sessionCookie.Secure, sessionCookie.SameSite)
	}

	// 5. Valid cookie authenticates /_academy/api/status
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "https://academy.local/_academy/api/status", nil)
	req.AddCookie(sessionCookie)
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 with valid cookie, got %d", rec.Code)
	}

	// 6. Tampered cookie signature and tampered payload both rejected (401 on API)
	tampered := *sessionCookie
	last := sessionCookie.Value[len(sessionCookie.Value)-1]
	flipped := byte('A')
	if last == 'A' {
		flipped = 'B'
	}
	tampered.Value = sessionCookie.Value[:len(sessionCookie.Value)-1] + string(flipped)
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "https://academy.local/_academy/api/status", nil)
	req.AddCookie(&tampered)
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for tampered cookie signature, got %d", rec.Code)
	}
	parts := strings.Split(sessionCookie.Value, ".")
	if len(parts) != 3 {
		t.Fatalf("expected 3-part cookie, got %q", sessionCookie.Value)
	}
	tamperedPayload := *sessionCookie
	pLast := parts[1][len(parts[1])-1]
	pFlip := byte('A')
	if pLast == 'A' {
		pFlip = 'B'
	}
	tamperedPayload.Value = parts[0] + "." + parts[1][:len(parts[1])-1] + string(pFlip) + "." + parts[2]
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "https://academy.local/_academy/api/status", nil)
	req.AddCookie(&tamperedPayload)
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for tampered cookie payload, got %d", rec.Code)
	}

	// 7. Expired cookie rejected after TTL elapses
	now = now.Add(2 * time.Hour)
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "https://academy.local/_academy/api/status", nil)
	req.AddCookie(sessionCookie)
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for expired cookie, got %d", rec.Code)
	}

	// 8. Per-IP login rate limit (5/min -> 6th returns 429)
	badForm := url.Values{"trainee_id": {"trainee_02"}, "access_code": {"wrong-class-code-999"}}
	for i := 1; i <= 6; i++ {
		rec = httptest.NewRecorder()
		req = httptest.NewRequest(http.MethodPost, "https://academy.local/_academy/login", strings.NewReader(badForm.Encode()))
		req.RemoteAddr = "198.51.100.77:40000"
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		proxy.ServeHTTP(rec, req)
		if i <= 5 && rec.Code != http.StatusUnauthorized {
			t.Fatalf("attempt %d: expected 401, got %d", i, rec.Code)
		}
		if i == 6 && rec.Code != http.StatusTooManyRequests {
			t.Fatalf("attempt 6: expected 429 Too Many Requests, got %d", rec.Code)
		}
	}
}

func TestCSRFEnforcementOnResetAndEnd(t *testing.T) {
	agent := &fakeAgent{
		handler: func(req AgentRequest) (AgentResponse, error) {
			switch req.Verb {
			case "reset":
				return AgentResponse{OK: true, Status: "starting", Phase: "creating_network"}, nil
			case "stop":
				return AgentResponse{OK: true, Status: "stopped", Phase: "stopped"}, nil
			default:
				return AgentResponse{OK: true, Status: "ready"}, nil
			}
		},
	}
	proxy, err := NewAcademyProxy(Config{
		AuthMode:   "hub",
		HubSecret:  []byte("super-secret-hub-key-2026"),
		TrustHTTPS: true,
	}, agent)
	if err != nil {
		t.Fatal(err)
	}

	addAuth := func(req *http.Request) {
		req.Header.Set("X-Oscar-Academy-Secret", "super-secret-hub-key-2026")
		req.Header.Set("X-Authentik-Username", "carol")
	}

	// Missing X-Requested-With -> 403
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodPost, "https://academy.example.org/_academy/api/session/reset", nil)
	addAuth(req)
	req.Header.Set("Origin", "https://academy.example.org")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 without X-Requested-With, got %d", rec.Code)
	}

	// Cross-origin Origin -> 403
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodPost, "https://academy.example.org/_academy/api/session/reset", nil)
	addAuth(req)
	req.Header.Set("X-Requested-With", "XMLHttpRequest")
	req.Header.Set("Origin", "https://evil.example.net")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for cross-origin reset, got %d", rec.Code)
	}

	// Missing Origin and Referer -> 403
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodPost, "https://academy.example.org/_academy/api/session/end", nil)
	addAuth(req)
	req.Header.Set("X-Requested-With", "XMLHttpRequest")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 without Origin/Referer, got %d", rec.Code)
	}

	// Valid same-origin POST reset -> 200, expires OSCAR_SESSION, returns redirectUrl
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodPost, "https://academy.example.org/_academy/api/session/reset", nil)
	addAuth(req)
	req.Header.Set("X-Requested-With", "XMLHttpRequest")
	req.Header.Set("Origin", "https://academy.example.org")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 on valid reset, got %d (%s)", rec.Code, rec.Body.String())
	}
	if !strings.Contains(rec.Body.String(), `"redirectUrl":"/_academy/starting"`) {
		t.Fatalf("unexpected reset payload: %s", rec.Body.String())
	}
	foundExpiredOscar := false
	for _, c := range rec.Result().Cookies() {
		if c.Name == oscarSessionCookieName && c.MaxAge < 0 {
			foundExpiredOscar = true
		}
	}
	if !foundExpiredOscar {
		t.Fatal("expected OSCAR_SESSION cookie to be expired on reset")
	}

	// Valid same-origin POST end -> 200, expires both cookies, returns /_academy/ended
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodPost, "https://academy.example.org/_academy/api/session/end", nil)
	addAuth(req)
	req.Header.Set("X-Requested-With", "XMLHttpRequest")
	req.Header.Set("Origin", "https://academy.example.org")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"redirectUrl":"/_academy/ended"`) {
		t.Fatalf("unexpected end response: %d %s", rec.Code, rec.Body.String())
	}
	expiredNames := map[string]bool{}
	for _, c := range rec.Result().Cookies() {
		if c.MaxAge < 0 {
			expiredNames[c.Name] = true
		}
	}
	if !expiredNames[oscarSessionCookieName] || !expiredNames[sessionCookieName] {
		t.Fatalf("expected both OSCAR_SESSION and OSCAR_ACADEMY_SESSION expired, got %+v", expiredNames)
	}
}

func TestSplashHTMLVsXHR503AndCapacityFull(t *testing.T) {
	status := "starting"
	agent := &fakeAgent{
		handler: func(req AgentRequest) (AgentResponse, error) {
			if status == "capacity_full" {
				return AgentResponse{
					OK:                false,
					Status:            "capacity_full",
					ActiveSessions:    6,
					MaxSessions:       6,
					RetryAfterSeconds: 10,
				}, nil
			}
			return AgentResponse{
				OK:                true,
				Status:            "starting",
				Phase:             "starting_postgres",
				ActiveSessions:    2,
				MaxSessions:       6,
				RetryAfterSeconds: 2,
			}, nil
		},
	}
	proxy, err := NewAcademyProxy(Config{
		AuthMode:  "hub",
		HubSecret: []byte("super-secret-hub-key-2026"),
	}, agent)
	if err != nil {
		t.Fatal(err)
	}

	addAuth := func(req *http.Request) {
		req.Header.Set("X-Oscar-Academy-Secret", "super-secret-hub-key-2026")
		req.Header.Set("X-Authentik-Username", "dave")
	}

	// Browser HTML nav while starting -> 302 to /_academy/starting
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/", nil)
	addAuth(req)
	req.Header.Set("Accept", "text/html,application/xhtml+xml")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusFound || rec.Header().Get("Location") != "/_academy/starting" {
		t.Fatalf("expected 302 to /_academy/starting, got %d %q", rec.Code, rec.Header().Get("Location"))
	}

	// /_academy/starting renders boot splash polling every 1500ms
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "/_academy/starting?lang=fr", nil)
	addAuth(req)
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "1500") || !strings.Contains(rec.Body.String(), `lang="fr"`) {
		t.Fatalf("expected French boot splash with 1500ms poll, got %d", rec.Code)
	}

	// Non-HTML XHR/API while starting -> 503 + Retry-After: 2 + JSON
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "/sensorhub/api/systems", nil)
	addAuth(req)
	req.Header.Set("Accept", "application/json")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusServiceUnavailable || rec.Header().Get("Retry-After") != "2" {
		t.Fatalf("expected 503 Retry-After:2 for API during boot, got %d Retry-After=%q", rec.Code, rec.Header().Get("Retry-After"))
	}

	// Pool at capacity -> 503 both for HTML and XHR
	status = "capacity_full"
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "/", nil)
	addAuth(req)
	req.Header.Set("Accept", "text/html")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusServiceUnavailable || !strings.Contains(rec.Body.String(), "6 / 6") {
		t.Fatalf("expected 503 capacity HTML showing 6 / 6, got %d", rec.Code)
	}

	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "/sensorhub/api/systems", nil)
	addAuth(req)
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusServiceUnavailable || !strings.Contains(rec.Body.String(), `"capacity_full"`) {
		t.Fatalf("expected 503 capacity JSON, got %d %s", rec.Code, rec.Body.String())
	}
}

func TestWebSocketUpgradeAndDebouncedTouch(t *testing.T) {
	// Upstream supporting HTTP 101 WebSocket upgrade full-duplex echo + normal HTTP
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.EqualFold(r.Header.Get("Upgrade"), "websocket") {
			hj, ok := w.(http.Hijacker)
			if !ok {
				http.Error(w, "hijack unsupported", http.StatusInternalServerError)
				return
			}
			conn, rw, err := hj.Hijack()
			if err != nil {
				return
			}
			defer conn.Close()
			_, _ = rw.WriteString("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
			_ = rw.Flush()
			line, err := rw.ReadString('\n')
			if err == nil {
				_, _ = rw.WriteString("echo:" + line)
				_ = rw.Flush()
			}
			return
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("stream-ok"))
	}))
	defer upstream.Close()
	u, _ := url.Parse(upstream.URL)
	host, portStr, _ := net.SplitHostPort(u.Host)
	port := mustAtoi(t, portStr)

	touchCh := make(chan AgentRequest, 4)
	agent := &fakeAgent{
		handler: func(req AgentRequest) (AgentResponse, error) {
			if req.Verb == "touch" {
				touchCh <- req
				return AgentResponse{OK: true, Status: "ready"}, nil
			}
			return AgentResponse{
				OK:           true,
				Status:       "ready",
				UpstreamHost: host,
				UpstreamPort: port,
				TunnelSecret: "ws-secret-1234567890",
			}, nil
		},
	}

	now := time.Unix(1800000000, 0)
	var nowMu sync.Mutex
	proxy, err := NewAcademyProxy(Config{
		AuthMode:      "hub",
		HubSecret:     []byte("super-secret-hub-key-2026"),
		TouchDebounce: 30 * time.Second,
		Now: func() time.Time {
			nowMu.Lock()
			defer nowMu.Unlock()
			return now
		},
	}, agent)
	if err != nil {
		t.Fatal(err)
	}

	proxySrv := httptest.NewServer(proxy)
	defer proxySrv.Close()

	// Test full-duplex WebSocket upgrade through proxy
	pURL, _ := url.Parse(proxySrv.URL)
	conn, err := net.DialTimeout("tcp", pURL.Host, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))

	rawReq := "GET /sensorhub/mqtt HTTP/1.1\r\n" +
		"Host: academy.example.org\r\n" +
		"Connection: Upgrade\r\n" +
		"Upgrade: websocket\r\n" +
		"X-Oscar-Academy-Secret: super-secret-hub-key-2026\r\n" +
		"X-Authentik-Username: wsuser\r\n\r\n"
	if _, err := io.WriteString(conn, rawReq); err != nil {
		t.Fatal(err)
	}
	br := bufio.NewReader(conn)
	statusLine, err := br.ReadString('\n')
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(statusLine, "101") {
		t.Fatalf("expected 101 Switching Protocols, got %q", statusLine)
	}
	for {
		hdr, err := br.ReadString('\n')
		if err != nil {
			t.Fatal(err)
		}
		if hdr == "\r\n" {
			break
		}
	}
	if _, err := io.WriteString(conn, "hello-mqtt\n"); err != nil {
		t.Fatal(err)
	}
	echoed, err := br.ReadString('\n')
	if err != nil {
		t.Fatal(err)
	}
	if echoed != "echo:hello-mqtt\n" {
		t.Fatalf("unexpected websocket echoed payload: %q", echoed)
	}

	// First request fired 1 debounced touch
	select {
	case <-touchCh:
	case <-time.After(2 * time.Second):
		t.Fatal("expected initial debounced touch RPC")
	}

	// Second request within 30 s must NOT trigger another touch
	req, _ := http.NewRequest(http.MethodGet, proxySrv.URL+"/api/ping", nil)
	req.Header.Set("X-Oscar-Academy-Secret", "super-secret-hub-key-2026")
	req.Header.Set("X-Authentik-Username", "wsuser")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	_ = resp.Body.Close()
	select {
	case unexpected := <-touchCh:
		t.Fatalf("expected touch debounce within 30s, got unexpected %+v", unexpected)
	case <-time.After(150 * time.Millisecond):
	}

	// Advancing clock by 31 s triggers a fresh touch
	nowMu.Lock()
	now = now.Add(31 * time.Second)
	nowMu.Unlock()
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	_ = resp.Body.Close()
	select {
	case <-touchCh:
	case <-time.After(2 * time.Second):
		t.Fatal("expected touch RPC after 30s debounce window elapsed")
	}
}

func TestUnixAgentClientStrictValidationAndRoundTrip(t *testing.T) {
	tmpDir := t.TempDir()
	sockPath := filepath.Join(tmpDir, "agent.sock")
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				line, err := bufio.NewReader(c).ReadBytes('\n')
				if err != nil {
					return
				}
				var req AgentRequest
				_ = json.Unmarshal(bytes.TrimSpace(line), &req)
				resp := AgentResponse{OK: true, Status: "ready", UserHash: req.UserHash, UpstreamHost: "172.31.0.9", UpstreamPort: 8282}
				b, _ := json.Marshal(resp)
				_, _ = c.Write(append(b, '\n'))
			}(conn)
		}
	}()

	client := &UnixAgentClient{SocketPath: sockPath, Timeout: 3 * time.Second}
	if _, err := client.Call(context.Background(), AgentRequest{Verb: "exec", UserHash: "abcdef012345"}); err == nil {
		t.Fatal("expected unsupported verb rejection")
	}
	if _, err := client.Call(context.Background(), AgentRequest{Verb: "status", UserHash: "../etc/pass"}); err == nil {
		t.Fatal("expected invalid userHash rejection")
	}
	resp, err := client.Call(context.Background(), AgentRequest{Verb: "status", UserHash: "abcdef012345"})
	if err != nil {
		t.Fatalf("unexpected unix rpc error: %v", err)
	}
	if !resp.OK || resp.UpstreamHost != "172.31.0.9" {
		t.Fatalf("unexpected unix rpc response: %+v", resp)
	}
}

func TestResolveListenAddrRejectsUnknownEdgeInterface(t *testing.T) {
	if addr, err := resolveListenAddr("127.0.0.1:8445", "eth0"); err != nil || addr != "127.0.0.1:8445" {
		t.Fatalf("expected explicit addr pass-through, got %q err=%v", addr, err)
	}
	if _, err := resolveListenAddr("edge:8445", "nonexistent_if_999"); err == nil {
		t.Fatal("expected fail-closed error for missing edge interface")
	}
}

func TestRunHealthcheckFlag(t *testing.T) {
	proxy, err := NewAcademyProxy(Config{
		AuthMode:  "hub",
		HubSecret: []byte("super-secret-hub-key-2026"),
	}, &fakeAgent{})
	if err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewTLSServer(proxy)
	defer srv.Close()

	if code := runHealthcheck(srv.URL + "/_academy/healthz"); code != 0 {
		t.Fatalf("expected healthcheck exit 0, got %d", code)
	}
	if code := runHealthcheck(srv.URL + "/_academy/missing"); code == 0 {
		t.Fatal("expected healthcheck nonzero for non-200 endpoint")
	}
	// Verify loadConfigFromEnv fails closed on missing files
	_ = os.Unsetenv("ACADEMY_AUTH_MODE")
	if _, err := loadConfigFromEnv(); err == nil {
		t.Fatal("expected loadConfigFromEnv to fail without secret files")
	}
}

func TestReadyRouteCacheBurstInvalidationAndViewerHeaders(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasPrefix(r.URL.Path, "/_next/static/") {
			w.Header().Set("Content-Type", "application/javascript")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("console.log('ok');"))
			return
		}
		w.Header().Set("Content-Type", "text/html")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("<html>ok</html>"))
	}))
	defer upstream.Close()
	u, _ := url.Parse(upstream.URL)
	host, portStr, _ := net.SplitHostPort(u.Host)
	port := mustAtoi(t, portStr)

	agent := &fakeAgent{
		handler: func(req AgentRequest) (AgentResponse, error) {
			switch req.Verb {
			case "reset":
				return AgentResponse{OK: true, Status: "starting", Phase: "creating_network"}, nil
			case "stop":
				return AgentResponse{OK: true, Status: "stopped", Phase: "stopped"}, nil
			default:
				return AgentResponse{
					OK:           true,
					Status:       "ready",
					Phase:        "ready",
					UpstreamHost: host,
					UpstreamPort: port,
					TunnelSecret: "burst-session-secret-0123456789",
					Username:     req.Username,
					UserHash:     req.UserHash,
				}, nil
			}
		},
	}

	now := time.Unix(1800000000, 0)
	var nowMu sync.Mutex
	proxy, err := NewAcademyProxy(Config{
		AuthMode:      "hub",
		HubSecret:     []byte("super-secret-hub-key-2026"),
		TrustHTTPS:    true,
		RouteCacheTTL: 10 * time.Second,
		Now: func() time.Time {
			nowMu.Lock()
			defer nowMu.Unlock()
			return now
		},
	}, agent)
	if err != nil {
		t.Fatal(err)
	}

	// Prime the cache with initial GET /
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "https://academy.example.org/", nil)
	req.Header.Set("Accept", "text/html")
	req.Header.Set("X-Oscar-Academy-Secret", "super-secret-hub-key-2026")
	req.Header.Set("X-Authentik-Username", "burst-user")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 on /, got %d", rec.Code)
	}
	if csp := rec.Header().Get("Content-Security-Policy"); !strings.Contains(csp, "script-src 'self'") {
		t.Fatalf("expected OSCAR Viewer CSP on /, got %q", csp)
	}

	// Fire 48 concurrent static chunk requests — all must return 200 with immutable cache and zero extra ensure RPCs.
	const burstN = 48
	var wg sync.WaitGroup
	errs := make(chan string, burstN)
	for i := 0; i < burstN; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			r2 := httptest.NewRecorder()
			q2 := httptest.NewRequest(http.MethodGet, "https://academy.example.org/_next/static/chunks/chunk.js", nil)
			q2.Header.Set("X-Oscar-Academy-Secret", "super-secret-hub-key-2026")
			q2.Header.Set("X-Authentik-Username", "burst-user")
			proxy.ServeHTTP(r2, q2)
			if r2.Code != http.StatusOK {
				errs <- "unexpected status"
				return
			}
			if cc := r2.Header().Get("Cache-Control"); !strings.Contains(cc, "immutable") {
				errs <- "missing immutable Cache-Control: " + cc
				return
			}
		}(i)
	}
	wg.Wait()
	close(errs)
	for msg := range errs {
		t.Fatal(msg)
	}
	if got := agent.countVerb("ensure"); got != 1 {
		t.Fatalf("expected route cache to serve 48 burst chunks with only 1 ensure call, got %d", got)
	}

	// Reset immediately evicts cached route so the next request re-queries agent.
	rec = httptest.NewRecorder()
	resetReq := httptest.NewRequest(http.MethodPost, "https://academy.example.org/_academy/api/session/reset", nil)
	resetReq.Header.Set("X-Oscar-Academy-Secret", "super-secret-hub-key-2026")
	resetReq.Header.Set("X-Authentik-Username", "burst-user")
	resetReq.Header.Set("X-Requested-With", "XMLHttpRequest")
	resetReq.Header.Set("Origin", "https://academy.example.org")
	proxy.ServeHTTP(rec, resetReq)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 on reset, got %d", rec.Code)
	}

	rec = httptest.NewRecorder()
	req2 := httptest.NewRequest(http.MethodGet, "https://academy.example.org/", nil)
	req2.Header.Set("Accept", "text/html")
	req2.Header.Set("X-Oscar-Academy-Secret", "super-secret-hub-key-2026")
	req2.Header.Set("X-Authentik-Username", "burst-user")
	proxy.ServeHTTP(rec, req2)
	if got := agent.countVerb("ensure"); got != 2 {
		t.Fatalf("expected cache eviction after reset to trigger fresh ensure, got %d", got)
	}

	// Advancing past RouteCacheTTL refreshes via agent again.
	nowMu.Lock()
	now = now.Add(11 * time.Second)
	nowMu.Unlock()
	rec = httptest.NewRecorder()
	req3 := httptest.NewRequest(http.MethodGet, "https://academy.example.org/", nil)
	req3.Header.Set("Accept", "text/html")
	req3.Header.Set("X-Oscar-Academy-Secret", "super-secret-hub-key-2026")
	req3.Header.Set("X-Authentik-Username", "burst-user")
	proxy.ServeHTTP(rec, req3)
	if got := agent.countVerb("ensure"); got != 3 {
		t.Fatalf("expected route cache expiry after 11s to trigger fresh ensure, got %d", got)
	}
}

func TestLoginFormTraineeIDPatternEscapesHyphenForUnicodeSetsMode(t *testing.T) {
	proxy, err := NewAcademyProxy(Config{
		AuthMode:   "standalone",
		AccessCode: []byte("Academy-2026-Class!"),
		CookieKey:  testCookieKey(),
		TrustHTTPS: true,
	}, &fakeAgent{})
	if err != nil {
		t.Fatal(err)
	}
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "https://academy.local/_academy/login", nil)
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d", rec.Code)
	}
	body := rec.Body.String()
	if strings.Contains(body, `pattern="[A-Za-z0-9._-]{2,32}"`) {
		t.Fatal("login pattern must escape hyphen for Chromium /v Unicode sets regex compilation")
	}
	if !strings.Contains(body, `pattern="[A-Za-z0-9._\-]{2,32}"`) {
		t.Fatal("expected escaped trainee_id pattern attribute in login page")
	}
}

func TestMaintenanceDrainHTMLAndJSON503(t *testing.T) {
	agent := &fakeAgent{
		handler: func(req AgentRequest) (AgentResponse, error) {
			return AgentResponse{
				OK:                false,
				Status:            "maintenance",
				Phase:             "draining",
				Draining:          true,
				DrainReason:       "Scheduled 50-lane staging certification",
				RetryAfterSeconds: 30,
			}, nil
		},
	}
	proxy, err := NewAcademyProxy(Config{
		AuthMode:  "hub",
		HubSecret: []byte("super-secret-hub-key-2026"),
	}, agent)
	if err != nil {
		t.Fatal(err)
	}

	// Browser HTML navigation gets localized 503 maintenance page with Retry-After
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/?lang=es", nil)
	req.Header.Set("Accept", "text/html")
	req.Header.Set("X-Oscar-Academy-Secret", "super-secret-hub-key-2026")
	req.Header.Set("X-Authentik-Username", "new-trainee")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusServiceUnavailable || rec.Header().Get("Retry-After") != "30" {
		t.Fatalf("expected 503 Retry-After:30 maintenance HTML, got %d Retry-After=%q", rec.Code, rec.Header().Get("Retry-After"))
	}
	if !strings.Contains(rec.Body.String(), "pausa por mantenimiento") || !strings.Contains(rec.Body.String(), "Scheduled 50-lane staging certification") {
		t.Fatalf("expected localized maintenance page with reason, got %s", rec.Body.String())
	}

	// API request gets 503 JSON maintenance status
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "/sensorhub/api/systems", nil)
	req.Header.Set("Accept", "application/json")
	req.Header.Set("X-Oscar-Academy-Secret", "super-secret-hub-key-2026")
	req.Header.Set("X-Authentik-Username", "new-trainee")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusServiceUnavailable || !strings.Contains(rec.Body.String(), `"maintenance"`) {
		t.Fatalf("expected 503 maintenance JSON, got %d %s", rec.Code, rec.Body.String())
	}
}

func TestAllElevenLocalesAndRTLDirection(t *testing.T) {
	expectedLocales := []struct {
		code string
		dir  string
	}{
		{"en", "ltr"},
		{"es", "ltr"},
		{"fr", "ltr"},
		{"el", "ltr"},
		{"zh", "ltr"},
		{"hi", "ltr"},
		{"ar", "rtl"},
		{"bn", "ltr"},
		{"pt", "ltr"},
		{"ru", "ltr"},
		{"ur", "rtl"},
	}

	if len(academyLocales) != len(expectedLocales) {
		t.Fatalf("expected %d academy locales, got %d", len(expectedLocales), len(academyLocales))
	}
	if len(academyLocaleNav) != len(expectedLocales) {
		t.Fatalf("expected %d academy nav locales, got %d", len(expectedLocales), len(academyLocaleNav))
	}

	// Verify every field in every localeStrings entry is populated and Dir matches.
	for _, tc := range expectedLocales {
		loc, ok := academyLocales[tc.code]
		if !ok {
			t.Fatalf("missing locale %q in academyLocales", tc.code)
		}
		if loc.LangCode != tc.code {
			t.Fatalf("locale %q has mismatched LangCode %q", tc.code, loc.LangCode)
		}
		if loc.Dir != tc.dir {
			t.Fatalf("locale %q expected Dir=%q, got %q", tc.code, tc.dir, loc.Dir)
		}
		v := reflect.ValueOf(loc)
		typ := v.Type()
		for i := 0; i < v.NumField(); i++ {
			if strings.TrimSpace(v.Field(i).String()) == "" {
				t.Fatalf("locale %q has empty field %s", tc.code, typ.Field(i).Name)
			}
		}
	}

	standaloneProxy, err := NewAcademyProxy(Config{
		AuthMode:   "standalone",
		AccessCode: []byte("Academy-2026-Class!"),
		CookieKey:  testCookieKey(),
		TrustHTTPS: true,
	}, &fakeAgent{})
	if err != nil {
		t.Fatal(err)
	}

	mode := "starting"
	hubAgent := &fakeAgent{
		handler: func(req AgentRequest) (AgentResponse, error) {
			switch mode {
			case "maintenance":
				return AgentResponse{
					OK:                false,
					Status:            "maintenance",
					Phase:             "draining",
					Draining:          true,
					DrainReason:       "Scheduled maintenance window",
					RetryAfterSeconds: 30,
				}, nil
			case "capacity_full":
				return AgentResponse{
					OK:                false,
					Status:            "capacity_full",
					ActiveSessions:    4,
					MaxSessions:       4,
					RetryAfterSeconds: 10,
				}, nil
			case "agent_error":
				return AgentResponse{}, errors.New("socket unavailable")
			case "provision_error":
				return AgentResponse{OK: false, Status: "error", Error: "failed"}, nil
			default:
				return AgentResponse{
					OK:                true,
					Status:            "starting",
					Phase:             "starting_oscar",
					ActiveSessions:    1,
					MaxSessions:       4,
					RetryAfterSeconds: 2,
				}, nil
			}
		},
	}
	hubProxy, err := NewAcademyProxy(Config{
		AuthMode:  "hub",
		HubSecret: []byte("super-secret-hub-key-2026"),
	}, hubAgent)
	if err != nil {
		t.Fatal(err)
	}

	addHubAuth := func(req *http.Request) {
		req.Header.Set("Accept", "text/html")
		req.Header.Set("X-Oscar-Academy-Secret", "super-secret-hub-key-2026")
		req.Header.Set("X-Authentik-Username", "i18n-trainee")
	}

	for _, tc := range expectedLocales {
		loc := academyLocales[tc.code]
		expectedHTMLTag := `<html lang="` + tc.code + `" dir="` + tc.dir + `">`

		// 1. Standalone sign-in page
		rec := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodGet, "https://academy.local/_academy/login?lang="+tc.code, nil)
		standaloneProxy.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("[%s] login expected 200, got %d", tc.code, rec.Code)
		}
		if body := rec.Body.String(); !strings.Contains(body, expectedHTMLTag) || !strings.Contains(body, html.EscapeString(loc.LoginHeading)) {
			t.Fatalf("[%s] login missing %q or heading %q", tc.code, expectedHTMLTag, loc.LoginHeading)
		}

		// 2. Starting boot splash
		mode = "starting"
		rec = httptest.NewRecorder()
		req = httptest.NewRequest(http.MethodGet, "/_academy/starting?lang="+tc.code, nil)
		addHubAuth(req)
		hubProxy.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("[%s] starting expected 200, got %d", tc.code, rec.Code)
		}
		if body := rec.Body.String(); !strings.Contains(body, expectedHTMLTag) || !strings.Contains(body, html.EscapeString(loc.StartingHeading)) {
			t.Fatalf("[%s] starting missing %q or heading %q", tc.code, expectedHTMLTag, loc.StartingHeading)
		}

		// 3. Session ended page
		rec = httptest.NewRecorder()
		req = httptest.NewRequest(http.MethodGet, "/_academy/ended?lang="+tc.code, nil)
		hubProxy.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("[%s] ended expected 200, got %d", tc.code, rec.Code)
		}
		if body := rec.Body.String(); !strings.Contains(body, expectedHTMLTag) || !strings.Contains(body, html.EscapeString(loc.EndedHeading)) {
			t.Fatalf("[%s] ended missing %q or heading %q", tc.code, expectedHTMLTag, loc.EndedHeading)
		}

		// 4. 503 Maintenance splash
		mode = "maintenance"
		rec = httptest.NewRecorder()
		req = httptest.NewRequest(http.MethodGet, "/?lang="+tc.code, nil)
		addHubAuth(req)
		hubProxy.ServeHTTP(rec, req)
		if rec.Code != http.StatusServiceUnavailable {
			t.Fatalf("[%s] maintenance expected 503, got %d", tc.code, rec.Code)
		}
		if body := rec.Body.String(); !strings.Contains(body, expectedHTMLTag) || !strings.Contains(body, html.EscapeString(loc.MaintenanceHeading)) {
			t.Fatalf("[%s] maintenance missing %q or heading %q", tc.code, expectedHTMLTag, loc.MaintenanceHeading)
		}

		// 5. 503 Capacity full splash
		mode = "capacity_full"
		rec = httptest.NewRecorder()
		req = httptest.NewRequest(http.MethodGet, "/?lang="+tc.code, nil)
		addHubAuth(req)
		hubProxy.ServeHTTP(rec, req)
		if rec.Code != http.StatusServiceUnavailable {
			t.Fatalf("[%s] capacity expected 503, got %d", tc.code, rec.Code)
		}
		if body := rec.Body.String(); !strings.Contains(body, expectedHTMLTag) || !strings.Contains(body, html.EscapeString(loc.CapacityHeading)) {
			t.Fatalf("[%s] capacity missing %q or heading %q", tc.code, expectedHTMLTag, loc.CapacityHeading)
		}

		// 6. 503 Session error splash (agent error + provision error)
		for _, errMode := range []struct {
			mode   string
			detail string
		}{
			{"agent_error", loc.AgentUnavailableDetail},
			{"provision_error", loc.ProvisionErrorDetail},
		} {
			mode = errMode.mode
			rec = httptest.NewRecorder()
			req = httptest.NewRequest(http.MethodGet, "/?lang="+tc.code, nil)
			addHubAuth(req)
			hubProxy.ServeHTTP(rec, req)
			if rec.Code != http.StatusServiceUnavailable {
				t.Fatalf("[%s/%s] expected 503, got %d", tc.code, errMode.mode, rec.Code)
			}
			body := rec.Body.String()
			if !strings.Contains(body, expectedHTMLTag) || !strings.Contains(body, html.EscapeString(loc.ErrorHeading)) || !strings.Contains(body, html.EscapeString(errMode.detail)) {
				t.Fatalf("[%s/%s] session error missing %q, heading, or localized detail", tc.code, errMode.mode, expectedHTMLTag)
			}
		}
	}

	// Verify Accept-Language regional subtags and shared osh-language cookie resolution.
	for _, tc := range []struct {
		header string
		want   string
		dir    string
	}{
		{"zh-CN,zh;q=0.9,en;q=0.8", "zh", "ltr"},
		{"ar-SA,ar;q=0.9", "ar", "rtl"},
		{"ur-PK,ur;q=0.9", "ur", "rtl"},
		{"pt-BR,pt;q=0.9", "pt", "ltr"},
		{"xx-YY", "en", "ltr"},
	} {
		req := httptest.NewRequest(http.MethodGet, "/_academy/login", nil)
		req.Header.Set("Accept-Language", tc.header)
		got := detectLocale(req)
		if got.LangCode != tc.want || got.Dir != tc.dir {
			t.Fatalf("Accept-Language %q: expected (%s,%s), got (%s,%s)", tc.header, tc.want, tc.dir, got.LangCode, got.Dir)
		}
	}

	cookieReq := httptest.NewRequest(http.MethodGet, "/_academy/login", nil)
	cookieReq.AddCookie(&http.Cookie{Name: "osh-language", Value: "ur"})
	if got := detectLocale(cookieReq); got.LangCode != "ur" || got.Dir != "rtl" {
		t.Fatalf("osh-language=ur cookie: expected (ur,rtl), got (%s,%s)", got.LangCode, got.Dir)
	}
}

func TestEndSessionPreventsGhostRespawnOnConcurrentAPIAndWebSocket(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"ok":true}`))
	}))
	defer upstream.Close()
	u, _ := url.Parse(upstream.URL)
	host, portStr, _ := net.SplitHostPort(u.Host)
	port := mustAtoi(t, portStr)

	var stateMu sync.Mutex
	active := true

	agent := &fakeAgent{
		handler: func(req AgentRequest) (AgentResponse, error) {
			stateMu.Lock()
			defer stateMu.Unlock()
			switch req.Verb {
			case "stop":
				active = false
				return AgentResponse{OK: true, Status: "stopped", Phase: "stopped"}, nil
			case "ensure":
				active = true
				return AgentResponse{
					OK:           true,
					Status:       "ready",
					Phase:        "ready",
					UpstreamHost: host,
					UpstreamPort: port,
					TunnelSecret: "fresh-ephemeral-secret-0123456789",
					Username:     req.Username,
					UserHash:     req.UserHash,
				}, nil
			case "status":
				if !active {
					return AgentResponse{OK: true, Status: "stopped", Phase: "stopped", RetryAfterSeconds: 2}, nil
				}
				return AgentResponse{
					OK:           true,
					Status:       "ready",
					Phase:        "ready",
					UpstreamHost: host,
					UpstreamPort: port,
					TunnelSecret: "fresh-ephemeral-secret-0123456789",
					Username:     req.Username,
					UserHash:     req.UserHash,
				}, nil
			case "touch":
				if !active {
					return AgentResponse{OK: false, Status: "stopped", Phase: "stopped"}, nil
				}
				return AgentResponse{OK: true, Status: "ready", Phase: "ready"}, nil
			default:
				return AgentResponse{OK: false, Status: "error"}, nil
			}
		},
	}

	now := time.Unix(1800000000, 0)
	var nowMu sync.Mutex
	proxy, err := NewAcademyProxy(Config{
		AuthMode:         "hub",
		HubSecret:        []byte("super-secret-hub-key-2026"),
		TrustHTTPS:       true,
		RouteCacheTTL:    10 * time.Second,
		RecentlyEndedTTL: 15 * time.Second,
		Now: func() time.Time {
			nowMu.Lock()
			defer nowMu.Unlock()
			return now
		},
	}, agent)
	if err != nil {
		t.Fatal(err)
	}

	addAuth := func(req *http.Request) {
		req.Header.Set("X-Oscar-Academy-Secret", "super-secret-hub-key-2026")
		req.Header.Set("X-Authentik-Username", "trainee-ghost-check")
		req.Header.Set("X-Authentik-Uid", "uid-ghost-check-1")
	}

	// 1. Initial top-level document navigation provisions and caches the route.
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "https://academy.example.org/", nil)
	addAuth(req)
	req.Header.Set("Accept", "text/html,application/xhtml+xml")
	req.Header.Set("Sec-Fetch-Dest", "document")
	req.Header.Set("Sec-Fetch-Mode", "navigate")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 on initial /, got %d", rec.Code)
	}
	if got := agent.countVerb("ensure"); got != 1 {
		t.Fatalf("expected 1 initial ensure call, got %d", got)
	}

	// 2. Trainee clicks End Session -> Confirm End.
	rec = httptest.NewRecorder()
	endReq := httptest.NewRequest(http.MethodPost, "https://academy.example.org/_academy/api/session/end", nil)
	addAuth(endReq)
	endReq.Header.Set("X-Requested-With", "XMLHttpRequest")
	endReq.Header.Set("Origin", "https://academy.example.org")
	proxy.ServeHTTP(rec, endReq)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"redirectUrl":"/_academy/ended"`) {
		t.Fatalf("expected 200 end response, got %d %s", rec.Code, rec.Body.String())
	}
	if got := agent.countVerb("stop"); got != 1 {
		t.Fatalf("expected 1 stop call, got %d", got)
	}

	// 3. Immediately fire concurrent in-flight SPA API, XHR, fetch, and WebSocket reconnect requests.
	type bgSpec struct {
		name   string
		method string
		path   string
		hdrs   map[string]string
	}
	bgRequests := []bgSpec{
		{
			name:   "presence POST",
			method: http.MethodPost,
			path:   "/sensorhub/oscar/sandbox/presence",
			hdrs:   map[string]string{"Content-Type": "application/json", "Accept": "application/json"},
		},
		{
			name:   "sandbox active GET",
			method: http.MethodGet,
			path:   "/sensorhub/oscar/sandbox/active",
			hdrs:   map[string]string{"Accept": "application/json"},
		},
		{
			name:   "observations GET",
			method: http.MethodGet,
			path:   "/sensorhub/api/observations",
			hdrs:   map[string]string{"Accept": "application/json"},
		},
		{
			name:   "WebSocket reconnect",
			method: http.MethodGet,
			path:   "/sensorhub/mqtt",
			hdrs:   map[string]string{"Connection": "Upgrade", "Upgrade": "websocket"},
		},
		{
			name:   "fetch with HTML Accept but Sec-Fetch-Dest: empty",
			method: http.MethodGet,
			path:   "/",
			hdrs:   map[string]string{"Accept": "text/html,*/*", "Sec-Fetch-Dest": "empty", "Sec-Fetch-Mode": "cors"},
		},
		{
			name:   "Next.js RSC prefetch",
			method: http.MethodGet,
			path:   "/event-log",
			hdrs:   map[string]string{"Accept": "text/html,*/*", "RSC": "1"},
		},
	}

	var wg sync.WaitGroup
	errs := make(chan string, len(bgRequests)*4)
	for round := 0; round < 4; round++ {
		for _, spec := range bgRequests {
			wg.Add(1)
			go func(sp bgSpec) {
				defer wg.Done()
				r := httptest.NewRequest(sp.method, "https://academy.example.org"+sp.path, nil)
				addAuth(r)
				for k, v := range sp.hdrs {
					r.Header.Set(k, v)
				}
				rw := httptest.NewRecorder()
				proxy.ServeHTTP(rw, r)
				if rw.Code != http.StatusServiceUnavailable {
					errs <- sp.name + ": expected 503, got " + rw.Result().Status + " body=" + rw.Body.String()
					return
				}
				if cc := rw.Header().Get("Cache-Control"); cc != "no-store" {
					errs <- sp.name + ": expected Cache-Control: no-store, got " + cc
					return
				}
				if !strings.Contains(rw.Body.String(), `"status":"session_ended"`) || !strings.Contains(rw.Body.String(), `"error":"session_not_active"`) {
					errs <- sp.name + ": unexpected body " + rw.Body.String()
					return
				}
			}(spec)
		}
	}
	wg.Wait()
	close(errs)
	for msg := range errs {
		t.Fatal(msg)
	}

	// Zero extra ensure calls must have occurred; only status queries were issued.
	if got := agent.countVerb("ensure"); got != 1 {
		t.Fatalf("background requests after End Session respawned session: expected 1 total ensure, got %d", got)
	}
	if got := agent.countVerb("status"); got == 0 {
		t.Fatalf("expected background requests to query agent status verb, got 0")
	}

	// 4. Stray HTML reload within the 15s cooldown redirects back to /_academy/ended without respawning.
	rec = httptest.NewRecorder()
	reloadReq := httptest.NewRequest(http.MethodGet, "https://academy.example.org/", nil)
	addAuth(reloadReq)
	reloadReq.Header.Set("Accept", "text/html")
	reloadReq.Header.Set("Sec-Fetch-Dest", "document")
	proxy.ServeHTTP(rec, reloadReq)
	if rec.Code != http.StatusFound || rec.Header().Get("Location") != "/_academy/ended" {
		t.Fatalf("expected 302 to /_academy/ended during cooldown, got %d %q", rec.Code, rec.Header().Get("Location"))
	}
	if got := agent.countVerb("ensure"); got != 1 {
		t.Fatalf("expected 0 extra ensure calls during cooldown reload, got %d total", got)
	}

	// 5. /_academy/ended links Start Fresh Session directly to /_academy/starting in Hub mode.
	rec = httptest.NewRecorder()
	endedReq := httptest.NewRequest(http.MethodGet, "https://academy.example.org/_academy/ended", nil)
	proxy.ServeHTTP(rec, endedReq)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `href="/_academy/starting"`) {
		t.Fatalf("expected /_academy/ended to link Start Fresh Session to /_academy/starting, got %d %s", rec.Code, rec.Body.String())
	}

	// 6. Explicit user navigation to /_academy/starting bypasses cooldown and cleanly calls ensure.
	rec = httptest.NewRecorder()
	startReq := httptest.NewRequest(http.MethodGet, "https://academy.example.org/_academy/starting", nil)
	addAuth(startReq)
	startReq.Header.Set("Accept", "text/html")
	proxy.ServeHTTP(rec, startReq)
	if rec.Code != http.StatusFound || rec.Header().Get("Location") != "/" {
		t.Fatalf("expected /_academy/starting to provision fresh ready session and redirect to /, got %d %q", rec.Code, rec.Header().Get("Location"))
	}
	if got := agent.countVerb("ensure"); got != 2 {
		t.Fatalf("expected explicit /_academy/starting to call ensure (total 2), got %d", got)
	}

	// 7. End again, advance past 15s cooldown -> GET / with Accept: text/html cleanly provisions a fresh session.
	rec = httptest.NewRecorder()
	endReq2 := httptest.NewRequest(http.MethodPost, "https://academy.example.org/_academy/api/session/end", nil)
	addAuth(endReq2)
	endReq2.Header.Set("X-Requested-With", "XMLHttpRequest")
	endReq2.Header.Set("Origin", "https://academy.example.org")
	proxy.ServeHTTP(rec, endReq2)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 on second end, got %d", rec.Code)
	}

	nowMu.Lock()
	now = now.Add(16 * time.Second)
	nowMu.Unlock()

	rec = httptest.NewRecorder()
	afterCooldownReq := httptest.NewRequest(http.MethodGet, "https://academy.example.org/", nil)
	addAuth(afterCooldownReq)
	afterCooldownReq.Header.Set("Accept", "text/html")
	afterCooldownReq.Header.Set("Sec-Fetch-Dest", "document")
	proxy.ServeHTTP(rec, afterCooldownReq)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 on GET / after cooldown, got %d", rec.Code)
	}
	if got := agent.countVerb("ensure"); got != 3 {
		t.Fatalf("expected GET / after cooldown to call ensure (total 3), got %d", got)
	}

	// 8. End again, visit /?fresh=1 immediately during cooldown -> bypasses cooldown and calls ensure.
	rec = httptest.NewRecorder()
	endReq3 := httptest.NewRequest(http.MethodPost, "https://academy.example.org/_academy/api/session/end", nil)
	addAuth(endReq3)
	endReq3.Header.Set("X-Requested-With", "XMLHttpRequest")
	endReq3.Header.Set("Origin", "https://academy.example.org")
	proxy.ServeHTTP(rec, endReq3)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 on third end, got %d", rec.Code)
	}

	rec = httptest.NewRecorder()
	freshReq := httptest.NewRequest(http.MethodGet, "https://academy.example.org/?fresh=1", nil)
	addAuth(freshReq)
	freshReq.Header.Set("Accept", "text/html")
	proxy.ServeHTTP(rec, freshReq)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 on GET /?fresh=1, got %d", rec.Code)
	}
	if got := agent.countVerb("ensure"); got != 4 {
		t.Fatalf("expected GET /?fresh=1 to call ensure (total 4), got %d", got)
	}

	// 9. Cache eviction / proxy restart grace: non-HTML API request for an already-running
	// session queries "status" (zero ensure), gets "ready", populates cache, and proxies normally.
	proxy.evictCachedRoute(computeUserHash("hub", "uid-ghost-check-1"))
	statusBefore := agent.countVerb("status")
	rec = httptest.NewRecorder()
	apiReq := httptest.NewRequest(http.MethodGet, "https://academy.example.org/sensorhub/api/observations", nil)
	addAuth(apiReq)
	apiReq.Header.Set("Accept", "application/json")
	proxy.ServeHTTP(rec, apiReq)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 proxied API response for running session after cache eviction, got %d %s", rec.Code, rec.Body.String())
	}
	if got := agent.countVerb("ensure"); got != 4 {
		t.Fatalf("expected 0 ensure calls for API cache refill, got %d total", got)
	}
	if got := agent.countVerb("status"); got != statusBefore+1 {
		t.Fatalf("expected 1 status call for API cache refill, got %d", got-statusBefore)
	}
}

func TestPassivePollingExcludesTouchAndActiveTrafficTouches(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"ok":true}`))
	}))
	defer upstream.Close()
	u, _ := url.Parse(upstream.URL)
	host, portStr, _ := net.SplitHostPort(u.Host)
	port := mustAtoi(t, portStr)

	agent := &fakeAgent{
		handler: func(req AgentRequest) (AgentResponse, error) {
			return AgentResponse{
				OK:           true,
				Status:       "ready",
				Phase:        "ready",
				UpstreamHost: host,
				UpstreamPort: port,
				TunnelSecret: "secret-passive-test-1234567890",
			}, nil
		},
	}
	proxy, err := NewAcademyProxy(Config{
		AuthMode:      "hub",
		HubSecret:     []byte("super-secret-hub-key-2026"),
		TouchDebounce: 1 * time.Millisecond,
	}, agent)
	if err != nil {
		t.Fatal(err)
	}

	addAuth := func(req *http.Request) {
		req.Header.Set("X-Oscar-Academy-Secret", "super-secret-hub-key-2026")
		req.Header.Set("X-Authentik-Username", "alice")
	}

	// Passive polling paths must NEVER trigger touch RPCs.
	for _, p := range []string{
		"/sensorhub/oscar/sandbox/active",
		"/sensorhub/oscar/sandbox/presence",
		"/sensorhub/oscar/diagnostics/ups-status",
		"/sensorhub/oscar/health/summary",
		"/sensorhub/oscar/health/issues",
	} {
		rec := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodGet, "https://academy.example.org"+p, nil)
		addAuth(req)
		proxy.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("path %s expected 200, got %d", p, rec.Code)
		}
	}
	time.Sleep(40 * time.Millisecond)
	if got := agent.countVerb("touch"); got != 0 {
		t.Fatalf("expected 0 touch calls for passive polling paths, got %d", got)
	}

	// Active operator action DOES trigger touch.
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodPost, "https://academy.example.org/sensorhub/api/commands", strings.NewReader(`{}`))
	addAuth(req)
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 on active command, got %d", rec.Code)
	}
	deadline := time.Now().Add(500 * time.Millisecond)
	for time.Now().Before(deadline) && agent.countVerb("touch") == 0 {
		time.Sleep(10 * time.Millisecond)
	}
	if got := agent.countVerb("touch"); got == 0 {
		t.Fatalf("expected active traffic to trigger touch RPC")
	}
}

func TestPoolEndpointRetryFlagWaitingRoomAndZeroRawLeak(t *testing.T) {
	var seenRetry bool
	agent := &fakeAgent{
		handler: func(req AgentRequest) (AgentResponse, error) {
			if req.Verb == "status" && req.UserHash == "000000000000" {
				return AgentResponse{
					OK:                    true,
					Status:                "stopped",
					ActiveSessions:        3,
					MaxSessions:           6,
					ConfiguredMaxSessions: 6,
					EffectiveMaxSessions:  4,
					WaitingCount:          2,
					Draining:              true,
					DrainReason:           "Image upgrade",
					OrgSopConfigured:      true,
					OscarVersion:          "4.6.4",
				}, nil
			}
			if req.Verb == "ensure" {
				seenRetry = req.Retry
				return AgentResponse{
					OK:                    false,
					Status:                "capacity_full",
					Phase:                 "insufficient_memory",
					ActiveSessions:        3,
					MaxSessions:           6,
					ConfiguredMaxSessions: 6,
					EffectiveMaxSessions:  3,
					CapacityReason:        "memory",
					WaitingCount:          2,
					QueuePosition:         1,
					QueueLength:           2,
					RetryAfterSeconds:     5,
					Error:                 "Insufficient host RAM (1800 MiB MemAvailable + 0 MiB OpenZFS ARC)",
				}, nil
			}
			return AgentResponse{OK: true, Status: "stopped"}, nil
		},
	}

	proxy, err := NewAcademyProxy(Config{
		AuthMode:  "hub",
		HubSecret: []byte("super-secret-hub-key-2026"),
	}, agent)
	if err != nil {
		t.Fatal(err)
	}

	// 1. /_academy/api/pool rejects bad secret and returns bounded zero-PII pool JSON on valid secret.
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/_academy/api/pool", nil)
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for unauthenticated /_academy/api/pool, got %d", rec.Code)
	}

	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "/_academy/api/pool", nil)
	req.Header.Set("X-Oscar-Academy-Secret", "super-secret-hub-key-2026")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 for authenticated /_academy/api/pool, got %d %s", rec.Code, rec.Body.String())
	}
	var poolBody map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &poolBody); err != nil {
		t.Fatal(err)
	}
	if int(poolBody["effectiveMaxSessions"].(float64)) != 4 || int(poolBody["waitingCount"].(float64)) != 2 || poolBody["version"] != "4.6.4" {
		t.Fatalf("unexpected /_academy/api/pool payload: %v", poolBody)
	}

	// 2. /_academy/starting?retry=1 forwards Retry=true, renders waiting room directly (503), and strips raw MiB.
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "/_academy/starting?retry=1", nil)
	req.Header.Set("X-Oscar-Academy-Secret", "super-secret-hub-key-2026")
	req.Header.Set("X-Authentik-Username", "bob")
	req.Header.Set("Accept", "text/html")
	proxy.ServeHTTP(rec, req)
	if !seenRetry {
		t.Fatalf("expected Retry=true on /_academy/starting?retry=1")
	}
	if rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 waiting room on capacity_full, got %d", rec.Code)
	}
	htmlBody := rec.Body.String()
	if !strings.Contains(htmlBody, "Seats in use: 3 / 3") || !strings.Contains(htmlBody, "Your position in line: #1 (2 waiting)") {
		t.Fatalf("waiting room HTML missing live seat/queue lines: %s", htmlBody)
	}
	if strings.Contains(htmlBody, "MemAvailable") || strings.Contains(htmlBody, "OpenZFS") {
		t.Fatalf("waiting room HTML leaked raw host memory internals")
	}

	// 3. /_academy/api/status?ensure=1 sanitizes capacity_full error string.
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodGet, "/_academy/api/status?ensure=1", nil)
	req.Header.Set("X-Oscar-Academy-Secret", "super-secret-hub-key-2026")
	req.Header.Set("X-Authentik-Username", "bob")
	proxy.ServeHTTP(rec, req)
	if strings.Contains(rec.Body.String(), "MemAvailable") {
		t.Fatalf("public status API leaked raw MemAvailable string: %s", rec.Body.String())
	}
}

func TestFailedOnlyRateLimitHotReloadAccessCodeAndSelfSignedHSTS(t *testing.T) {
	tmpDir := t.TempDir()
	codeFile := filepath.Join(tmpDir, "access-code.txt")
	if err := os.WriteFile(codeFile, []byte("InitialClassCode2026!\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
	}))
	defer upstream.Close()
	u, _ := url.Parse(upstream.URL)
	host, portStr, _ := net.SplitHostPort(u.Host)
	port := mustAtoi(t, portStr)

	agent := &fakeAgent{
		handler: func(req AgentRequest) (AgentResponse, error) {
			return AgentResponse{
				OK:           true,
				Status:       "ready",
				Phase:        "ready",
				UpstreamHost: host,
				UpstreamPort: port,
				TunnelSecret: "secret-hsts-test-1234567890",
			}, nil
		},
	}

	proxy, err := NewAcademyProxy(Config{
		AuthMode:       "standalone",
		AccessCode:     []byte("InitialClassCode2026!"),
		AccessCodeFile: codeFile,
		CookieKey:      testCookieKey(),
		LoginRateLimit: 2,
		TrustHTTPS:     true,
		SelfSignedTLS:  true,
	}, agent)
	if err != nil {
		t.Fatal(err)
	}

	// 1. 10 valid logins from the same classroom NAT IP all succeed (never 429).
	var sessionCookie *http.Cookie
	for i := 0; i < 10; i++ {
		form := url.Values{
			"trainee_id":  {strings.Join([]string{"student", string(rune('a' + i))}, "-")},
			"access_code": {"InitialClassCode2026!"},
		}
		rec := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodPost, "/_academy/login", strings.NewReader(form.Encode()))
		req.RemoteAddr = "10.20.30.40:55555"
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		proxy.ServeHTTP(rec, req)
		if rec.Code != http.StatusSeeOther {
			t.Fatalf("valid classroom login #%d expected 303, got %d", i+1, rec.Code)
		}
		for _, c := range rec.Result().Cookies() {
			if c.Name == sessionCookieName {
				sessionCookie = c
			}
		}
	}

	// 2. Self-signed standalone TLS suppresses Strict-Transport-Security on proxied responses.
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "https://academy.local:8445/", nil)
	req.Header.Set("Accept", "text/html")
	req.AddCookie(sessionCookie)
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 on authenticated standalone request, got %d", rec.Code)
	}
	if hsts := rec.Header().Get("Strict-Transport-Security"); hsts != "" {
		t.Fatalf("expected no HSTS header on self-signed standalone cert, got %q", hsts)
	}

	// 3. Hot-reload access code file without restarting proxy.
	future := time.Now().Add(2 * time.Second)
	if err := os.WriteFile(codeFile, []byte("RotatedClassCode2027!\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	_ = os.Chtimes(codeFile, future, future)

	formNew := url.Values{"trainee_id": {"student-z"}, "access_code": {"RotatedClassCode2027!"}}
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodPost, "/_academy/login", strings.NewReader(formNew.Encode()))
	req.RemoteAddr = "10.20.30.40:55556"
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusSeeOther {
		t.Fatalf("expected rotated access code to succeed with 303, got %d", rec.Code)
	}

	// 4. Repeated WRONG access codes from same NAT IP DO trigger 429 after LoginRateLimit failures.
	for i := 0; i < 2; i++ {
		badForm := url.Values{"trainee_id": {"attacker"}, "access_code": {"WrongCodeWrongCode!!"}}
		rec = httptest.NewRecorder()
		req = httptest.NewRequest(http.MethodPost, "/_academy/login", strings.NewReader(badForm.Encode()))
		req.RemoteAddr = "10.99.99.99:4444"
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		proxy.ServeHTTP(rec, req)
		if rec.Code != http.StatusUnauthorized {
			t.Fatalf("expected 401 on wrong code attempt %d, got %d", i+1, rec.Code)
		}
	}
	badForm := url.Values{"trainee_id": {"attacker"}, "access_code": {"WrongCodeWrongCode!!"}}
	rec = httptest.NewRecorder()
	req = httptest.NewRequest(http.MethodPost, "/_academy/login", strings.NewReader(badForm.Encode()))
	req.RemoteAddr = "10.99.99.99:4444"
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	proxy.ServeHTTP(rec, req)
	if rec.Code != http.StatusTooManyRequests {
		t.Fatalf("expected 429 after exceeding failed login limit, got %d", rec.Code)
	}
}

func mustAtoi(t *testing.T, s string) int {
	t.Helper()
	var n int
	for _, r := range s {
		if r < '0' || r > '9' {
			t.Fatalf("not an int: %q", s)
		}
		n = n*10 + int(r-'0')
	}
	return n
}

var _ = errors.New
