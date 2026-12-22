package hostadmin

import (
	"errors"
	"fmt"
	"math"
	"regexp"
	"sort"
	"strings"
)

var (
	uuidRe        = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)
	requestIDRe   = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$`)
	upsNameRe     = regexp.MustCompile(`^[A-Za-z0-9._:@/-]{1,64}$`)
	sanRe         = regexp.MustCompile(`^[A-Za-z0-9._:-]{1,253}$`)
	storeKeyRe    = regexp.MustCompile(`^[A-Za-z0-9._:-]{1,128}$`)
	ifaceRe       = regexp.MustCompile(`^[A-Za-z0-9._:-]{1,32}$`)
	domainRe      = regexp.MustCompile(`^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$`)
	serviceSlugRe = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$`)
	loginURLRe    = regexp.MustCompile(`^https://[A-Za-z0-9._:-]+(/[A-Za-z0-9._~/%-]*)?$`)
	auditUserRe   = regexp.MustCompile(`^[A-Za-z0-9_.@-]{1,128}$`)
)

const forbiddenReasonChars = "`$;|&<>\\'\"!*?{}[]~"

// ValidatedParams carries strictly validated, typed parameters for an allowlisted action.
type ValidatedParams struct {
	Action string
	Meta   map[string]any

	// ups-configure
	UPSDriver         string
	UPSName           string
	MinBatteryPct     *int
	MinRuntimeSeconds *int
	AutoShutdown      *bool
	PowerOffHost      *bool

	// tls-refresh (strictly sanList ONLY — never rotateKey or extraSans!)
	SANList []string

	// archive-hold-create / release
	StoreKey   string
	IDScope    int
	Generation string
	Reason     string
	HoldID     string
	AuditUser  string

	// host-check / host-health-refresh
	AllowDHCP       bool
	EnsureInstalled bool

	// container-logs
	LogService string
	LogTail    int

	// discover-devices
	InterfaceName string

	// remote-access-enroll
	Domain   string
	Service  string
	LoginURL string

	// os-patch-check / os-patch-apply
	RefreshApt         bool
	IncludeDocker      bool
	IncludeDockerMajor bool
	RebootIfRequired   bool
	AckTPM2RecoveryKey bool
	WaitForIdleSeconds int
}

// IsValidRequestID enforces REQUEST_ID_RE without ".." traversal (accepts both UUIDs and test IDs).
func IsValidRequestID(id string) bool {
	if id == "" || strings.Contains(id, "..") {
		return false
	}
	return requestIDRe.MatchString(id)
}

// IsExactSchemaV1 checks that schemaVersion is an exact integer 1 (not bool, string, or float 1.5).
func IsExactSchemaV1(v any) bool {
	n, ok := exactInt(v)
	return ok && n == SchemaVersion
}

// IsLoopbackUPSHost checks whether host (with optional :port or [::1]) is loopback.
func IsLoopbackUPSHost(host string) bool {
	h := strings.ToLower(strings.TrimSpace(host))
	if strings.HasPrefix(h, "[") && strings.Contains(h, "]") {
		h = h[1:strings.Index(h, "]")]
	} else if strings.Count(h, ":") == 1 {
		h, _, _ = strings.Cut(h, ":")
	}
	return h == "localhost" || h == "127.0.0.1" || h == "::1"
}

// IsLocalUPSTarget enforces driver-aware local/loopback UPS target restriction (PR #292,
// oscar-host-admin.sh:652-664 & .ps1:1170-1193).
func IsLocalUPSTarget(driver, upsName string) bool {
	if upsName == "" {
		return true
	}
	switch driver {
	case "apcupsd":
		return IsLoopbackUPSHost(upsName)
	case "nut", "auto":
		if _, hostPart, hasAt := strings.Cut(upsName, "@"); hasAt {
			return IsLoopbackUPSHost(hostPart)
		}
		if strings.Contains(upsName, ":") {
			return IsLoopbackUPSHost(upsName)
		}
		// Local NUT UPS name without @host (e.g. "myups") defaults to localhost
		return true
	default:
		return !strings.Contains(upsName, "@") && !strings.Contains(upsName, ":")
	}
}

// ValidateActionParams validates action and params with 100% parity to HostAdminBridge.java
// and oscar-host-admin.{sh,ps1}.
func ValidateActionParams(action string, params map[string]any, requestedBy string) (*ValidatedParams, error) {
	if params == nil {
		params = map[string]any{}
	}
	vp := &ValidatedParams{
		Action: action,
		Meta:   map[string]any{},
	}
	if auditUserRe.MatchString(strings.TrimSpace(requestedBy)) {
		vp.AuditUser = strings.TrimSpace(requestedBy)
	}

	switch action {
	case "ups-status", "ups-disable", "ups-dry-run",
		"archive-status", "archive-verify", "archive-hold-list",
		"remote-access-status",
		"rpm-proxy-status", "rpm-proxy-restart", "rpm-proxy-stop",
		"os-patch-export-manifest":
		if err := checkAllowedKeys(params); err != nil {
			return nil, err
		}
		return vp, nil

	case "ups-configure":
		if err := checkAllowedKeys(params, "driver", "minBatteryPct", "minRuntimeSeconds", "autoShutdown", "poweroffHost", "powerOffHost", "upsName"); err != nil {
			return nil, err
		}
		rawDrv, hasDrv := params["driver"]
		drvStr, sok := rawDrv.(string)
		if !hasDrv || !sok {
			return nil, errors.New("driver must be one of: auto, nut, apcupsd, sysfs, win32.")
		}
		drv := strings.TrimSpace(drvStr)
		switch drv {
		case "auto", "nut", "apcupsd", "sysfs", "win32":
		default:
			return nil, errors.New("driver must be one of: auto, nut, apcupsd, sysfs, win32.")
		}
		vp.UPSDriver = drv

		minPct, nok := exactInt(params["minBatteryPct"])
		if !nok || minPct < 10 || minPct > 80 {
			return nil, errors.New("minBatteryPct must be an integer between 10 and 80.")
		}
		vp.MinBatteryPct = &minPct

		minRt, rtok := exactInt(params["minRuntimeSeconds"])
		if !rtok || minRt < 60 || minRt > 3600 {
			return nil, errors.New("minRuntimeSeconds must be an integer between 60 and 3600.")
		}
		vp.MinRuntimeSeconds = &minRt

		autoSd, asok := params["autoShutdown"].(bool)
		if !asok {
			return nil, errors.New("autoShutdown must be a boolean.")
		}
		vp.AutoShutdown = &autoSd

		// PR #292 security boundary: accept both poweroffHost and powerOffHost, reject conflict,
		// and strictly REFUSE poweroffHost=true over the browser/container bridge!
		rawLower, hasLower := params["poweroffHost"]
		rawCamel, hasCamel := params["powerOffHost"]
		var lowerVal, camelVal bool
		if hasLower {
			b, bok := rawLower.(bool)
			if !bok {
				return nil, errors.New("poweroffHost must be a boolean.")
			}
			lowerVal = b
		}
		if hasCamel {
			b, bok := rawCamel.(bool)
			if !bok {
				return nil, errors.New("poweroffHost must be a boolean.")
			}
			camelVal = b
		}
		if hasLower && hasCamel && lowerVal != camelVal {
			return nil, errors.New("Conflicting poweroffHost and powerOffHost values.")
		}
		if !hasLower && !hasCamel {
			return nil, errors.New("poweroffHost must be a boolean.")
		}
		powerOff := lowerVal
		if !hasLower {
			powerOff = camelVal
		}
		if powerOff {
			return nil, errors.New("Enabling physical host power-off (poweroffHost=true) is restricted to the host CLI.")
		}
		vp.PowerOffHost = &powerOff

		if raw, ok := params["upsName"]; ok && raw != nil {
			s, sok := raw.(string)
			if !sok {
				return nil, errors.New("upsName must match ^[A-Za-z0-9._:@/-]{1,64}$ and not start with '-'.")
			}
			trimmed := strings.TrimSpace(s)
			if trimmed != "" {
				if strings.HasPrefix(trimmed, "-") || strings.Contains(trimmed, "..") || !upsNameRe.MatchString(trimmed) {
					return nil, errors.New("upsName must match ^[A-Za-z0-9._:@/-]{1,64}$ and not start with '-'.")
				}
				if !IsLocalUPSTarget(drv, trimmed) {
					return nil, errors.New("Remote network UPS targets must be configured on the host CLI; the browser bridge accepts local or loopback targets only.")
				}
				vp.UPSName = trimmed
			}
		}
		var upsNameMeta any
		if vp.UPSName != "" {
			upsNameMeta = vp.UPSName
		}
		vp.Meta["driver"] = drv
		vp.Meta["minBatteryPct"] = minPct
		vp.Meta["minRuntimeSeconds"] = minRt
		vp.Meta["autoShutdown"] = autoSd
		vp.Meta["poweroffHost"] = powerOff
		vp.Meta["upsName"] = upsNameMeta
		return vp, nil

	case "tls-refresh":
		// Strictly sanList ONLY (NO rotateKey, NO extraSans over browser bridge!).
		if err := checkAllowedKeys(params, "sanList"); err != nil {
			return nil, err
		}
		vp.SANList = []string{}
		if raw, ok := params["sanList"]; ok && raw != nil {
			arr, aok := raw.([]any)
			if !aok {
				return nil, errors.New("parameter 'sanList' must be an array of strings")
			}
			if len(arr) > 16 {
				return nil, errors.New("parameter 'sanList' may contain at most 16 entries")
			}
			for _, item := range arr {
				s, sok := item.(string)
				if !sok {
					return nil, errors.New("each 'sanList' entry must be a string")
				}
				s = strings.TrimSpace(s)
				if s == "" || strings.HasPrefix(s, "-") || strings.Contains(s, "..") || !sanRe.MatchString(s) {
					return nil, fmt.Errorf("invalid SAN entry: %s", s)
				}
				vp.SANList = append(vp.SANList, s)
			}
		}
		vp.Meta["sanList"] = vp.SANList
		return vp, nil

	case "archive-hold-create":
		if err := checkAllowedKeys(params, "storeKey", "idScope", "generation", "reason"); err != nil {
			return nil, err
		}
		sk, sok := params["storeKey"].(string)
		sk = strings.TrimSpace(sk)
		if !sok || sk == "" || strings.HasPrefix(sk, "-") || !storeKeyRe.MatchString(sk) {
			return nil, errors.New("parameter 'storeKey' is required and must be a safe store identifier")
		}
		idScope, iok := exactInt(params["idScope"])
		if !iok || idScope < 0 || idScope > 2147483647 {
			return nil, errors.New("parameter 'idScope' must be an integer between 0 and 2147483647")
		}
		gen, gok := params["generation"].(string)
		gen = strings.TrimSpace(gen)
		if !gok || !uuidRe.MatchString(gen) {
			return nil, errors.New("parameter 'generation' must be a valid UUID")
		}
		reason, rok := params["reason"].(string)
		reason = strings.TrimSpace(reason)
		if !rok || len(reason) == 0 || len(reason) > 200 || strings.HasPrefix(reason, "-") {
			return nil, errors.New("parameter 'reason' must be 1..200 printable characters without leading '-'")
		}
		for _, ch := range reason {
			if ch < 32 || ch == 127 || strings.ContainsRune(forbiddenReasonChars, ch) {
				return nil, errors.New("parameter 'reason' contains prohibited shell or control characters")
			}
		}
		vp.StoreKey = sk
		vp.IDScope = idScope
		vp.Generation = gen
		vp.Reason = reason
		vp.Meta["storeKey"] = sk
		vp.Meta["idScope"] = idScope
		vp.Meta["generation"] = gen
		return vp, nil

	case "archive-hold-release":
		if err := checkAllowedKeys(params, "holdId"); err != nil {
			return nil, err
		}
		holdID, ok := params["holdId"].(string)
		holdID = strings.TrimSpace(holdID)
		if !ok || !uuidRe.MatchString(holdID) {
			return nil, errors.New("parameter 'holdId' must be a valid UUID")
		}
		vp.HoldID = holdID
		vp.Meta["holdId"] = holdID
		return vp, nil

	case "host-check":
		if err := checkAllowedKeys(params, "allowDhcp"); err != nil {
			return nil, err
		}
		b, err := optBool(params, "allowDhcp", false)
		if err != nil {
			return nil, err
		}
		vp.AllowDHCP = b
		return vp, nil

	case "host-health-refresh":
		if err := checkAllowedKeys(params, "ensureInstalled"); err != nil {
			return nil, err
		}
		b, err := optBool(params, "ensureInstalled", false)
		if err != nil {
			return nil, err
		}
		vp.EnsureInstalled = b
		vp.Meta["ensureInstalled"] = b
		return vp, nil

	case "container-logs":
		if err := checkAllowedKeys(params, "service", "tail"); err != nil {
			return nil, err
		}
		svc, ok := params["service"].(string)
		svc = strings.ToLower(strings.TrimSpace(svc))
		if !ok || (svc != "oscar" && svc != "postgres" && svc != "gateway") {
			return nil, errors.New("parameter 'service' must be one of: oscar, postgres, gateway")
		}
		tail := 100
		if raw, exists := params["tail"]; exists && raw != nil {
			n, nok := exactInt(raw)
			if !nok || n < 1 || n > 200 {
				return nil, errors.New("parameter 'tail' must be an integer between 1 and 200")
			}
			tail = n
		}
		vp.LogService = svc
		vp.LogTail = tail
		vp.Meta["service"] = svc
		vp.Meta["tail"] = tail
		return vp, nil

	case "discover-devices":
		if err := checkAllowedKeys(params, "interfaceName"); err != nil {
			return nil, err
		}
		if raw, ok := params["interfaceName"]; ok && raw != nil {
			s, sok := raw.(string)
			if !sok {
				return nil, errors.New("parameter 'interfaceName' must be a string")
			}
			s = strings.TrimSpace(s)
			if s != "" {
				if strings.HasPrefix(s, "-") || !ifaceRe.MatchString(s) {
					return nil, fmt.Errorf("invalid parameter 'interfaceName': %s", s)
				}
				vp.InterfaceName = s
				vp.Meta["interfaceName"] = s
			}
		}
		return vp, nil

	case "remote-access-enroll":
		if err := checkAllowedKeys(params, "domain", "service", "loginUrl"); err != nil {
			return nil, err
		}
		dom, dok := params["domain"].(string)
		dom = strings.TrimSpace(dom)
		if !dok || !domainRe.MatchString(dom) {
			return nil, errors.New("parameter 'domain' is required and must be a valid DNS domain")
		}
		svc, sok := params["service"].(string)
		svc = strings.TrimSpace(svc)
		if !sok || !serviceSlugRe.MatchString(svc) {
			return nil, errors.New("parameter 'service' is required and must be 1-63 lowercase letters, digits, or hyphens")
		}
		loginURL := ""
		if raw, ok := params["loginUrl"]; ok && raw != nil {
			lu, luok := raw.(string)
			if !luok {
				return nil, errors.New("parameter 'loginUrl' must be a string")
			}
			lu = strings.TrimSpace(lu)
			if lu != "" {
				if !loginURLRe.MatchString(lu) {
					return nil, fmt.Errorf("invalid parameter 'loginUrl' (https:// required): %s", lu)
				}
				loginURL = lu
			}
		}
		vp.Domain = dom
		vp.Service = svc
		vp.LoginURL = loginURL
		effLogin := loginURL
		if effLogin == "" {
			effLogin = "https://vpn." + dom
		}
		vp.Meta["domain"] = dom
		vp.Meta["service"] = svc
		vp.Meta["loginUrl"] = effLogin
		return vp, nil

	case "os-patch-check":
		if err := checkAllowedKeys(params, "refreshApt"); err != nil {
			return nil, err
		}
		b, err := optBool(params, "refreshApt", true)
		if err != nil {
			return nil, err
		}
		vp.RefreshApt = b
		vp.Meta["refreshApt"] = b
		return vp, nil

	case "os-patch-apply":
		if err := checkAllowedKeys(params, "confirm", "includeDocker", "includeDockerMajor", "rebootIfRequired", "ackTpm2RecoveryKey", "waitForIdleSeconds"); err != nil {
			return nil, err
		}
		if c, ok := params["confirm"].(string); !ok || c != "PATCH" {
			return nil, errors.New("parameter 'confirm' must equal 'PATCH'")
		}
		incD, err := optBool(params, "includeDocker", true)
		if err != nil {
			return nil, err
		}
		incDMaj, err := optBool(params, "includeDockerMajor", false)
		if err != nil {
			return nil, err
		}
		reb, err := optBool(params, "rebootIfRequired", false)
		if err != nil {
			return nil, err
		}
		ackT, err := optBool(params, "ackTpm2RecoveryKey", false)
		if err != nil {
			return nil, err
		}
		waitS, err := optIntRange(params, "waitForIdleSeconds", 0, 3600, 0)
		if err != nil {
			return nil, err
		}
		vp.IncludeDocker = incD
		vp.IncludeDockerMajor = incDMaj
		vp.RebootIfRequired = reb
		vp.AckTPM2RecoveryKey = ackT
		vp.WaitForIdleSeconds = waitS
		vp.Meta["includeDocker"] = incD
		vp.Meta["includeDockerMajor"] = incDMaj
		vp.Meta["rebootIfRequired"] = reb
		vp.Meta["ackTpm2RecoveryKey"] = ackT
		vp.Meta["waitForIdleSeconds"] = waitS
		return vp, nil

	case "wsl-vhdx-compact":
		if err := checkAllowedKeys(params, "confirm", "waitForIdleSeconds"); err != nil {
			return nil, err
		}
		if c, ok := params["confirm"].(string); !ok || c != "COMPACT" {
			return nil, errors.New("parameter 'confirm' must equal 'COMPACT'")
		}
		waitS, err := optIntRange(params, "waitForIdleSeconds", 0, 3600, 0)
		if err != nil {
			return nil, err
		}
		vp.WaitForIdleSeconds = waitS
		vp.Meta["waitForIdleSeconds"] = waitS
		return vp, nil

	default:
		return nil, fmt.Errorf("unsupported action: %s", action)
	}
}

func checkAllowedKeys(params map[string]any, allowed ...string) error {
	set := make(map[string]bool, len(allowed))
	for _, k := range allowed {
		set[k] = true
	}
	var extra []string
	for k := range params {
		if !set[k] {
			extra = append(extra, k)
		}
	}
	if len(extra) > 0 {
		sort.Strings(extra)
		return fmt.Errorf("unexpected parameter(s): %s", strings.Join(extra, ", "))
	}
	return nil
}

func exactInt(v any) (int, bool) {
	switch n := v.(type) {
	case int:
		return n, true
	case int64:
		return int(n), true
	case float64:
		if math.IsNaN(n) || math.IsInf(n, 0) || math.Trunc(n) != n {
			return 0, false
		}
		return int(n), true
	default:
		return 0, false
	}
}

func optBool(params map[string]any, key string, def bool) (bool, error) {
	raw, ok := params[key]
	if !ok || raw == nil {
		return def, nil
	}
	b, bok := raw.(bool)
	if !bok {
		return false, fmt.Errorf("parameter '%s' must be a boolean", key)
	}
	return b, nil
}

func optIntRange(params map[string]any, key string, minVal, maxVal, def int) (int, error) {
	raw, ok := params[key]
	if !ok || raw == nil {
		return def, nil
	}
	n, nok := exactInt(raw)
	if !nok || n < minVal || n > maxVal {
		return 0, fmt.Errorf("parameter '%s' must be an integer between %d and %d", key, minVal, maxVal)
	}
	return n, nil
}
