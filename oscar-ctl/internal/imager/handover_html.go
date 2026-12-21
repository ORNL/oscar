package imager

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/internal/i18n"
)

// HandoverHTMLPayload contains deployment summary fields for the 11-language interactive HTML guide.
// Secret fields are strictly stripped unless includeSecrets == true (local 0600 workstation copy only).
type HandoverHTMLPayload struct {
	TargetLanguage        string `json:"targetLanguage"`
	Hostname              string `json:"hostname"`
	InstallProfile        string `json:"installProfile"`
	Username              string `json:"username"`
	OperatorUser          string `json:"operatorUser"`
	OscarVersion          string `json:"oscarVersion"`
	UbuntuVersion         string `json:"ubuntuVersion"`
	KeyboardLayout        string `json:"keyboardLayout"`
	Timezone              string `json:"timezone"`
	AutoInitOscar         bool   `json:"autoInitOscar"`
	BundleName            string `json:"bundleName"`
	BundleSHA256          string `json:"bundleSha256"`
	ISOName               string `json:"isoName"`
	LanesFile             string `json:"lanesFile"`
	StaticNetwork         string `json:"staticNetwork"`
	GeneratedUTC          string `json:"generatedUtc"`
	LinuxPasswordPlain    string `json:"-"`
	OscarWebPasswordPlain string `json:"-"`
	OperatorPasswordPlain string `json:"-"`
	LUKSPassphrase        string `json:"-"`
	BackupKeySummary      string `json:"-"`
}

func safeScriptJSON(v any) (string, error) {
	raw, err := json.Marshal(v)
	if err != nil {
		return "", err
	}
	r := strings.NewReplacer(
		"<", `\u003c`,
		">", `\u003e`,
		"&", `\u0026`,
		"\u2028", `\u2028`,
		"\u2029", `\u2029`,
	)
	return r.Replace(string(raw)), nil
}

// RenderHandoverHTML renders a self-contained offline 11-language (+ RTL) interactive HTML guide.
// When includeSecrets is false (the USB copy), ZERO passwords or passphrases appear anywhere in the HTML.
func RenderHandoverHTML(p HandoverHTMLPayload, includeSecrets bool) (string, error) {
	cat, err := i18n.LoadEmbedded()
	if err != nil {
		return "", err
	}
	defaultLang := strings.ToLower(strings.TrimSpace(p.TargetLanguage))
	if !cat.HasLanguage(defaultLang) {
		defaultLang = "en"
	}
	meta := cat.Meta(defaultLang)

	hostname := p.Hostname
	if hostname == "" {
		hostname = "oscar-host"
	}
	profile := p.InstallProfile
	if profile == "" {
		profile = ProfileServer
	}
	username := p.Username
	if username == "" {
		username = "oscaradmin"
	}
	opUser := p.OperatorUser
	if opUser == "" {
		opUser = "oscarop"
	}
	oscarVer := p.OscarVersion
	if oscarVer == "" {
		oscarVer = "4.6"
	}
	ubuntuVer := p.UbuntuVersion
	if ubuntuVer == "" {
		ubuntuVer = "26.04 LTS"
	}
	kb := p.KeyboardLayout
	if kb == "" {
		kb = "us"
	}
	tz := p.Timezone
	if tz == "" {
		tz = "UTC"
	}
	genUTC := p.GeneratedUTC
	if genUTC == "" {
		genUTC = time.Now().UTC().Format(time.RFC3339)
	}

	sanitized := map[string]any{
		"includeSecrets": includeSecrets,
		"defaultLang":    defaultLang,
		"hostname":       hostname,
		"installProfile": profile,
		"username":       username,
		"operatorUser":   opUser,
		"oscarVersion":   oscarVer,
		"ubuntuVersion":  ubuntuVer,
		"targetLanguage": defaultLang,
		"keyboardLayout": kb,
		"timezone":       tz,
		"autoInitOscar":  p.AutoInitOscar,
		"bundleName":     p.BundleName,
		"bundleSha256":   p.BundleSHA256,
		"isoName":        p.ISOName,
		"lanesFile":      p.LanesFile,
		"staticNetwork":  p.StaticNetwork,
		"generatedUtc":   genUTC,
	}
	if includeSecrets {
		sanitized["linuxPassword"] = p.LinuxPasswordPlain
		sanitized["oscarWebPassword"] = p.OscarWebPasswordPlain
		sanitized["operatorPassword"] = p.OperatorPasswordPlain
		sanitized["luksPassphrase"] = p.LUKSPassphrase
		sanitized["backupKey"] = p.BackupKeySummary
	}

	embeddedJSON, err := safeScriptJSON(map[string]any{
		"locales": cat.ExportBundle(),
		"data":    sanitized,
	})
	if err != nil {
		return "", err
	}

	return fmt.Sprintf(`<!doctype html>
<html lang="%s" dir="%s">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light dark">
<title>OSCAR Field Deployment Handover Guide</title>
<style>
  :root {
    color-scheme: light dark;
    --bg: light-dark(#f6f8fa, #0f1419);
    --surface: light-dark(#ffffff, #171e26);
    --surface-2: light-dark(#f0f4f8, #1f2934);
    --border: light-dark(#d0d7de, #303b47);
    --text: light-dark(#1f2328, #e6edf3);
    --muted: light-dark(#59636e, #9aa6b2);
    --accent: light-dark(#0969da, #4da3ff);
    --danger-bg: light-dark(#ffebe9, #3b171b);
    --danger-border: light-dark(#cf222e, #f85149);
    --info-bg: light-dark(#ddf4ff, #112a3e);
    --info-border: light-dark(#0969da, #58a6ff);
    --warn-bg: light-dark(#fff8c5, #382c0e);
    --warn-border: light-dark(#9a6700, #d29922);
  }
  * { box-sizing: border-box; }
  body { margin: 0; font-family: system-ui, -apple-system, "Segoe UI", Roboto, "Noto Sans", sans-serif; background: var(--bg); color: var(--text); line-height: 1.5; }
  .topbar { position: sticky; top: 0; z-index: 10; background: var(--surface); border-block-end: 1px solid var(--border); padding: 0.75rem 1.25rem; display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 0.75rem; }
  .brand { font-weight: 700; font-size: 1.05rem; }
  .controls { display: flex; flex-wrap: wrap; align-items: center; gap: 0.75rem; }
  select, button { font: inherit; font-size: 0.95rem; padding: 0.45rem 0.75rem; border-radius: 0.5rem; border: 1px solid var(--border); background: var(--surface-2); color: var(--text); }
  button.primary { background: var(--accent); color: #fff; border-color: transparent; font-weight: 600; cursor: pointer; }
  main { max-width: 920px; margin: 1.25rem auto; padding-inline: 1rem; display: grid; gap: 1rem; }
  .banner { padding: 0.9rem 1rem; border-radius: 0.65rem; border-inline-start: 5px solid var(--info-border); background: var(--info-bg); font-weight: 600; }
  .banner.confidential { border-inline-start-color: var(--danger-border); background: var(--danger-bg); }
  .card { background: var(--surface); border: 1px solid var(--border); border-radius: 0.75rem; padding: 1.1rem 1.25rem; }
  h1 { margin: 0 0 0.25rem; font-size: 1.35rem; }
  h2 { margin: 0 0 0.75rem; font-size: 1.1rem; border-block-end: 1px solid var(--border); padding-block-end: 0.4rem; }
  table { width: 100%%; border-collapse: collapse; }
  th, td { text-align: start; padding: 0.45rem 0.6rem; border-block-end: 1px solid var(--border); vertical-align: top; }
  th { width: 34%%; color: var(--muted); font-weight: 600; }
  code { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; background: var(--surface-2); padding: 0.12rem 0.35rem; border-radius: 0.3rem; word-break: break-all; }
  ol, ul { margin: 0.35rem 0; padding-inline-start: 1.4rem; }
  li { margin-block-end: 0.45rem; }
  .warn-box { margin-block-start: 0.75rem; padding: 0.75rem 0.9rem; border-radius: 0.5rem; background: var(--warn-bg); border-inline-start: 4px solid var(--warn-border); }
  @media print { :root { color-scheme: light; } body { background: #fff; color: #111; font-size: 10.5pt; } .topbar { display: none !important; } main { margin: 0; max-width: none; padding: 0; gap: 0.65rem; } .card { break-inside: avoid; border-color: #bbb; padding: 0.75rem 0.9rem; } }
</style>
</head>
<body>
<header class="topbar">
  <div class="brand" id="hdr-title">OSCAR</div>
  <div class="controls">
    <label for="lang-select" id="lbl-switch">Language:</label>
    <select id="lang-select"></select>
    <button type="button" class="primary" id="btn-print">Print / Save PDF</button>
  </div>
</header>
<main>
  <div id="mode-banner" class="banner"></div>
  <section class="card">
    <h1 id="doc-heading"></h1>
    <h2 id="sec-overview"></h2>
    <table id="tbl-overview"></table>
  </section>
  <section class="card" id="card-creds" hidden>
    <h2 id="sec-creds"></h2>
    <table id="tbl-creds"></table>
  </section>
  <section class="card">
    <h2 id="sec-steps"></h2>
    <ol id="list-steps"></ol>
    <h3 id="bios-heading"></h3>
    <table id="tbl-bios"></table>
    <div class="warn-box">
      <strong id="safe-heading"></strong>
      <ul id="list-safe"></ul>
    </div>
  </section>
  <section class="card">
    <h2 id="sec-firstboot"></h2>
    <p id="txt-firstboot"></p>
    <h2 id="sec-troubleshoot"></h2>
    <p id="txt-troubleshoot"></p>
  </section>
</main>
<script>
const BUNDLE = %s;
const packs = BUNDLE.locales.packs;
const langs = BUNDLE.locales.index.languages;
const d = BUNDLE.data;
const langSel = document.getElementById("lang-select");
for (const l of langs) {
  const opt = document.createElement("option");
  opt.value = l.code;
  opt.textContent = l.nativeName + " (" + l.englishName + ")";
  langSel.appendChild(opt);
}
function addRow(table, label, value, isCode) {
  const tr = document.createElement("tr");
  const th = document.createElement("th");
  th.textContent = label;
  const td = document.createElement("td");
  if (isCode) { const c = document.createElement("code"); c.textContent = value; td.appendChild(c); }
  else { td.textContent = value; }
  tr.appendChild(th); tr.appendChild(td); table.appendChild(tr);
}
function render(code) {
  const t = packs[code] || packs.en;
  document.documentElement.lang = t.meta.code;
  document.documentElement.dir = t.meta.dir;
  document.title = t.handover.docTitle + " — " + d.hostname;
  document.getElementById("hdr-title").textContent = t.app.title + " · v" + d.oscarVersion;
  document.getElementById("lbl-switch").textContent = t.handover.switchLanguage;
  document.getElementById("btn-print").textContent = t.handover.printBtn;
  document.getElementById("doc-heading").textContent = t.handover.docTitle + " — " + d.hostname;
  const banner = document.getElementById("mode-banner");
  banner.textContent = d.includeSecrets ? t.handover.confidentialBanner : t.handover.publicUsbBanner;
  banner.className = d.includeSecrets ? "banner confidential" : "banner";
  document.getElementById("sec-overview").textContent = t.handover.sectionOverview;
  const tblOv = document.getElementById("tbl-overview");
  tblOv.replaceChildren();
  addRow(tblOv, t.step4.summaryProfile, d.installProfile === "desktop" ? t.step1.desktopTitle : t.step1.serverTitle, false);
  addRow(tblOv, t.step4.summaryHostname, d.hostname, true);
  addRow(tblOv, t.app.versionLabel, "OSCAR v" + d.oscarVersion + " · Ubuntu " + d.ubuntuVersion, false);
  addRow(tblOv, t.step4.summaryTargetLang, d.targetLanguage + " / " + d.keyboardLayout + " (" + d.timezone + ")", true);
  addRow(tblOv, t.step4.summaryAutoInit, d.autoInitOscar ? t.step4.yes : t.step4.no, false);
  if (d.isoName) addRow(tblOv, t.step2.isoLabel, d.isoName, true);
  if (d.bundleName) addRow(tblOv, t.step2.bundleLabel, d.bundleName, true);
  if (d.bundleSha256) addRow(tblOv, "SHA-256", d.bundleSha256, true);
  if (d.lanesFile) addRow(tblOv, t.step3.lanesLabel, d.lanesFile, true);
  if (d.staticNetwork) addRow(tblOv, t.step3.staticIpLabel, d.staticNetwork, true);
  addRow(tblOv, "UTC", d.generatedUtc, true);
  const cardCreds = document.getElementById("card-creds");
  if (d.includeSecrets) {
    cardCreds.hidden = false;
    document.getElementById("sec-creds").textContent = t.handover.sectionCredentials;
    const tblCr = document.getElementById("tbl-creds");
    tblCr.replaceChildren();
    addRow(tblCr, t.step3.linuxUserLabel, d.username, true);
    if (d.linuxPassword) addRow(tblCr, t.step3.linuxPassLabel, d.linuxPassword, true);
    if (d.oscarWebPassword) addRow(tblCr, t.step3.oscarPassLabel, "admin / " + d.oscarWebPassword, true);
    if (d.installProfile === "desktop") {
      addRow(tblCr, t.step3.operatorUserLabel, d.operatorUser, true);
      if (d.operatorPassword) addRow(tblCr, t.step3.operatorPassLabel, d.operatorPassword, true);
    }
    if (d.luksPassphrase) addRow(tblCr, t.step3.luksLabel, d.luksPassphrase, true);
    if (d.backupKey) addRow(tblCr, "Backup Key", d.backupKey, true);
  } else { cardCreds.hidden = true; }
  document.getElementById("sec-steps").textContent = t.handover.sectionInstallSteps;
  const ol = document.getElementById("list-steps");
  ol.replaceChildren();
  for (const s of [t.step5.usbStep1, t.step5.usbStep2, t.step5.usbStep3, d.installProfile === "desktop" ? t.step5.usbStep4Desktop : t.step5.usbStep4Server]) {
    const li = document.createElement("li"); li.textContent = s; ol.appendChild(li);
  }
  document.getElementById("bios-heading").textContent = t.bios.bootKeysHeading;
  const tblBios = document.getElementById("tbl-bios");
  tblBios.replaceChildren();
  for (const row of t.bios.bootKeys) { addRow(tblBios, row.brand, row.key, true); }
  document.getElementById("safe-heading").textContent = t.bios.safeRulesHeading;
  const ulSafe = document.getElementById("list-safe");
  ulSafe.replaceChildren();
  for (const r of [t.bios.safeRule1, t.bios.safeRule2, t.bios.safeRule3]) {
    const li = document.createElement("li"); li.textContent = r; ulSafe.appendChild(li);
  }
  document.getElementById("sec-firstboot").textContent = t.handover.sectionFirstBoot;
  document.getElementById("txt-firstboot").textContent = t.handover.firstBootTip;
  document.getElementById("sec-troubleshoot").textContent = t.handover.sectionTroubleshoot;
  document.getElementById("txt-troubleshoot").textContent = t.handover.troubleshootTip;
}
langSel.value = d.defaultLang;
langSel.addEventListener("change", () => render(langSel.value));
document.getElementById("btn-print").addEventListener("click", () => window.print());
render(d.defaultLang);
</script>
</body>
</html>
`, meta.Code, meta.Dir, embeddedJSON), nil
}

// WriteHandoverHTML atomically writes the 11-language Handover Guide HTML (0600 if confidential, 0644 if public USB copy).
func WriteHandoverHTML(destPath string, p HandoverHTMLPayload, includeSecrets bool) error {
	html, err := RenderHandoverHTML(p, includeSecrets)
	if err != nil {
		return err
	}
	mode := os.FileMode(0o644)
	if includeSecrets {
		mode = 0o600
	}
	return writeFileAtomic(destPath, []byte(html), mode)
}
