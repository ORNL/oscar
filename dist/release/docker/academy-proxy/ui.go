package main

import (
	"bytes"
	"encoding/json"
	"html/template"
	"net/http"
	"strings"
)

type localeStrings struct {
	LangCode             string
	Badge                string
	LoginTitle           string
	LoginHeading         string
	LoginSubtitle        string
	TraineeIDLabel       string
	TraineeIDHint        string
	AccessCodeLabel      string
	SignInButton         string
	InvalidTraineeID     string
	InvalidAccessCode    string
	RateLimited          string
	StartingTitle        string
	StartingHeading      string
	StartingSubtitle     string
	PhaseQueued          string
	PhaseNetwork         string
	PhasePostgres        string
	PhaseOscar           string
	PhaseReady           string
	PhaseGeneric         string
	CapacityHeading      string
	CapacityDetail       string
	MaintenanceHeading   string
	MaintenanceDetail    string
	ErrorHeading         string
	RetryButton          string
	EndedTitle           string
	EndedHeading         string
	EndedBody            string
	StartFreshButton     string
	IsolationFooter      string
	ActiveSlotsLabel     string
}

var academyLocales = map[string]localeStrings{
	"en": {
		LangCode:          "en",
		Badge:             "OSCAR ACADEMY — ISOLATED PRACTICE SANDBOX",
		LoginTitle:        "OSCAR Academy Sign In",
		LoginHeading:      "Launch Your Personal Practice Sandbox",
		LoginSubtitle:     "Enter your Trainee ID and Class Access Code to start a dedicated, disposable OSCAR training environment.",
		TraineeIDLabel:    "Trainee ID",
		TraineeIDHint:     "2–32 characters: letters, numbers, dots, underscores, or hyphens.",
		AccessCodeLabel:   "Class Access Code",
		SignInButton:      "Start Personal Sandbox",
		InvalidTraineeID:  "Trainee ID must be 2–32 characters (letters, numbers, ., _, -).",
		InvalidAccessCode: "Invalid class access code. Check with your instructor and try again.",
		RateLimited:       "Too many sign-in attempts. Wait one minute before trying again.",
		StartingTitle:     "Starting Your OSCAR Sandbox",
		StartingHeading:   "Preparing your isolated OSCAR sandbox",
		StartingSubtitle:  "Your private database, loopback detectors, and camera emulator are booting. This page opens automatically when ready.",
		PhaseQueued:       "Reserving an isolated session slot…",
		PhaseNetwork:      "Creating private zero-egress network…",
		PhasePostgres:     "Starting private PostgreSQL 19 instance…",
		PhaseOscar:        "Starting OSCAR sandbox and loopback micro-emulator…",
		PhaseReady:        "Ready — opening your OSCAR workspace…",
		PhaseGeneric:      "Starting isolated practice containers…",
		CapacityHeading:    "Academy capacity reached",
		CapacityDetail:     "All training sandbox slots are currently in use. Wait for an active session to finish or contact your instructor.",
		MaintenanceHeading: "OSCAR Academy is paused for maintenance",
		MaintenanceDetail:  "New training sandbox sessions are temporarily paused while scheduled system validation or maintenance runs. Check back shortly.",
		ErrorHeading:       "Unable to start sandbox session",
		RetryButton:       "Try Again",
		EndedTitle:        "OSCAR Academy Session Ended",
		EndedHeading:      "Session ended and practice data wiped",
		EndedBody:         "Your private OSCAR containers, database, and simulated practice records have been permanently deleted.",
		StartFreshButton:  "Start Fresh Session",
		IsolationFooter:   "Practice data never touches live operational portals and is permanently wiped when your session ends.",
		ActiveSlotsLabel:  "Active sessions",
	},
	"es": {
		LangCode:          "es",
		Badge:             "OSCAR ACADEMY — ENTORNO DE PRÁCTICA AISLADO",
		LoginTitle:        "Acceso a OSCAR Academy",
		LoginHeading:      "Inicie su entorno personal de práctica",
		LoginSubtitle:     "Ingrese su ID de participante y el código de acceso del curso para abrir una instancia dedicada y desechable de OSCAR.",
		TraineeIDLabel:    "ID de participante",
		TraineeIDHint:     "De 2 a 32 caracteres: letras, números, puntos, guiones bajos o guiones.",
		AccessCodeLabel:   "Código de acceso del curso",
		SignInButton:      "Iniciar entorno personal",
		InvalidTraineeID:  "El ID de participante debe tener entre 2 y 32 caracteres (letras, números, ., _, -).",
		InvalidAccessCode: "Código de acceso no válido. Consulte con su instructor e inténtelo de nuevo.",
		RateLimited:       "Demasiados intentos de inicio de sesión. Espere un minuto antes de volver a intentarlo.",
		StartingTitle:     "Iniciando su entorno OSCAR",
		StartingHeading:   "Preparando su entorno aislado de OSCAR",
		StartingSubtitle:  "Su base de datos privada, detectores locales y emulador de cámara se están iniciando. Esta página abrirá automáticamente al estar lista.",
		PhaseQueued:       "Reservando un espacio de sesión aislado…",
		PhaseNetwork:      "Creando red privada sin salida externa…",
		PhasePostgres:     "Iniciando instancia privada de PostgreSQL 19…",
		PhaseOscar:        "Iniciando entorno OSCAR y microemulador local…",
		PhaseReady:        "Listo — abriendo su espacio de trabajo OSCAR…",
		PhaseGeneric:      "Iniciando contenedores de práctica aislados…",
		CapacityHeading:    "Capacidad máxima de Academy alcanzada",
		CapacityDetail:     "Todos los espacios de práctica están en uso actualmente. Espere a que finalice una sesión activa o contacte a su instructor.",
		MaintenanceHeading: "OSCAR Academy está en pausa por mantenimiento",
		MaintenanceDetail:  "Las nuevas sesiones de práctica están pausadas temporalmente mientras se ejecuta la validación programada del sistema. Vuelva a intentarlo en breve.",
		ErrorHeading:       "No se pudo iniciar la sesión de práctica",
		RetryButton:       "Reintentar",
		EndedTitle:        "Sesión de OSCAR Academy finalizada",
		EndedHeading:      "Sesión finalizada y datos de práctica eliminados",
		EndedBody:         "Sus contenedores privados de OSCAR, la base de datos y los registros simulados han sido eliminados permanentemente.",
		StartFreshButton:  "Iniciar nueva sesión",
		IsolationFooter:   "Los datos de práctica nunca afectan los portales operativos reales y se borran al finalizar la sesión.",
		ActiveSlotsLabel:  "Sesiones activas",
	},
	"fr": {
		LangCode:          "fr",
		Badge:             "OSCAR ACADEMY — BAC À SABLE ISOLÉ",
		LoginTitle:        "Connexion à OSCAR Academy",
		LoginHeading:      "Lancez votre bac à sable personnel",
		LoginSubtitle:     "Saisissez votre identifiant stagiaire et le code d'accès du cours pour démarrer un environnement OSCAR dédié et jetable.",
		TraineeIDLabel:    "Identifiant stagiaire",
		TraineeIDHint:     "2 à 32 caractères : lettres, chiffres, points, tirets bas ou tirets.",
		AccessCodeLabel:   "Code d'accès du cours",
		SignInButton:      "Démarrer mon bac à sable",
		InvalidTraineeID:  "L'identifiant doit contenir 2 à 32 caractères (lettres, chiffres, ., _, -).",
		InvalidAccessCode: "Code d'accès invalide. Vérifiez auprès de votre formateur et réessayez.",
		RateLimited:       "Trop de tentatives de connexion. Patientez une minute avant de réessayer.",
		StartingTitle:     "Démarrage de votre bac à sable OSCAR",
		StartingHeading:   "Préparation de votre bac à sable OSCAR isolé",
		StartingSubtitle:  "Votre base privée, vos détecteurs locaux et l'émulateur caméra démarrent. Cette page s'ouvrira automatiquement dès qu'elle sera prête.",
		PhaseQueued:       "Réservation d'un emplacement de session isolé…",
		PhaseNetwork:      "Création du réseau privé sans sortie externe…",
		PhasePostgres:     "Démarrage de l'instance privée PostgreSQL 19…",
		PhaseOscar:        "Démarrage du bac à sable OSCAR et du micro-émulateur…",
		PhaseReady:        "Prêt — ouverture de votre espace OSCAR…",
		PhaseGeneric:      "Démarrage des conteneurs de pratique isolés…",
		CapacityHeading:    "Capacité maximale d'Academy atteinte",
		CapacityDetail:     "Tous les emplacements de formation sont actuellement utilisés. Attendez qu'une session se termine ou contactez votre formateur.",
		MaintenanceHeading: "OSCAR Academy est en pause pour maintenance",
		MaintenanceDetail:  "Les nouvelles sessions de bac à sable sont temporairement suspendues pendant la validation programmée du système. Réessayez sous peu.",
		ErrorHeading:       "Impossible de démarrer la session",
		RetryButton:       "Réessayer",
		EndedTitle:        "Session OSCAR Academy terminée",
		EndedHeading:      "Session terminée et données de pratique effacées",
		EndedBody:         "Vos conteneurs OSCAR privés, la base de données et les enregistrements simulés ont été supprimés définitivement.",
		StartFreshButton:  "Démarrer une nouvelle session",
		IsolationFooter:   "Les données de pratique ne touchent jamais les portails opérationnels et sont effacées en fin de session.",
		ActiveSlotsLabel:  "Sessions actives",
	},
	"el": {
		LangCode:          "el",
		Badge:             "OSCAR ACADEMY — ΑΠΟΜΟΝΩΜΕΝΟ ΠΕΡΙΒΑΛΛΟΝ ΕΞΑΣΚΗΣΗΣ",
		LoginTitle:        "Είσοδος στο OSCAR Academy",
		LoginHeading:      "Εκκίνηση προσωπικού περιβάλλοντος εξάσκησης",
		LoginSubtitle:     "Εισαγάγετε το αναγνωριστικό εκπαιδευόμενου και τον κωδικό πρόσβασης τάξης για να ξεκινήσετε ένα ιδιωτικό, προσωρινό περιβάλλον OSCAR.",
		TraineeIDLabel:    "Αναγνωριστικό εκπαιδευόμενου",
		TraineeIDHint:     "2–32 χαρακτήρες: γράμματα, αριθμοί, τελείες, κάτω παύλες ή παύλες.",
		AccessCodeLabel:   "Κωδικός πρόσβασης τάξης",
		SignInButton:      "Εκκίνηση προσωπικού περιβάλλοντος",
		InvalidTraineeID:  "Το αναγνωριστικό πρέπει να έχει 2–32 χαρακτήρες (γράμματα, αριθμοί, ., _, -).",
		InvalidAccessCode: "Μη έγκυρος κωδικός πρόσβασης τάξης. Ελέγξτε με τον εκπαιδευτή σας και δοκιμάστε ξανά.",
		RateLimited:       "Πάρα πολλές προσπάθειες σύνδεσης. Περιμένετε ένα λεπτό πριν δοκιμάσετε ξανά.",
		StartingTitle:     "Εκκίνηση περιβάλλοντος OSCAR",
		StartingHeading:   "Προετοιμασία του απομονωμένου περιβάλλοντος OSCAR",
		StartingSubtitle:  "Η ιδιωτική βάση δεδομένων, οι τοπικοί ανιχνευτές και ο προσομοιωτής κάμερας εκκινούνται. Η σελίδα θα ανοίξει αυτόματα μόλις είναι έτοιμη.",
		PhaseQueued:       "Κράτηση απομονωμένης θέσης συνεδρίας…",
		PhaseNetwork:      "Δημιουργία ιδιωτικού δικτύου χωρίς εξωτερική έξοδο…",
		PhasePostgres:     "Εκκίνηση ιδιωτικής βάσης PostgreSQL 19…",
		PhaseOscar:        "Εκκίνηση περιβάλλοντος OSCAR και τοπικού προσομοιωτή…",
		PhaseReady:        "Έτοιμο — άνοιγμα του χώρου εργασίας OSCAR…",
		PhaseGeneric:      "Εκκίνηση απομονωμένων κοντέινερ εξάσκησης…",
		CapacityHeading:    "Εξαντλήθηκε η χωρητικότητα του Academy",
		CapacityDetail:     "Όλες οι θέσεις εξάσκησης χρησιμοποιούνται αυτή τη στιγμή. Περιμένετε να ολοκληρωθεί μια συνεδρία ή επικοινωνήστε με τον εκπαιδευτή σας.",
		MaintenanceHeading: "Το OSCAR Academy βρίσκεται σε παύση συντήρησης",
		MaintenanceDetail:  "Οι νέες συνεδρίες εξάσκησης έχουν ανασταλεί προσωρινά κατά τη διάρκεια προγραμματισμένου ελέγχου συστήματος. Δοκιμάστε ξανά σε λίγο.",
		ErrorHeading:       "Αδυναμία εκκίνησης συνεδρίας εξάσκησης",
		RetryButton:       "Δοκιμάστε ξανά",
		EndedTitle:        "Λήξη συνεδρίας OSCAR Academy",
		EndedHeading:      "Η συνεδρία έληξε και τα δεδομένα εξάσκησης διαγράφηκαν",
		EndedBody:         "Τα ιδιωτικά κοντέινερ OSCAR, η βάση δεδομένων και οι προσομοιωμένες εγγραφές διαγράφηκαν οριστικά.",
		StartFreshButton:  "Έναρξη νέας συνεδρίας",
		IsolationFooter:   "Τα δεδομένα εξάσκησης δεν επηρεάζουν ποτέ τις επιχειρησιακές πύλες και διαγράφονται οριστικά με τη λήξη της συνεδρίας.",
		ActiveSlotsLabel:  "Ενεργές συνεδρίες",
	},
}

func detectLocale(r *http.Request) localeStrings {
	if q := strings.ToLower(strings.TrimSpace(r.URL.Query().Get("lang"))); q != "" {
		if loc, ok := academyLocales[q]; ok {
			return loc
		}
	}
	if c, err := r.Cookie("OSCAR_ACADEMY_LANG"); err == nil {
		if loc, ok := academyLocales[strings.ToLower(strings.TrimSpace(c.Value))]; ok {
			return loc
		}
	}
	accept := strings.ToLower(r.Header.Get("Accept-Language"))
	for _, part := range strings.Split(accept, ",") {
		tag := strings.TrimSpace(strings.Split(part, ";")[0])
		if len(tag) >= 2 {
			if loc, ok := academyLocales[tag[:2]]; ok {
				return loc
			}
		}
	}
	return academyLocales["en"]
}

const commonCSS = `
:root { color-scheme: light; font-family: system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; }
* { box-sizing: border-box; }
body { margin: 0; min-height: 100vh; display: grid; place-items: center; background: #f1f5f9; color: #0f172a; padding: 20px; }
main { width: 100%; max-width: 540px; background: #ffffff; border: 1px solid #cbd5e1; border-top: 4px solid #d97706; border-radius: 12px; padding: 28px; box-shadow: 0 12px 30px rgba(15, 23, 42, 0.08); }
.top-row { display: flex; justify-content: space-between; align-items: center; gap: 10px; flex-wrap: wrap; margin-bottom: 14px; }
.badge { display: inline-block; background: #fef3c7; color: #92400e; font-weight: 700; font-size: 0.72rem; letter-spacing: 0.03em; padding: 4px 10px; border-radius: 999px; }
.langs { display: flex; gap: 6px; }
.langs a { text-decoration: none; font-size: 0.78rem; font-weight: 600; color: #475569; padding: 3px 7px; border-radius: 6px; border: 1px solid #e2e8f0; }
.langs a.active { background: #0f172a; color: #ffffff; border-color: #0f172a; }
h1 { margin: 0 0 10px; font-size: 1.38rem; line-height: 1.25; }
p { margin: 0 0 14px; line-height: 1.5; color: #334155; font-size: 0.94rem; }
label { display: block; font-weight: 600; font-size: 0.88rem; margin: 14px 0 6px; color: #1e293b; }
input { width: 100%; padding: 10px 12px; border: 1px solid #cbd5e1; border-radius: 8px; font-size: 0.95rem; }
input:focus { outline: 2px solid #d97706; border-color: #d97706; }
.hint { font-size: 0.8rem; color: #64748b; margin-top: 4px; }
.alert { background: #fef2f2; color: #991b1b; border: 1px solid #fecaca; border-radius: 8px; padding: 10px 12px; font-size: 0.88rem; margin: 12px 0; }
.btn { display: inline-block; text-decoration: none; border: none; border-radius: 8px; padding: 11px 18px; font-weight: 700; font-size: 0.94rem; cursor: pointer; background: #d97706; color: #ffffff; margin-top: 16px; }
.btn:hover { background: #b45309; }
.btn-full { width: 100%; }
.progress-track { width: 100%; height: 10px; background: #e2e8f0; border-radius: 999px; overflow: hidden; margin: 18px 0 12px; }
.progress-fill { height: 100%; width: 20%; background: linear-gradient(90deg, #d97706, #f59e0b); border-radius: 999px; transition: width 0.35s ease; }
.phase { font-weight: 600; color: #0f172a; font-size: 0.94rem; margin-bottom: 10px; }
.meta { font-size: 0.82rem; color: #64748b; margin-top: 16px; padding-top: 12px; border-top: 1px solid #e2e8f0; }
.hidden { display: none; }
`

var loginTmpl = template.Must(template.New("login").Parse(`<!doctype html>
<html lang="{{.Loc.LangCode}}">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>{{.Loc.LoginTitle}}</title>
  <style>` + commonCSS + `</style>
</head>
<body>
  <main>
    <div class="top-row">
      <span class="badge">{{.Loc.Badge}}</span>
      <nav class="langs" aria-label="Language">
        <a href="/_academy/login?lang=en" class="{{if eq .Loc.LangCode "en"}}active{{end}}">EN</a>
        <a href="/_academy/login?lang=es" class="{{if eq .Loc.LangCode "es"}}active{{end}}">ES</a>
        <a href="/_academy/login?lang=fr" class="{{if eq .Loc.LangCode "fr"}}active{{end}}">FR</a>
        <a href="/_academy/login?lang=el" class="{{if eq .Loc.LangCode "el"}}active{{end}}">EL</a>
      </nav>
    </div>
    <h1>{{.Loc.LoginHeading}}</h1>
    <p>{{.Loc.LoginSubtitle}}</p>
    {{if .ErrorMessage}}<div class="alert" role="alert">{{.ErrorMessage}}</div>{{end}}
    <form method="post" action="/_academy/login?lang={{.Loc.LangCode}}" autocomplete="off">
      <label for="trainee_id">{{.Loc.TraineeIDLabel}}</label>
      <input id="trainee_id" name="trainee_id" type="text" required minlength="2" maxlength="32" pattern="[A-Za-z0-9._\-]{2,32}" value="{{.TraineeID}}" autofocus>
      <div class="hint">{{.Loc.TraineeIDHint}}</div>
      <label for="access_code">{{.Loc.AccessCodeLabel}}</label>
      <input id="access_code" name="access_code" type="password" required minlength="12" maxlength="128">
      <button class="btn btn-full" type="submit">{{.Loc.SignInButton}}</button>
    </form>
    <div class="meta">{{.Loc.IsolationFooter}}</div>
  </main>
</body>
</html>
`))

var startingTmpl = template.Must(template.New("starting").Parse(`<!doctype html>
<html lang="{{.Loc.LangCode}}">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>{{.Loc.StartingTitle}}</title>
  <style>` + commonCSS + `</style>
</head>
<body>
  <main>
    <div class="top-row">
      <span class="badge">{{.Loc.Badge}}</span>
      <nav class="langs" aria-label="Language">
        <a href="/_academy/starting?lang=en" class="{{if eq .Loc.LangCode "en"}}active{{end}}">EN</a>
        <a href="/_academy/starting?lang=es" class="{{if eq .Loc.LangCode "es"}}active{{end}}">ES</a>
        <a href="/_academy/starting?lang=fr" class="{{if eq .Loc.LangCode "fr"}}active{{end}}">FR</a>
        <a href="/_academy/starting?lang=el" class="{{if eq .Loc.LangCode "el"}}active{{end}}">EL</a>
      </nav>
    </div>
    <h1 id="heading">{{.Loc.StartingHeading}}</h1>
    <p id="subtitle">{{.Loc.StartingSubtitle}}</p>
    <div class="progress-track" role="progressbar" aria-valuemin="0" aria-valuemax="100" aria-valuenow="20">
      <div id="bar" class="progress-fill"></div>
    </div>
    <div id="phase-text" class="phase">{{.InitialPhaseLabel}}</div>
    <div id="slots-text" class="hint">{{if gt .MaxSessions 0}}{{.Loc.ActiveSlotsLabel}}: {{.ActiveSessions}} / {{.MaxSessions}}{{end}}</div>
    <div id="error-box" class="alert hidden" role="alert"></div>
    <button id="retry-btn" type="button" class="btn hidden" onclick="window.location.reload()">{{.Loc.RetryButton}}</button>
    <div class="meta">{{.Loc.IsolationFooter}}</div>
  </main>
  <script>
  (function() {
    var labels = {{.PhaseLabelsJSON}};
    var capHeading = {{.CapHeadingJSON}};
    var capDetail = {{.CapDetailJSON}};
    var errHeading = {{.ErrHeadingJSON}};
    var slotsLabel = {{.SlotsLabelJSON}};
    var pctByPhase = { queued: 15, creating_network: 30, starting_postgres: 55, starting_oscar: 80, ready: 100 };
    function setProgress(pct) {
      var bar = document.getElementById('bar');
      if (bar) bar.style.width = pct + '%';
    }
    function poll() {
      fetch('/_academy/api/status?ensure=1', { credentials: 'same-origin', cache: 'no-store' })
        .then(function(r) { return r.json(); })
        .then(function(data) {
          if (data.maxSessions > 0) {
            var sl = document.getElementById('slots-text');
            if (sl) sl.textContent = slotsLabel + ': ' + (data.activeSessions || 0) + ' / ' + data.maxSessions;
          }
          if (data.status === 'ready') {
            setProgress(100);
            var ph = document.getElementById('phase-text');
            if (ph) ph.textContent = labels.ready || labels.generic;
            window.location.replace('/');
            return;
          }
          if (data.status === 'capacity_full') {
            setProgress(100);
            document.getElementById('heading').textContent = capHeading;
            document.getElementById('subtitle').textContent = capDetail;
            document.getElementById('phase-text').textContent = '';
            document.getElementById('retry-btn').classList.remove('hidden');
            setTimeout(poll, 5000);
            return;
          }
          if (data.status === 'error') {
            document.getElementById('heading').textContent = errHeading;
            var eb = document.getElementById('error-box');
            eb.textContent = data.error || errHeading;
            eb.classList.remove('hidden');
            document.getElementById('retry-btn').classList.remove('hidden');
            return;
          }
          var p = data.phase || 'starting_oscar';
          setProgress(pctByPhase[p] || 45);
          var ph2 = document.getElementById('phase-text');
          if (ph2) ph2.textContent = labels[p] || labels.generic;
          setTimeout(poll, 1500);
        })
        .catch(function() {
          setTimeout(poll, 2000);
        });
    }
    setTimeout(poll, 1500);
  })();
  </script>
</body>
</html>
`))

var endedTmpl = template.Must(template.New("ended").Parse(`<!doctype html>
<html lang="{{.Loc.LangCode}}">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>{{.Loc.EndedTitle}}</title>
  <style>` + commonCSS + `</style>
</head>
<body>
  <main>
    <div class="top-row">
      <span class="badge">{{.Loc.Badge}}</span>
      <nav class="langs" aria-label="Language">
        <a href="/_academy/ended?lang=en" class="{{if eq .Loc.LangCode "en"}}active{{end}}">EN</a>
        <a href="/_academy/ended?lang=es" class="{{if eq .Loc.LangCode "es"}}active{{end}}">ES</a>
        <a href="/_academy/ended?lang=fr" class="{{if eq .Loc.LangCode "fr"}}active{{end}}">FR</a>
        <a href="/_academy/ended?lang=el" class="{{if eq .Loc.LangCode "el"}}active{{end}}">EL</a>
      </nav>
    </div>
    <h1>{{.Loc.EndedHeading}}</h1>
    <p>{{.Loc.EndedBody}}</p>
    <a class="btn" href="{{.RestartURL}}">{{.Loc.StartFreshButton}}</a>
    <div class="meta">{{.Loc.IsolationFooter}}</div>
  </main>
</body>
</html>
`))

var capacityTmpl = template.Must(template.New("capacity").Parse(`<!doctype html>
<html lang="{{.Loc.LangCode}}">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>{{.Loc.CapacityHeading}}</title>
  <style>` + commonCSS + `</style>
</head>
<body>
  <main>
    <div class="top-row">
      <span class="badge">{{.Loc.Badge}}</span>
    </div>
    <h1>{{.Loc.CapacityHeading}}</h1>
    <p>{{.Loc.CapacityDetail}}</p>
    {{if gt .MaxSessions 0}}<p class="hint">{{.Loc.ActiveSlotsLabel}}: {{.ActiveSessions}} / {{.MaxSessions}}</p>{{end}}
    <button type="button" class="btn" onclick="window.location.reload()">{{.Loc.RetryButton}}</button>
    <div class="meta">{{.Loc.IsolationFooter}}</div>
  </main>
</body>
</html>
`))

var maintenanceTmpl = template.Must(template.New("maintenance").Parse(`<!doctype html>
<html lang="{{.Loc.LangCode}}">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>{{.Loc.MaintenanceHeading}}</title>
  <style>` + commonCSS + `</style>
</head>
<body>
  <main>
    <div class="top-row">
      <span class="badge">{{.Loc.Badge}}</span>
    </div>
    <h1>{{.Loc.MaintenanceHeading}}</h1>
    <p>{{.Loc.MaintenanceDetail}}</p>
    {{if .Reason}}<p class="hint">{{.Reason}}</p>{{end}}
    <button type="button" class="btn" onclick="window.location.reload()">{{.Loc.RetryButton}}</button>
    <div class="meta">{{.Loc.IsolationFooter}}</div>
  </main>
</body>
</html>
`))

func renderHTML(w http.ResponseWriter, statusCode int, tmpl *template.Template, data any) {
	var buf bytes.Buffer
	if err := tmpl.Execute(&buf, data); err != nil {
		http.Error(w, "render error", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Referrer-Policy", "no-referrer")
	w.Header().Set("X-Frame-Options", "DENY")
	w.Header().Set("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'self'; form-action 'self'")
	w.WriteHeader(statusCode)
	_, _ = w.Write(buf.Bytes())
}

func phaseLabelFor(loc localeStrings, phase string) string {
	switch phase {
	case "queued":
		return loc.PhaseQueued
	case "creating_network":
		return loc.PhaseNetwork
	case "starting_postgres":
		return loc.PhasePostgres
	case "starting_oscar":
		return loc.PhaseOscar
	case "ready":
		return loc.PhaseReady
	default:
		return loc.PhaseGeneric
	}
}

func mustJSONJS(v any) template.JS {
	b, err := json.Marshal(v)
	if err != nil {
		return template.JS(`""`)
	}
	return template.JS(b)
}
