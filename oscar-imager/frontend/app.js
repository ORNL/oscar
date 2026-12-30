// OSCAR Installer & Imager — Zero-dependency Wails v3 Frontend
// Communicates strictly in-process via /wails/runtime.js (zero localhost HTTP server).

const SERVICE_PREFIX = "github.com/ORNL/oscar/oscar-imager/backend.ImagerService.";

let wailsRuntime = null;
let syncThemeButtonFn = null;
const state = {
  bootstrap: null,
  catalog: null,
  catalogFailed: false,
  lang: "en",
  mode: "local",
  drives: [],
  selectedDeviceId: "",
  jobRunning: false,
};

async function initRuntime() {
  try {
    wailsRuntime = await import("/wails/runtime.js");
  } catch (err) {
    console.warn("Wails runtime not detected (browser preview mode):", err);
  }
}

async function callBackend(method, ...args) {
  if (!wailsRuntime || !wailsRuntime.Call) {
    throw new Error("OSCAR Imager native backend unavailable.");
  }
  return wailsRuntime.Call.ByName(SERVICE_PREFIX + method, ...args);
}

function $(id) {
  return document.getElementById(id);
}

function announce(msg) {
  const el = $("live-announcer");
  if (el) el.textContent = msg;
}

function lookupKey(obj, dotPath) {
  if (!obj) return "";
  return dotPath.split(".").reduce((acc, part) => (acc && acc[part] !== undefined ? acc[part] : ""), obj);
}

function t(key, fallback = "") {
  if (!state.bootstrap || !state.bootstrap.locales) return fallback || key;
  const pack = state.bootstrap.locales.packs[state.lang] || state.bootstrap.locales.packs["en"];
  const val = lookupKey(pack, key);
  if (typeof val === "string" && val.length > 0) return val;
  const enVal = lookupKey(state.bootstrap.locales.packs["en"], key);
  return typeof enVal === "string" && enVal.length > 0 ? enVal : (fallback || key);
}

function tf(key, vars = {}, fallback = "") {
  let out = t(key, fallback);
  for (const [k, v] of Object.entries(vars)) {
    out = out.replaceAll(`{${k}}`, String(v ?? ""));
  }
  return out;
}

function renderSecurityBanner() {
  const span = $("security-banner-text");
  if (!span) return;
  const raw = t(
    "imager.securityBannerBody",
    "This interface runs unprivileged. Downloads, SHA-256 checksums, and Ed25519 release signatures are verified before a single OS elevation prompt runs the signed {helper} helper."
  );
  const parts = raw.split("{helper}");
  span.textContent = "";
  parts.forEach((part, idx) => {
    if (part) span.appendChild(document.createTextNode(part));
    if (idx < parts.length - 1) {
      const code = document.createElement("code");
      code.dir = "ltr";
      code.textContent = "oscar-ctl";
      span.appendChild(code);
    }
  });
}

function localizedUbuntuLabel(series, fallbackLabel) {
  if (series === "26.04") {
    return t("step2.ubuntu26", "Ubuntu 26.04 LTS (Recommended)");
  }
  if (series === "24.04") {
    return t("step2.ubuntu24", "Ubuntu 24.04 LTS (Legacy)");
  }
  return fallbackLabel || `Ubuntu ${series} LTS`;
}

function renderUbuntuSeriesOptions(useRecommendedDefault = false) {
  const sel = $("ubuntu-series");
  if (!sel) return;
  const man = state.catalog?.manifest;
  const seriesList =
    man && Array.isArray(man.ubuntuSeries) && man.ubuntuSeries.length > 0
      ? man.ubuntuSeries
      : [
          { series: "26.04", label: "Ubuntu 26.04 LTS (Recommended)" },
          { series: "24.04", label: "Ubuntu 24.04 LTS (Legacy)" },
        ];
  const prev = sel.value;
  sel.innerHTML = "";
  for (const opt of seriesList) {
    const el = document.createElement("option");
    el.value = opt.series;
    el.textContent = localizedUbuntuLabel(opt.series, opt.label);
    sel.appendChild(el);
  }
  if (!useRecommendedDefault && seriesList.some((o) => o.series === prev)) {
    sel.value = prev;
  } else if (man?.recommendedUbuntuSeries && seriesList.some((o) => o.series === man.recommendedUbuntuSeries)) {
    sel.value = man.recommendedUbuntuSeries;
  } else if (seriesList.some((o) => o.series === prev)) {
    sel.value = prev;
  }
}

function renderReleaseManifestPill() {
  const pill = $("release-manifest-pill");
  if (!pill) return;
  if (state.catalogFailed) {
    pill.textContent = t("imager.releaseOfflineFallback", "Offline / Air-Gapped Mode — using built-in Ubuntu LTS options.");
    pill.style.borderColor = "var(--border)";
    return;
  }
  const cat = state.catalog;
  if (!cat) {
    pill.textContent = t("imager.checkingRelease", "Checking Latest OSCAR release on GitHub…");
    pill.style.borderColor = "var(--border)";
    return;
  }
  const man = cat.manifest;
  if (cat.warning) {
    pill.textContent = "⚠ " + cat.warning;
    pill.style.borderColor = "var(--danger)";
  } else if (cat.online && man?.latestVersion) {
    const badge = man.signatureVerified
      ? t("imager.badgeEd25519", "Ed25519 Signed")
      : t("imager.badgeGitHub", "GitHub Latest");
    pill.textContent = tf(
      "imager.releaseOnline",
      { version: man.latestVersion, badge },
      `✓ Latest published on GitHub: OSCAR v${man.latestVersion} (${badge})`
    );
    pill.style.borderColor = "var(--info-border)";
  } else {
    pill.textContent = t("imager.releaseOffline", "Offline / Air-Gapped Mode — select local verified files or cached downloads.");
    pill.style.borderColor = "var(--border)";
  }

  const updBanner = $("imager-update-banner");
  if (updBanner) {
    if (cat.updateRecommended && man?.minImagerVersion) {
      $("imager-update-desc").textContent = tf(
        "imager.updateBannerDesc",
        { latest: man.latestVersion, min: man.minImagerVersion },
        `OSCAR v${man.latestVersion} recommends OSCAR Imager v${man.minImagerVersion} or newer for full compatibility.`
      );
      updBanner.hidden = false;
    } else {
      updBanner.hidden = true;
    }
  }
}

function applyLanguage(code) {
  const langs = state.bootstrap?.locales?.index?.languages || [];
  const meta = langs.find((l) => l.code === code) || { code: "en", dir: "ltr", defaultKeyboard: "us" };
  state.lang = meta.code;
  document.documentElement.lang = meta.code;
  document.documentElement.dir = meta.dir === "rtl" ? "rtl" : "ltr";

  document.querySelectorAll("[data-i18n]").forEach((el) => {
    const key = el.getAttribute("data-i18n");
    const val = t(key);
    if (val) el.textContent = val;
  });

  document.querySelectorAll("[data-i18n-placeholder]").forEach((el) => {
    const key = el.getAttribute("data-i18n-placeholder");
    const val = t(key);
    if (val) el.setAttribute("placeholder", val);
  });

  document.querySelectorAll("[data-i18n-aria-label]").forEach((el) => {
    const key = el.getAttribute("data-i18n-aria-label");
    const val = t(key);
    if (val) el.setAttribute("aria-label", val);
  });

  const uiLangSelect = $("ui-lang-select");
  if (uiLangSelect) uiLangSelect.setAttribute("aria-label", t("app.languageLabel", "Installer Language"));

  const titleText = t("app.title", "OSCAR Installer & Imager");
  document.title = titleText;
  $("app-title").textContent = titleText;
  $("app-subtitle").textContent = t("app.subtitle", "Open Source Central Alarm and Response");
  $("bios-help-btn").textContent = t("app.biosHelpBtn", "BIOS & Boot Keys");

  if (state.bootstrap) {
    $("host-badge").textContent = `${state.bootstrap.hostOs}/${state.bootstrap.hostArch} · v${state.bootstrap.version}`;
  }

  renderSecurityBanner();
  renderUbuntuSeriesOptions(false);
  renderReleaseManifestPill();
  renderLocalStatusBanner(state.bootstrap?.localStatus);
  if (syncThemeButtonFn) syncThemeButtonFn();
  renderBiosKeys();
  updateModeUI();
  updateSummary();
}

function renderBiosKeys() {
  const pack = state.bootstrap?.locales?.packs[state.lang] || state.bootstrap?.locales?.packs["en"];
  const keys = pack?.bios?.bootKeys || [];
  const tbody = $("bios-keys-tbody");
  tbody.innerHTML = "";
  for (const row of keys) {
    const tr = document.createElement("tr");
    const tdBrand = document.createElement("td");
    tdBrand.textContent = row.brand || "";
    const tdKey = document.createElement("td");
    tdKey.textContent = row.key || "";
    tr.append(tdBrand, tdKey);
    tbody.appendChild(tr);
  }
}

function setupThemeToggle() {
  const btn = $("theme-toggle-btn");
  const meta = document.querySelector('meta[name="color-scheme"]');
  const mql = window.matchMedia("(prefers-color-scheme: dark)");

  function effectiveDark() {
    if (meta.content === "dark") return true;
    if (meta.content === "light") return false;
    return mql.matches;
  }

  function syncButton() {
    const isDark = effectiveDark();
    btn.setAttribute("aria-pressed", String(isDark));
    btn.textContent = isDark ? t("imager.themeLight", "☀ Light") : t("imager.themeDark", "☾ Dark");
    btn.title = isDark ? t("app.themeToggleToLight", "Switch to light theme") : t("app.themeToggleToDark", "Switch to dark theme");
  }

  syncThemeButtonFn = syncButton;

  btn.addEventListener("click", () => {
    const nextDark = !effectiveDark();
    const systemDark = mql.matches;
    if (nextDark === systemDark) {
      meta.content = "light dark";
      try { localStorage.removeItem("oscar-imager-theme"); } catch (_) {}
    } else {
      meta.content = nextDark ? "dark" : "light";
      try { localStorage.setItem("oscar-imager-theme", meta.content); } catch (_) {}
    }
    syncButton();
  });

  mql.addEventListener("change", syncButton);
  syncButton();
}

function updateModeUI() {
  const isLocal = state.mode === "local";
  const isDesktop = state.mode === "desktop";

  document.querySelectorAll(".local-only").forEach((el) => { el.hidden = !isLocal; });
  document.querySelectorAll(".usb-only").forEach((el) => { el.hidden = isLocal; });
  document.querySelectorAll(".desktop-only").forEach((el) => { el.hidden = !isDesktop; });

  const isMac = state.bootstrap?.hostOs === "darwin";
  document.querySelectorAll(".mac-only").forEach((el) => { el.hidden = !(isLocal && isMac); });

  const startBtn = $("start-job-btn");
  if (isLocal) {
    const existing = state.bootstrap?.localStatus;
    if (existing?.installed && existing?.upgradeEligible) {
      startBtn.textContent = tf(
        "imager.upgradeLocalBtn",
        { version: existing.installedVersion || "4.x" },
        `Upgrade Local OSCAR (${existing.installedVersion || "4.x"})`
      );
    } else {
      startBtn.textContent = t("step4.buildBtnLocal", "Install OSCAR on This Computer");
    }
  } else {
    startBtn.textContent = t("step4.buildBtnUsb", "Create OSCAR Autoinstall USB");
  }

  refreshCacheStatus();
  if (!isLocal) {
    refreshDrives();
  }
  updateSummary();
}

async function refreshReleaseCatalog() {
  try {
    const cat = await callBackend("FetchReleaseCatalog");
    state.catalog = cat;
    state.catalogFailed = false;
    renderUbuntuSeriesOptions(true);
    renderReleaseManifestPill();
    refreshCacheStatus();
  } catch (_) {
    state.catalogFailed = true;
    renderReleaseManifestPill();
  }
}

async function refreshCacheStatus() {
  try {
    const profile = state.mode === "desktop" ? "desktop" : "server";
    const series = $("ubuntu-series").value || "26.04";
    const latestVer = state.catalog?.manifest?.latestVersion || "";
    const cache = await callBackend("InspectCache", profile, series, latestVer);
    const box = $("cache-status-pill");
    const ready = state.mode === "local" ? cache.readyForLocal : cache.readyForUsb;
    if (ready) {
      const verNote = latestVer ? ` (v${latestVer})` : "";
      box.textContent = "✓ " + t("step2.cacheReady", "Verified cached files found locally — will reuse!") + verNote;
      box.style.borderColor = "var(--info-border)";
    } else if (state.mode !== "local" && cache.bundleCachedVersion && latestVer && cache.bundleCachedVersion !== latestVer) {
      box.textContent = tf(
        "imager.cacheStale",
        { cached: cache.bundleCachedVersion, latest: latestVer },
        `Cached OSCAR v${cache.bundleCachedVersion} found, but GitHub Latest is v${latestVer} — will automatically download & verify v${latestVer}.`
      );
      box.style.borderColor = "var(--warn-border)";
    } else if (state.mode === "local" && cache.archiveCachedVersion && latestVer && cache.archiveCachedVersion !== latestVer) {
      box.textContent = tf(
        "imager.cacheStale",
        { cached: cache.archiveCachedVersion, latest: latestVer },
        `Cached OSCAR v${cache.archiveCachedVersion} found, but GitHub Latest is v${latestVer} — will automatically download & verify v${latestVer}.`
      );
      box.style.borderColor = "var(--warn-border)";
    } else if (state.mode === "local") {
      box.textContent = t(
        "imager.cacheMissingLocal",
        "Connected OSCAR release (~480 MiB) will be downloaded and verified automatically when you start."
      );
      box.style.borderColor = "var(--border)";
    } else {
      box.textContent = t("step2.cacheMissing", "Files will be downloaded and verified automatically when you start.");
      box.style.borderColor = "var(--border)";
    }
  } catch (_) {}
}

async function refreshDrives() {
  const list = $("drive-list");
  list.innerHTML = `<p class="hint">${escapeText(t("imager.scanningDrives", "Scanning removable USB drives…"))}</p>`;
  try {
    const drives = await callBackend("ListDrives");
    state.drives = Array.isArray(drives) ? drives : [];
    renderDrives();
  } catch (err) {
    list.innerHTML = `<p class="field-error">${escapeText(String(err))}</p>`;
  }
}

function driveId(d) {
  return (d && (d.id || d.deviceId)) || "";
}

function driveModel(d) {
  return (d && (d.label || d.model)) || "USB Drive";
}

function driveTransport(d) {
  return (d && (d.bus || d.transport)) || "USB";
}

function driveTooSmall(d) {
  if (!d) return false;
  // Retail 16 GB USB flash sticks report ~14.4–14.9 GiB (13 GiB floor for Desktop);
  // retail 8 GB sticks report ~7.2–7.5 GiB (7 GiB floor for Server).
  if (typeof d.sizeBytes === "number" && d.sizeBytes > 0) {
    const minBytes = state.mode === "desktop" ? 13 * 1024 * 1024 * 1024 : 7 * 1024 * 1024 * 1024;
    return d.sizeBytes < minBytes;
  }
  return Boolean(d.tooSmall);
}

function renderDrives() {
  const list = $("drive-list");
  list.innerHTML = "";
  if (state.drives.length === 0) {
    state.selectedDeviceId = "";
    const p = document.createElement("p");
    p.className = "hint";
    p.textContent = t("step4.noDrives", "No removable USB drive detected.");
    list.appendChild(p);
    return;
  }

  if (!state.drives.some((d) => driveId(d) === state.selectedDeviceId)) {
    state.selectedDeviceId = driveId(state.drives[0]);
  }

  for (const d of state.drives) {
    const id = driveId(d);
    const label = document.createElement("label");
    label.className = "drive-item";

    const radio = document.createElement("input");
    radio.type = "radio";
    radio.name = "usb-drive";
    radio.value = id;
    radio.checked = id === state.selectedDeviceId;
    radio.addEventListener("change", () => {
      state.selectedDeviceId = id;
      updateSummary();
    });

    const info = document.createElement("div");
    const title = document.createElement("div");
    title.className = "mode-title";
    const modelBdi = document.createElement("bdi");
    modelBdi.dir = "ltr";
    modelBdi.textContent = d.sizeHuman ? `${driveModel(d)} (${d.sizeHuman})` : driveModel(d);
    title.appendChild(modelBdi);

    const meta = document.createElement("div");
    meta.className = "drive-meta";
    const idBdi = document.createElement("bdi");
    idBdi.dir = "ltr";
    idBdi.textContent = id;
    const busBdi = document.createElement("bdi");
    busBdi.dir = "ltr";
    busBdi.textContent = driveTransport(d);
    meta.append(idBdi, " · ", busBdi);

    info.append(title, meta);
    if (driveTooSmall(d)) {
      const warn = document.createElement("div");
      warn.className = "drive-warn";
      warn.textContent = t("step4.driveTooSmall", "Warning: smaller than 16 GB.");
      info.appendChild(warn);
    }

    label.append(radio, info);
    list.appendChild(label);
  }
}

function updateSummary() {
  const modeLabel =
    state.mode === "local"
      ? t("step1.localTitle", "Install OSCAR on This Computer")
      : state.mode === "desktop"
        ? t("step1.desktopTitle", "Standalone Desktop Workstation USB")
        : t("step1.serverTitle", "Dedicated Server USB");
  $("sum-mode").textContent = modeLabel;
  $("sum-hostname").textContent = $("cfg-hostname").value.trim() || "oscar-host";

  const targetLang = $("cfg-target-lang").value || state.lang;
  const kbd = $("cfg-keyboard").value.trim() || "us";
  const tz = $("cfg-timezone").value.trim() || "UTC";
  $("sum-lang").textContent = `${targetLang.toUpperCase()} (${kbd}) · ${tz}`;

  const bits = [];
  if ($("cfg-oscar-pass").value) {
    bits.push(t("imager.secCustomWebPw", "Custom Web Admin PW"));
  } else if (state.mode !== "local" && $("cfg-auto-init").checked) {
    bits.push(t("imager.secAutoWebPw", "Auto-Gen Web Admin PW"));
  }
  if (state.mode !== "local") {
    bits.push(
      $("cfg-linux-pass").value
        ? t("imager.secCustomLinuxPw", "Custom Linux PW")
        : t("imager.secAutoLinuxPw", "Auto-Gen Strong Linux PW")
    );
    if ($("cfg-luks-pass").value) bits.push("LUKS2");
    if ($("cfg-wifi-ssid").value.trim()) bits.push("Wi-Fi");
    if ($("cfg-lanes-file").value.trim()) bits.push(t("imager.secLanesKit", "Lanes Kit"));
  } else {
    bits.push(tf("imager.secPort", { port: $("https-port").value || "443" }, `Port ${$("https-port").value || "443"}`));
    if ($("cfg-federation-url").value.trim()) bits.push(t("imager.secFederationHub", "Federation Hub"));
  }
  $("sum-security").textContent = bits.join(" · ") || t("imager.secDefault", "Default secure settings");
}

function setFieldValidation(inputId, errorId, message) {
  const input = $(inputId);
  const err = errorId ? $(errorId) : null;
  const invalid = Boolean(message);
  if (input) {
    input.setAttribute("aria-invalid", invalid ? "true" : "false");
  }
  if (err) {
    if (invalid) err.textContent = message;
    err.hidden = !invalid;
  }
}

function clearSettingsErrors() {
  for (const [inputId, errId] of [
    ["cfg-hostname", "err-hostname"],
    ["cfg-username", "err-username"],
    ["cfg-linux-pass", "err-linux-pass"],
    ["cfg-oscar-pass", "err-oscar-pass"],
    ["cfg-luks-pass", "err-luks-pass"],
  ]) {
    setFieldValidation(inputId, errId, "");
  }
  const summary = $("settings-validation-error");
  if (summary) {
    summary.textContent = "";
    summary.hidden = true;
  }
}

function validateSettingsForm() {
  clearSettingsErrors();
  let firstBadInput = null;
  let firstError = "";

  const failField = (inputId, errId, message) => {
    setFieldValidation(inputId, errId, message);
    if (!firstBadInput) {
      firstBadInput = $(inputId);
      firstError = message;
    }
  };

  const hostname = $("cfg-hostname").value.trim();
  if (hostname && !/^[A-Za-z0-9][A-Za-z0-9-]{0,62}$/.test(hostname)) {
    failField("cfg-hostname", "err-hostname", t("step3.errHostname", "Letters, numbers, and hyphens only."));
  }

  const oscarPass = $("cfg-oscar-pass").value;
  if (oscarPass && oscarPass.length < 14) {
    failField(
      "cfg-oscar-pass",
      "err-oscar-pass",
      t("step3.errOscarPass", "Enter at least 14 characters for the OSCAR web administrator password.")
    );
  }

  if (state.mode !== "local") {
    const username = $("cfg-username").value.trim();
    if (username && !/^[a-z_][a-z0-9_-]{0,30}$/.test(username)) {
      failField(
        "cfg-username",
        "err-username",
        t("step3.errUsername", "Lowercase letters, numbers, underscores, or hyphens.")
      );
    }
    const linuxPass = $("cfg-linux-pass").value;
    if (linuxPass && linuxPass.length < 12) {
      failField(
        "cfg-linux-pass",
        "err-linux-pass",
        t("step3.errLinuxPass", "Enter at least 12 characters for the system administrator password.")
      );
    }
    const luksPass = $("cfg-luks-pass").value;
    if (luksPass && luksPass.length < 12) {
      failField(
        "cfg-luks-pass",
        "err-luks-pass",
        t("step3.errLuksPass", "LUKS2 passphrase must be at least 12 characters.")
      );
    }
  }

  if (firstBadInput) {
    const summary = $("settings-validation-error");
    if (summary) {
      summary.textContent = firstError;
      summary.hidden = false;
    }
    firstBadInput.scrollIntoView({ block: "center", behavior: "instant" });
    firstBadInput.focus();
    announce(firstError);
    return false;
  }
  return true;
}

function validateBeforeStart() {
  const errEl = $("validation-summary");
  errEl.hidden = true;
  errEl.textContent = "";
  setFieldValidation("install-dir", "err-install-dir", "");

  const hostname = $("cfg-hostname").value.trim();
  if (hostname && !/^[A-Za-z0-9][A-Za-z0-9-]{0,62}$/.test(hostname)) {
    errEl.textContent = t("step3.errHostname", "Invalid hostname.");
    errEl.hidden = false;
    return false;
  }

  const oscarPass = $("cfg-oscar-pass").value;
  if (oscarPass && oscarPass.length < 14) {
    errEl.textContent = t("step3.errOscarPass", "OSCAR web admin password must be at least 14 characters.");
    errEl.hidden = false;
    return false;
  }

  if (state.mode === "local") {
    if (!$("install-dir").value.trim()) {
      const msg = t("imager.errInstallDir", "Please choose an install folder.");
      setFieldValidation("install-dir", "err-install-dir", msg);
      errEl.textContent = msg;
      errEl.hidden = false;
      $("install-dir").focus();
      announce(msg);
      return false;
    }
    const existing = state.bootstrap?.localStatus;
    if (existing?.installed && !existing?.upgradeEligible) {
      errEl.textContent = existing.message || t("imager.errLegacyNoUpgrade", "Legacy pre-4.0 installation cannot be upgraded in place.");
      errEl.hidden = false;
      return false;
    }
    return true;
  }

  if (!state.selectedDeviceId) {
    errEl.textContent = t("step4.selectDrivePrompt", "Select a removable USB drive first.");
    errEl.hidden = false;
    return false;
  }
  const linuxPass = $("cfg-linux-pass").value;
  if (linuxPass && linuxPass.length < 12) {
    errEl.textContent = t("step3.errLinuxPass", "Linux password must be at least 12 characters.");
    errEl.hidden = false;
    return false;
  }
  const luksPass = $("cfg-luks-pass").value;
  if (luksPass && luksPass.length < 12) {
    errEl.textContent = t("step3.errLuksPass", "LUKS2 passphrase must be at least 12 characters.");
    errEl.hidden = false;
    return false;
  }
  return true;
}

function buildJobRequest(confirmToken = "") {
  return {
    mode: state.mode,
    ubuntuSeries: $("ubuntu-series").value || "26.04",
    oscarVersion: "",
    isoPath: $("iso-path").value.trim(),
    bundlePath: $("bundle-path").value.trim(),
    localZipPath: $("local-zip-path").value.trim(),
    installDir: $("install-dir").value.trim(),
    localRuntime: $("local-runtime").value || "auto",
    httpsPort: parseInt($("https-port").value || "443", 10) || 443,
    backupMode: $("backup-mode").value || "disabled",
    backupDir: $("cfg-backup-dir").value.trim(),
    federationHubUrl: $("cfg-federation-url").value.trim(),
    installMacDaemon: $("install-mac-daemon").checked,
    deviceId: state.selectedDeviceId,
    confirmToken,
    hostname: $("cfg-hostname").value.trim() || (state.mode === "local" ? "localhost" : "oscar-host"),
    username: $("cfg-username").value.trim() || "oscaradmin",
    linuxPassword: $("cfg-linux-pass").value,
    operatorUser: $("cfg-op-user").value.trim() || "oscarop",
    operatorPassword: $("cfg-op-pass").value,
    oscarWebPassword: $("cfg-oscar-pass").value,
    luksPassphrase: $("cfg-luks-pass").value,
    requireSudoPassword: $("cfg-require-sudo").checked,
    sshKeyFile: $("cfg-ssh-key").value.trim(),
    sshKeysOnly: $("cfg-ssh-keys-only").checked,
    lanesFile: $("cfg-lanes-file").value.trim(),
    seedDir: $("cfg-seed-dir").value.trim(),
    autoInitOscar: $("cfg-auto-init").checked,
    staticIp: $("cfg-static-ip").value.trim(),
    gateway: $("cfg-gateway").value.trim(),
    dns: $("cfg-dns").value.trim(),
    ntp: $("cfg-ntp").value.trim(),
    wifiSsid: $("cfg-wifi-ssid").value.trim(),
    wifiPassword: $("cfg-wifi-pass").value,
    wifiSecurity: $("cfg-wifi-sec").value || "wpa2-psk",
    wifiCountry: ($("cfg-wifi-country").value.trim() || "US").toUpperCase(),
    wifiHidden: $("cfg-wifi-hidden").checked,
    targetLanguage: $("cfg-target-lang").value || state.lang,
    keyboardLayout: $("cfg-keyboard").value.trim() || "us",
    timezone: $("cfg-timezone").value.trim() || "UTC",
  };
}

async function launchJob(confirmToken = "") {
  const req = buildJobRequest(confirmToken);
  state.jobRunning = true;
  $("config-cards").hidden = true;
  $("progress-panel").hidden = false;
  $("completion-panel").hidden = true;
  $("cancel-job-btn").hidden = false;
  $("cancel-job-btn").disabled = false;

  try {
    await callBackend("StartJob", req);
    announce(t("imager.workingHeading", "Working…"));
  } catch (err) {
    renderSnapshot({
      status: "failed",
      phaseIndex: 0,
      percent: 0,
      message: t("step4.statusFailed", "Setup encountered a problem"),
      error: String(err),
      logs: ["ERROR: " + String(err)],
      result: {},
    });
  }
}

function renderSnapshot(snap) {
  if (!snap) return;
  const pct = Math.max(0, Math.min(100, snap.percent || 0));
  $("progress-fill").style.width = `${pct}%`;
  $("progress-bar-wrap").setAttribute("aria-valuenow", String(pct));
  $("progress-message").textContent = snap.error ? snap.error : (snap.message || "");
  $("progress-metrics").textContent = snap.metrics || "";

  document.querySelectorAll("#phase-steps li").forEach((li) => {
    const idx = parseInt(li.dataset.phase, 10);
    li.classList.remove("active", "done");
    if (snap.status === "done" || idx < snap.phaseIndex) {
      li.classList.add("done");
    } else if (idx === snap.phaseIndex) {
      li.classList.add("active");
    }
  });

  if (Array.isArray(snap.logs)) {
    const logEl = $("job-log");
    logEl.textContent = snap.logs.join("\n");
    logEl.scrollTop = logEl.scrollHeight;
  }

  if (snap.status === "done") {
    state.jobRunning = false;
    $("cancel-job-btn").hidden = true;
    $("progress-heading").textContent = state.mode === "local"
      ? t("step5.headingLocal", "OSCAR Is Installed and Running!")
      : t("step5.headingUsb", "Your OSCAR Autoinstall USB Is Ready!");
    $("completion-title").textContent = $("progress-heading").textContent;
    $("completion-desc").textContent = state.mode === "local"
      ? t("step5.introLocal", "OSCAR is verified and running on this computer.")
      : t("step5.introUsb", "Safely unplug the USB drive and take it to the target computer.");

    const res = snap.result || {};
    $("btn-open-oscar").hidden = !res.oscarUrl;
    $("btn-open-pdf").hidden = !res.handoverPdf;
    $("btn-open-html").hidden = !res.handoverHtml;
    $("completion-panel").hidden = false;
    announce($("progress-heading").textContent);
  } else if (snap.status === "failed" || snap.status === "cancelled") {
    state.jobRunning = false;
    $("cancel-job-btn").hidden = true;
    $("progress-heading").textContent = t("step4.statusFailed", "Setup encountered a problem");
    $("completion-title").textContent = $("progress-heading").textContent;
    $("completion-desc").textContent = snap.error || t("imager.operationIncomplete", "Operation did not complete.");
    $("btn-open-oscar").hidden = true;
    $("btn-open-pdf").hidden = true;
    $("btn-open-html").hidden = true;
    $("completion-panel").hidden = false;
    announce(t("step4.statusFailed", "Setup encountered a problem"));
  }
}

function escapeText(str) {
  return String(str).replace(/[&<>"']/g, (ch) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[ch]));
}

function wireEvents() {
  $("ui-lang-select").addEventListener("change", (e) => {
    applyLanguage(e.target.value);
  });

  document.querySelectorAll('input[name="setup-mode"]').forEach((radio) => {
    radio.addEventListener("change", (e) => {
      state.mode = e.target.value;
      updateModeUI();
    });
  });

  $("ubuntu-series").addEventListener("change", refreshCacheStatus);
  $("refresh-drives-btn").addEventListener("click", refreshDrives);
  $("https-port").addEventListener("change", updateSummary);

  $("install-dir").addEventListener("input", () => {
    if ($("install-dir").value.trim()) {
      setFieldValidation("install-dir", "err-install-dir", "");
    }
  });
  $("install-dir").addEventListener("blur", () => {
    if (state.mode === "local" && !$("install-dir").value.trim()) {
      setFieldValidation("install-dir", "err-install-dir", t("imager.errInstallDir", "Please choose an install folder."));
    }
  });
  $("install-dir").addEventListener("change", async () => {
    const dir = $("install-dir").value.trim();
    if (!dir) {
      setFieldValidation("install-dir", "err-install-dir", t("imager.errInstallDir", "Please choose an install folder."));
      return;
    }
    setFieldValidation("install-dir", "err-install-dir", "");
    try {
      const st = await callBackend("InspectLocalInstall", dir);
      if (state.bootstrap) state.bootstrap.localStatus = st;
      renderLocalStatusBanner(st);
      updateModeUI();
    } catch (_) {}
  });

  // Native Browse buttons
  document.querySelectorAll("[data-browse]").forEach((btn) => {
    btn.addEventListener("click", async () => {
      const kind = btn.getAttribute("data-browse");
      const targetId = btn.getAttribute("data-target");
      try {
        const chosen = await callBackend("BrowseFile", kind);
        if (chosen) {
          $(targetId).value = chosen;
          $(targetId).dispatchEvent(new Event("change"));
          updateSummary();
        }
      } catch (err) {
        announce(String(err));
      }
    });
  });

  // Strong password generator buttons
  document.querySelectorAll("[data-gen-pass]").forEach((btn) => {
    btn.addEventListener("click", async () => {
      const targetId = btn.getAttribute("data-gen-pass");
      try {
        const pw = await callBackend("GeneratePassword", 4, 4);
        const input = $(targetId);
        input.value = pw;
        input.type = "text";
        input.setAttribute("aria-invalid", "false");
        updateSummary();
        announce("Strong password generated.");
      } catch (err) {
        announce(String(err));
      }
    });
  });

  // Settings native <dialog>
  const settingsDlg = $("settings-dialog");
  const settingsForm = $("settings-form");
  let settingsSnapshot = null;
  const captureSettingsSnapshot = () => {
    const snap = {};
    settingsForm.querySelectorAll("input, select").forEach((el) => {
      if (!el.id) return;
      snap[el.id] = el.type === "checkbox" ? el.checked : el.value;
    });
    return snap;
  };
  const restoreSettingsSnapshot = (snap) => {
    if (!snap) return;
    settingsForm.querySelectorAll("input, select").forEach((el) => {
      if (!el.id || !(el.id in snap)) return;
      if (el.type === "checkbox") {
        el.checked = Boolean(snap[el.id]);
      } else {
        el.value = snap[el.id];
      }
    });
  };
  $("open-settings-btn").addEventListener("click", () => {
    settingsSnapshot = captureSettingsSnapshot();
    clearSettingsErrors();
    settingsDlg.showModal();
  });
  settingsForm.addEventListener("submit", (e) => {
    const action = e.submitter ? e.submitter.value : "save";
    if (action === "save" && !validateSettingsForm()) {
      e.preventDefault();
    }
  });
  for (const [inputId, errId] of [
    ["cfg-hostname", "err-hostname"],
    ["cfg-username", "err-username"],
    ["cfg-linux-pass", "err-linux-pass"],
    ["cfg-oscar-pass", "err-oscar-pass"],
    ["cfg-luks-pass", "err-luks-pass"],
  ]) {
    const el = $(inputId);
    if (el) {
      el.addEventListener("input", () => setFieldValidation(inputId, errId, ""));
    }
  }
  settingsDlg.addEventListener("close", () => {
    const val = settingsDlg.returnValue;
    settingsDlg.returnValue = "";
    clearSettingsErrors();
    if (val === "save") {
      settingsSnapshot = null;
      updateSummary();
      announce("Site settings updated.");
    } else if (settingsSnapshot) {
      restoreSettingsSnapshot(settingsSnapshot);
      settingsSnapshot = null;
      updateSummary();
    }
  });

  // Target language auto-fills recommended keyboard layout
  $("cfg-target-lang").addEventListener("change", (e) => {
    const langs = state.bootstrap?.locales?.index?.languages || [];
    const found = langs.find((l) => l.code === e.target.value);
    const kbd = found && (found.defaultKeyboard || found.keyboard);
    if (kbd) {
      $("cfg-keyboard").value = kbd;
    }
  });

  // BIOS Help native <dialog>
  const biosDlg = $("bios-dialog");
  $("bios-help-btn").addEventListener("click", () => biosDlg.showModal());
  biosDlg.addEventListener("close", () => { biosDlg.returnValue = ""; });

  // Progressive enhancement for closedby="any" on WebKitGTK / Safari engines
  if (!("closedBy" in HTMLDialogElement.prototype)) {
    const outside = (e, dialog) => {
      const r = dialog.getBoundingClientRect();
      return e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom;
    };
    for (const dialog of document.querySelectorAll('dialog[closedby="any"]')) {
      let pressedOutside = false;
      dialog.addEventListener("pointerdown", (e) => { pressedOutside = outside(e, dialog); });
      dialog.addEventListener("pointerup", (e) => { if (pressedOutside && outside(e, dialog)) dialog.close(); });
    }
  }

  // Destructive USB erase confirmation native <dialog>
  const confirmDlg = $("confirm-usb-dialog");
  const confirmInput = $("confirm-erase-input");
  const confirmSubmit = $("confirm-erase-submit");

  confirmInput.addEventListener("input", () => {
    confirmSubmit.disabled = confirmInput.value.trim() !== "ERASE-USB";
  });

  confirmDlg.addEventListener("close", () => {
    const val = confirmDlg.returnValue;
    confirmDlg.returnValue = "";
    if (val === "confirm" && confirmInput.value.trim() === "ERASE-USB") {
      launchJob("ERASE-USB");
    }
  });

  // Primary CTA
  $("start-job-btn").addEventListener("click", () => {
    if (!validateBeforeStart()) return;
    if (state.mode === "local") {
      launchJob("");
      return;
    }
    const drive = state.drives.find((d) => driveId(d) === state.selectedDeviceId);
    $("confirm-drive-summary").textContent = drive
      ? `${driveModel(drive)}${drive.sizeHuman ? ` (${drive.sizeHuman})` : ""} — ${driveId(drive)}`
      : state.selectedDeviceId;
    confirmInput.value = "";
    confirmSubmit.disabled = true;
    confirmDlg.showModal();
  });

  // Progress / completion actions
  $("cancel-job-btn").addEventListener("click", async () => {
    $("cancel-job-btn").disabled = true;
    try { await callBackend("CancelJob"); } catch (_) {}
  });

  $("btn-open-oscar").addEventListener("click", () => callBackend("OpenArtifact", "oscarUrl"));
  $("btn-open-pdf").addEventListener("click", () => callBackend("OpenArtifact", "handoverPdf"));
  $("btn-open-html").addEventListener("click", () => callBackend("OpenArtifact", "handoverHtml"));
  $("open-imager-update-btn").addEventListener("click", () => callBackend("OpenArtifact", "imagerUpdate"));
  $("btn-new-job").addEventListener("click", () => {
    $("progress-panel").hidden = true;
    $("config-cards").hidden = false;
    refreshCacheStatus();
    if (state.mode !== "local") refreshDrives();
  });
}

function renderLocalStatusBanner(st) {
  const banner = $("existing-install-banner");
  if (!st || !st.installed) {
    banner.hidden = true;
    return;
  }
  banner.hidden = false;
  $("existing-install-title").textContent = st.upgradeEligible
    ? tf(
        "imager.existingUpgradeTitle",
        { version: st.installedVersion || "4.x" },
        `OSCAR ${st.installedVersion || "4.x"} detected — Safe In-Place Upgrade Ready`
      )
    : tf(
        "imager.existingLegacyTitle",
        { version: st.installedVersion || "pre-4.0" },
        `Unsupported Legacy OSCAR (${st.installedVersion || "pre-4.0"}) Detected`
      );
  $("existing-install-desc").textContent = st.message || "";
}

async function main() {
  setupThemeToggle();
  wireEvents();
  await initRuntime();

  if (wailsRuntime?.Events?.On) {
    wailsRuntime.Events.On("imager:progress", (ev) => {
      const snap = ev && ev.data ? ev.data : ev;
      renderSnapshot(snap);
    });
  }

  try {
    const info = await callBackend("Bootstrap");
    state.bootstrap = info;
    $("host-badge").textContent = `${info.hostOs}/${info.hostArch} · v${info.version}`;
    $("install-dir").value = info.defaultInstallDir || "";
    $("cfg-timezone").value = info.detectedTimezone || "UTC";

    const uiSelect = $("ui-lang-select");
    const targetSelect = $("cfg-target-lang");
    uiSelect.innerHTML = "";
    targetSelect.innerHTML = "";
    for (const lang of info.locales.index.languages) {
      const opt1 = document.createElement("option");
      opt1.value = lang.code;
      opt1.textContent = lang.nativeName;
      uiSelect.appendChild(opt1);

      const opt2 = document.createElement("option");
      opt2.value = lang.code;
      opt2.textContent = `${lang.nativeName} (${lang.code})`;
      targetSelect.appendChild(opt2);
    }

    const startLang = info.detectedLang || "en";
    uiSelect.value = startLang;
    targetSelect.value = startLang;
    const found = info.locales.index.languages.find((l) => l.code === startLang);
    const startKbd = found && (found.defaultKeyboard || found.keyboard);
    if (startKbd) $("cfg-keyboard").value = startKbd;

    renderLocalStatusBanner(info.localStatus);
    applyLanguage(startLang);
    // Asynchronously fetch Ed25519-signed imager-manifest.json from GitHub Latest
    // so installed Imager binaries dynamically track newer OSCAR & Ubuntu LTS releases.
    refreshReleaseCatalog();
  } catch (err) {
    $("host-badge").textContent = t("imager.previewOffline", "Preview / Offline");
    console.error("Bootstrap error:", err);
  }
}

main();
