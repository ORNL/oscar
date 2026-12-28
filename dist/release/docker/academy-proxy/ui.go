package main

import (
	"bytes"
	"encoding/json"
	"html/template"
	"net/http"
	"strings"
)

type localeStrings struct {
	LangCode               string
	Dir                    string
	Badge                  string
	LoginTitle             string
	LoginHeading           string
	LoginSubtitle          string
	TraineeIDLabel         string
	TraineeIDHint          string
	AccessCodeLabel        string
	SignInButton           string
	InvalidTraineeID       string
	InvalidAccessCode      string
	RateLimited            string
	StartingTitle          string
	StartingHeading        string
	StartingSubtitle       string
	PhaseQueued            string
	PhaseNetwork           string
	PhasePostgres          string
	PhaseOscar             string
	PhaseReady             string
	PhaseGeneric           string
	CapacityHeading        string
	CapacityDetail         string
	MaintenanceHeading     string
	MaintenanceDetail      string
	ErrorHeading           string
	AgentUnavailableDetail string
	ProvisionErrorDetail   string
	RetryButton            string
	EndedTitle             string
	EndedHeading           string
	EndedBody              string
	StartFreshButton       string
	IsolationFooter           string
	ActiveSlotsLabel          string
	QueuePositionPrefix       string
	QueueWaitingSuffix        string
	QueueAutoLaunchHint       string
	CapacityReasonMemory      string
	CapacityReasonDisk        string
	CapacityReasonCpu         string
	CapacityReasonMaxSessions string
}

type localeNavOption struct {
	Code  string
	Label string
	Title string
}

var academyLocaleNav = []localeNavOption{
	{Code: "en", Label: "EN", Title: "English"},
	{Code: "es", Label: "ES", Title: "Español"},
	{Code: "fr", Label: "FR", Title: "Français"},
	{Code: "el", Label: "EL", Title: "Ελληνικά"},
	{Code: "zh", Label: "中文", Title: "中文 (Simplified Chinese)"},
	{Code: "hi", Label: "हिन्दी", Title: "हिन्दी (Hindi)"},
	{Code: "ar", Label: "العربية", Title: "العربية (Arabic)"},
	{Code: "bn", Label: "বাংলা", Title: "বাংলা (Bengali)"},
	{Code: "pt", Label: "PT", Title: "Português"},
	{Code: "ru", Label: "RU", Title: "Русский"},
	{Code: "ur", Label: "اردو", Title: "اردو (Urdu)"},
}

var academyLocales = map[string]localeStrings{
	"en": {
		LangCode:               "en",
		Dir:                    "ltr",
		Badge:                  "OSCAR ACADEMY — ISOLATED PRACTICE SANDBOX",
		LoginTitle:             "OSCAR Academy Sign In",
		LoginHeading:           "Launch Your Personal Practice Sandbox",
		LoginSubtitle:          "Enter your Trainee ID and Class Access Code to start a dedicated, disposable OSCAR training environment.",
		TraineeIDLabel:         "Trainee ID",
		TraineeIDHint:          "2–32 characters: letters, numbers, dots, underscores, or hyphens.",
		AccessCodeLabel:        "Class Access Code",
		SignInButton:           "Start Personal Sandbox",
		InvalidTraineeID:       "Trainee ID must be 2–32 characters (letters, numbers, ., _, -).",
		InvalidAccessCode:      "Invalid class access code. Check with your instructor and try again.",
		RateLimited:            "Too many sign-in attempts. Wait one minute before trying again.",
		StartingTitle:          "Starting Your OSCAR Sandbox",
		StartingHeading:        "Preparing your isolated OSCAR sandbox",
		StartingSubtitle:       "Your private database, loopback detectors, and camera emulator are booting. This page opens automatically when ready.",
		PhaseQueued:            "Reserving an isolated session slot…",
		PhaseNetwork:           "Creating private zero-egress network…",
		PhasePostgres:          "Starting private PostgreSQL 19 instance…",
		PhaseOscar:             "Starting OSCAR sandbox and loopback micro-emulator…",
		PhaseReady:             "Ready — opening your OSCAR workspace…",
		PhaseGeneric:           "Starting isolated practice containers…",
		CapacityHeading:        "Academy capacity reached",
		CapacityDetail:         "All training sandbox slots are currently in use. Wait for an active session to finish or contact your instructor.",
		MaintenanceHeading:     "OSCAR Academy is paused for maintenance",
		MaintenanceDetail:      "New training sandbox sessions are temporarily paused while scheduled system validation or maintenance runs. Check back shortly.",
		ErrorHeading:           "Unable to start sandbox session",
		AgentUnavailableDetail: "The OSCAR Academy host agent is temporarily unavailable. Wait a few seconds and try again.",
		ProvisionErrorDetail:   "Unable to provision an isolated OSCAR Academy session right now. Try again shortly or contact your instructor.",
		RetryButton:            "Try Again",
		EndedTitle:             "OSCAR Academy Session Ended",
		EndedHeading:           "Session ended and practice data wiped",
		EndedBody:              "Your private OSCAR containers, database, and simulated practice records have been permanently deleted.",
		StartFreshButton:       "Start Fresh Session",
		IsolationFooter:           "Practice data never touches live operational portals and is permanently wiped when your session ends.",
		ActiveSlotsLabel:          "Seats in use",
		QueuePositionPrefix:       "Your position in line: #",
		QueueWaitingSuffix:        "waiting",
		QueueAutoLaunchHint:       "This page checks every 5 seconds and opens your personal sandbox automatically as soon as a seat opens.",
		CapacityReasonMemory:      "All active host memory seats are currently occupied.",
		CapacityReasonDisk:        "All active host storage seats are currently occupied.",
		CapacityReasonCpu:         "All active host CPU seats are currently occupied.",
		CapacityReasonMaxSessions: "All configured classroom seats are currently in use.",
	},
	"es": {
		LangCode:               "es",
		Dir:                    "ltr",
		Badge:                  "OSCAR ACADEMY — ENTORNO DE PRÁCTICA AISLADO",
		LoginTitle:             "Acceso a OSCAR Academy",
		LoginHeading:           "Inicie su entorno personal de práctica",
		LoginSubtitle:          "Ingrese su ID de participante y el código de acceso del curso para abrir una instancia dedicada y desechable de OSCAR.",
		TraineeIDLabel:         "ID de participante",
		TraineeIDHint:          "De 2 a 32 caracteres: letras, números, puntos, guiones bajos o guiones.",
		AccessCodeLabel:        "Código de acceso del curso",
		SignInButton:           "Iniciar entorno personal",
		InvalidTraineeID:       "El ID de participante debe tener entre 2 y 32 caracteres (letras, números, ., _, -).",
		InvalidAccessCode:      "Código de acceso no válido. Consulte con su instructor e inténtelo de nuevo.",
		RateLimited:            "Demasiados intentos de inicio de sesión. Espere un minuto antes de volver a intentarlo.",
		StartingTitle:          "Iniciando su entorno OSCAR",
		StartingHeading:        "Preparando su entorno aislado de OSCAR",
		StartingSubtitle:       "Su base de datos privada, detectores locales y emulador de cámara se están iniciando. Esta página abrirá automáticamente al estar lista.",
		PhaseQueued:            "Reservando un espacio de sesión aislado…",
		PhaseNetwork:           "Creando red privada sin salida externa…",
		PhasePostgres:          "Iniciando instancia privada de PostgreSQL 19…",
		PhaseOscar:             "Iniciando entorno OSCAR y microemulador local…",
		PhaseReady:             "Listo — abriendo su espacio de trabajo OSCAR…",
		PhaseGeneric:           "Iniciando contenedores de práctica aislados…",
		CapacityHeading:        "Capacidad máxima de Academy alcanzada",
		CapacityDetail:         "Todos los espacios de práctica están en uso actualmente. Espere a que finalice una sesión activa o contacte a su instructor.",
		MaintenanceHeading:     "OSCAR Academy está en pausa por mantenimiento",
		MaintenanceDetail:      "Las nuevas sesiones de práctica están pausadas temporalmente mientras se ejecuta la validación programada del sistema. Vuelva a intentarlo en breve.",
		ErrorHeading:           "No se pudo iniciar la sesión de práctica",
		AgentUnavailableDetail: "El agente del host de OSCAR Academy no está disponible temporalmente. Espere unos segundos e inténtelo de nuevo.",
		ProvisionErrorDetail:   "No se pudo aprovisionar una sesión aislada de OSCAR Academy en este momento. Inténtelo de nuevo en breve o contacte a su instructor.",
		RetryButton:            "Reintentar",
		EndedTitle:             "Sesión de OSCAR Academy finalizada",
		EndedHeading:           "Sesión finalizada y datos de práctica eliminados",
		EndedBody:              "Sus contenedores privados de OSCAR, la base de datos y los registros simulados han sido eliminados permanentemente.",
		StartFreshButton:       "Iniciar nueva sesión",
		IsolationFooter:           "Los datos de práctica nunca afectan los portales operativos reales y se borran al finalizar la sesión.",
		ActiveSlotsLabel:          "Plazas en uso",
		QueuePositionPrefix:       "Su posición en la fila: #",
		QueueWaitingSuffix:        "en espera",
		QueueAutoLaunchHint:       "Esta página comprueba cada 5 segundos y abre automáticamente su entorno personal en cuanto se libera una plaza.",
		CapacityReasonMemory:      "Todas las plazas de memoria activas del host están ocupadas actualmente.",
		CapacityReasonDisk:        "Todas las plazas de almacenamiento activas del host están ocupadas actualmente.",
		CapacityReasonCpu:         "Todas las plazas de CPU activas del host están ocupadas actualmente.",
		CapacityReasonMaxSessions: "Todas las plazas de clase configuradas están actualmente en uso.",
	},
	"fr": {
		LangCode:               "fr",
		Dir:                    "ltr",
		Badge:                  "OSCAR ACADEMY — BAC À SABLE ISOLÉ",
		LoginTitle:             "Connexion à OSCAR Academy",
		LoginHeading:           "Lancez votre bac à sable personnel",
		LoginSubtitle:          "Saisissez votre identifiant stagiaire et le code d'accès du cours pour démarrer un environnement OSCAR dédié et jetable.",
		TraineeIDLabel:         "Identifiant stagiaire",
		TraineeIDHint:          "2 à 32 caractères : lettres, chiffres, points, tirets bas ou tirets.",
		AccessCodeLabel:        "Code d'accès du cours",
		SignInButton:           "Démarrer mon bac à sable",
		InvalidTraineeID:       "L'identifiant doit contenir 2 à 32 caractères (lettres, chiffres, ., _, -).",
		InvalidAccessCode:      "Code d'accès invalide. Vérifiez auprès de votre formateur et réessayez.",
		RateLimited:            "Trop de tentatives de connexion. Patientez une minute avant de réessayer.",
		StartingTitle:          "Démarrage de votre bac à sable OSCAR",
		StartingHeading:        "Préparation de votre bac à sable OSCAR isolé",
		StartingSubtitle:       "Votre base privée, vos détecteurs locaux et l'émulateur caméra démarrent. Cette page s'ouvrira automatiquement dès qu'elle sera prête.",
		PhaseQueued:            "Réservation d'un emplacement de session isolé…",
		PhaseNetwork:           "Création du réseau privé sans sortie externe…",
		PhasePostgres:          "Démarrage de l'instance privée PostgreSQL 19…",
		PhaseOscar:             "Démarrage du bac à sable OSCAR et du micro-émulateur…",
		PhaseReady:             "Prêt — ouverture de votre espace OSCAR…",
		PhaseGeneric:           "Démarrage des conteneurs de pratique isolés…",
		CapacityHeading:        "Capacité maximale d'Academy atteinte",
		CapacityDetail:         "Tous les emplacements de formation sont actuellement utilisés. Attendez qu'une session se termine ou contactez votre formateur.",
		MaintenanceHeading:     "OSCAR Academy est en pause pour maintenance",
		MaintenanceDetail:      "Les nouvelles sessions de bac à sable sont temporairement suspendues pendant la validation programmée du système. Réessayez sous peu.",
		ErrorHeading:           "Impossible de démarrer la session",
		AgentUnavailableDetail: "L'agent hôte OSCAR Academy est temporairement indisponible. Patientez quelques secondes puis réessayez.",
		ProvisionErrorDetail:   "Impossible de provisionner une session OSCAR Academy isolée pour le moment. Réessayez sous peu ou contactez votre formateur.",
		RetryButton:            "Réessayer",
		EndedTitle:             "Session OSCAR Academy terminée",
		EndedHeading:           "Session terminée et données de pratique effacées",
		EndedBody:              "Vos conteneurs OSCAR privés, la base de données et les enregistrements simulés ont été supprimés définitivement.",
		StartFreshButton:       "Démarrer une nouvelle session",
		IsolationFooter:           "Les données de pratique ne touchent jamais les portails opérationnels et sont effacées en fin de session.",
		ActiveSlotsLabel:          "Places utilisées",
		QueuePositionPrefix:       "Votre position dans la file : n°",
		QueueWaitingSuffix:        "en attente",
		QueueAutoLaunchHint:       "Cette page vérifie toutes les 5 secondes et ouvre automatiquement votre bac à sable dès qu'une place se libère.",
		CapacityReasonMemory:      "Toutes les places mémoire disponibles sur l'hôte sont actuellement occupées.",
		CapacityReasonDisk:        "Toutes les places de stockage disponibles sur l'hôte sont actuellement occupées.",
		CapacityReasonCpu:         "Toutes les places CPU disponibles sur l'hôte sont actuellement occupées.",
		CapacityReasonMaxSessions: "Toutes les places de formation configurées sont actuellement utilisées.",
	},
	"el": {
		LangCode:               "el",
		Dir:                    "ltr",
		Badge:                  "OSCAR ACADEMY — ΑΠΟΜΟΝΩΜΕΝΟ ΠΕΡΙΒΑΛΛΟΝ ΕΞΑΣΚΗΣΗΣ",
		LoginTitle:             "Είσοδος στο OSCAR Academy",
		LoginHeading:           "Εκκίνηση προσωπικού περιβάλλοντος εξάσκησης",
		LoginSubtitle:          "Εισαγάγετε το αναγνωριστικό εκπαιδευόμενου και τον κωδικό πρόσβασης τάξης για να ξεκινήσετε ένα ιδιωτικό, προσωρινό περιβάλλον OSCAR.",
		TraineeIDLabel:         "Αναγνωριστικό εκπαιδευόμενου",
		TraineeIDHint:          "2–32 χαρακτήρες: γράμματα, αριθμοί, τελείες, κάτω παύλες ή παύλες.",
		AccessCodeLabel:        "Κωδικός πρόσβασης τάξης",
		SignInButton:           "Εκκίνηση προσωπικού περιβάλλοντος",
		InvalidTraineeID:       "Το αναγνωριστικό πρέπει να έχει 2–32 χαρακτήρες (γράμματα, αριθμοί, ., _, -).",
		InvalidAccessCode:      "Μη έγκυρος κωδικός πρόσβασης τάξης. Ελέγξτε με τον εκπαιδευτή σας και δοκιμάστε ξανά.",
		RateLimited:            "Πάρα πολλές προσπάθειες σύνδεσης. Περιμένετε ένα λεπτό πριν δοκιμάσετε ξανά.",
		StartingTitle:          "Εκκίνηση περιβάλλοντος OSCAR",
		StartingHeading:        "Προετοιμασία του απομονωμένου περιβάλλοντος OSCAR",
		StartingSubtitle:       "Η ιδιωτική βάση δεδομένων, οι τοπικοί ανιχνευτές και ο προσομοιωτής κάμερας εκκινούνται. Η σελίδα θα ανοίξει αυτόματα μόλις είναι έτοιμη.",
		PhaseQueued:            "Κράτηση απομονωμένης θέσης συνεδρίας…",
		PhaseNetwork:           "Δημιουργία ιδιωτικού δικτύου χωρίς εξωτερική έξοδο…",
		PhasePostgres:          "Εκκίνηση ιδιωτικής βάσης PostgreSQL 19…",
		PhaseOscar:             "Εκκίνηση περιβάλλοντος OSCAR και τοπικού προσομοιωτή…",
		PhaseReady:             "Έτοιμο — άνοιγμα του χώρου εργασίας OSCAR…",
		PhaseGeneric:           "Εκκίνηση απομονωμένων κοντέινερ εξάσκησης…",
		CapacityHeading:        "Εξαντλήθηκε η χωρητικότητα του Academy",
		CapacityDetail:         "Όλες οι θέσεις εξάσκησης χρησιμοποιούνται αυτή τη στιγμή. Περιμένετε να ολοκληρωθεί μια συνεδρία ή επικοινωνήστε με τον εκπαιδευτή σας.",
		MaintenanceHeading:     "Το OSCAR Academy βρίσκεται σε παύση συντήρησης",
		MaintenanceDetail:      "Οι νέες συνεδρίες εξάσκησης έχουν ανασταλεί προσωρινά κατά τη διάρκεια προγραμματισμένου ελέγχου συστήματος. Δοκιμάστε ξανά σε λίγο.",
		ErrorHeading:           "Αδυναμία εκκίνησης συνεδρίας εξάσκησης",
		AgentUnavailableDetail: "Ο πράκτορας κεντρικού υπολογιστή του OSCAR Academy δεν είναι προσωρινά διαθέσιμος. Περιμένετε λίγα δευτερόλεπτα και δοκιμάστε ξανά.",
		ProvisionErrorDetail:   "Δεν ήταν δυνατή η παροχή απομονωμένης συνεδρίας OSCAR Academy αυτή τη στιγμή. Δοκιμάστε ξανά σε λίγο ή επικοινωνήστε με τον εκπαιδευτή σας.",
		RetryButton:            "Δοκιμάστε ξανά",
		EndedTitle:             "Λήξη συνεδρίας OSCAR Academy",
		EndedHeading:           "Η συνεδρία έληξε και τα δεδομένα εξάσκησης διαγράφηκαν",
		EndedBody:              "Τα ιδιωτικά κοντέινερ OSCAR, η βάση δεδομένων και οι προσομοιωμένες εγγραφές διαγράφηκαν οριστικά.",
		StartFreshButton:       "Έναρξη νέας συνεδρίας",
		IsolationFooter:           "Τα δεδομένα εξάσκησης δεν επηρεάζουν ποτέ τις επιχειρησιακές πύλες και διαγράφονται οριστικά με τη λήξη της συνεδρίας.",
		ActiveSlotsLabel:          "Θέσεις σε χρήση",
		QueuePositionPrefix:       "Η θέση σας στην ουρά: #",
		QueueWaitingSuffix:        "σε αναμονή",
		QueueAutoLaunchHint:       "Η σελίδα ελέγχει κάθε 5 δευτερόλεπτα και ανοίγει αυτόματα το προσωπικό σας περιβάλλον μόλις αδειάσει θέση.",
		CapacityReasonMemory:      "Όλες οι ενεργές θέσεις μνήμης του κεντρικού υπολογιστή είναι κατειλημμένες.",
		CapacityReasonDisk:        "Όλες οι ενεργές θέσεις αποθήκευσης του κεντρικού υπολογιστή είναι κατειλημμένες.",
		CapacityReasonCpu:         "Όλες οι ενεργές θέσεις CPU του κεντρικού υπολογιστή είναι κατειλημμένες.",
		CapacityReasonMaxSessions: "Όλες οι διαμορφωμένες θέσεις τάξης χρησιμοποιούνται αυτή τη στιγμή.",
	},
	"zh": {
		LangCode:               "zh",
		Dir:                    "ltr",
		Badge:                  "OSCAR ACADEMY — 隔离实训沙箱",
		LoginTitle:             "OSCAR Academy 登录",
		LoginHeading:           "启动您的个人实训沙箱",
		LoginSubtitle:          "请输入您的学员编号和课程访问码，以启动专属的一次性 OSCAR 实训环境。",
		TraineeIDLabel:         "学员编号",
		TraineeIDHint:          "2–32 个字符：字母、数字、句点、下划线或连字符。",
		AccessCodeLabel:        "课程访问码",
		SignInButton:           "启动个人沙箱",
		InvalidTraineeID:       "学员编号必须为 2–32 个字符（字母、数字、.、_、-）。",
		InvalidAccessCode:      "课程访问码无效。请向教员确认后重试。",
		RateLimited:            "登录尝试次数过多。请等待一分钟后重试。",
		StartingTitle:          "正在启动您的 OSCAR 沙箱",
		StartingHeading:        "正在准备您的隔离 OSCAR 沙箱",
		StartingSubtitle:       "您的私有数据库、回环探测器和摄像头模拟器正在启动。就绪后此页面将自动打开。",
		PhaseQueued:            "正在预留隔离会话槽位…",
		PhaseNetwork:           "正在创建零出站私有网络…",
		PhasePostgres:          "正在启动私有 PostgreSQL 19 实例…",
		PhaseOscar:             "正在启动 OSCAR 沙箱与回环微模拟器…",
		PhaseReady:             "已就绪 — 正在打开您的 OSCAR 工作区…",
		PhaseGeneric:           "正在启动隔离实训容器…",
		CapacityHeading:        "Academy 实训容量已满",
		CapacityDetail:         "所有实训沙箱槽位当前均已占用。请等待现有会话结束或联系您的教员。",
		MaintenanceHeading:     "OSCAR Academy 正在维护暂停",
		MaintenanceDetail:      "系统正在执行计划验证或维护，新实训沙箱会话暂时暂停。请稍后再试。",
		ErrorHeading:           "无法启动沙箱会话",
		AgentUnavailableDetail: "OSCAR Academy 主机代理暂时不可用。请等待数秒后重试。",
		ProvisionErrorDetail:   "当前无法分配隔离的 OSCAR Academy 会话。请稍后重试或联系您的教员。",
		RetryButton:            "重试",
		EndedTitle:             "OSCAR Academy 会话已结束",
		EndedHeading:           "会话已结束且实训数据已清除",
		EndedBody:              "您的私有 OSCAR 容器、数据库及模拟实训记录已被永久删除。",
		StartFreshButton:       "启动新会话",
		IsolationFooter:           "实训数据绝不会影响实时运行通道，并在会话结束时永久清除。",
		ActiveSlotsLabel:          "已占用席位",
		QueuePositionPrefix:       "您的排队位置：第 ",
		QueueWaitingSuffix:        "人等待中",
		QueueAutoLaunchHint:       "本页面每 5 秒自动检测一次，有空余席位时将立即为您启动个人沙箱。",
		CapacityReasonMemory:      "当前主机可用内存席位已全部占用。",
		CapacityReasonDisk:        "当前主机可用存储席位已全部占用。",
		CapacityReasonCpu:         "当前主机可用 CPU 席位已全部占用。",
		CapacityReasonMaxSessions: "所有已配置的课堂席位当前均已占用。",
	},
	"hi": {
		LangCode:               "hi",
		Dir:                    "ltr",
		Badge:                  "OSCAR ACADEMY — पृथक अभ्यास सैंडबॉक्स",
		LoginTitle:             "OSCAR Academy साइन इन",
		LoginHeading:           "अपना व्यक्तिगत अभ्यास सैंडबॉक्स शुरू करें",
		LoginSubtitle:          "समर्पित और अस्थायी OSCAR प्रशिक्षण परिवेश शुरू करने के लिए अपना प्रशिक्षु आईडी और कक्षा एक्सेस कोड दर्ज करें।",
		TraineeIDLabel:         "प्रशिक्षु आईडी",
		TraineeIDHint:          "2–32 वर्ण: अक्षर, अंक, डॉट, अंडरस्कोर या हाइफ़न।",
		AccessCodeLabel:        "कक्षा एक्सेस कोड",
		SignInButton:           "व्यक्तिगत सैंडबॉक्स शुरू करें",
		InvalidTraineeID:       "प्रशिक्षु आईडी 2–32 वर्णों का होना चाहिए (अक्षर, अंक, ., _, -)।",
		InvalidAccessCode:      "अमान्य कक्षा एक्सेस कोड। अपने प्रशिक्षक से पुष्टि करें और पुनः प्रयास करें।",
		RateLimited:            "बहुत अधिक साइन-इन प्रयास। पुनः प्रयास करने से पहले एक मिनट प्रतीक्षा करें।",
		StartingTitle:          "आपका OSCAR सैंडबॉक्स प्रारंभ हो रहा है",
		StartingHeading:        "आपका पृथक OSCAR सैंडबॉक्स तैयार किया जा रहा है",
		StartingSubtitle:       "आपका निजी डेटाबेस, लूपबैक डिटेक्टर और कैमरा एमुलेटर प्रारंभ हो रहे हैं। तैयार होने पर यह पृष्ठ स्वतः खुल जाएगा।",
		PhaseQueued:            "पृथक सत्र स्लॉट आरक्षित किया जा रहा है…",
		PhaseNetwork:           "निजी शून्य-निकास नेटवर्क बनाया जा रहा है…",
		PhasePostgres:          "निजी PostgreSQL 19 इंस्टेंस प्रारंभ हो रहा है…",
		PhaseOscar:             "OSCAR सैंडबॉक्स और लूपबैक माइक्रो-एमुलेटर प्रारंभ हो रहा है…",
		PhaseReady:             "तैयार — आपका OSCAR कार्यक्षेत्र खुल रहा है…",
		PhaseGeneric:           "पृथक अभ्यास कंटेनर प्रारंभ हो रहे हैं…",
		CapacityHeading:        "Academy की क्षमता पूर्ण हो गई है",
		CapacityDetail:         "सभी प्रशिक्षण सैंडबॉक्स स्लॉट वर्तमान में उपयोग में हैं। किसी सक्रिय सत्र के समाप्त होने की प्रतीक्षा करें या अपने प्रशिक्षक से संपर्क करें।",
		MaintenanceHeading:     "OSCAR Academy रखरखाव के लिए अस्थायी रूप से रुका है",
		MaintenanceDetail:      "निर्धारित सिस्टम सत्यापन या रखरखाव के दौरान नए प्रशिक्षण सैंडबॉक्स सत्र अस्थायी रूप से रोके गए हैं। कृपया कुछ समय बाद पुनः जांचें।",
		ErrorHeading:           "सैंडबॉक्स सत्र प्रारंभ करने में असमर्थ",
		AgentUnavailableDetail: "OSCAR Academy होस्ट एजेंट अस्थायी रूप से अनुपलब्ध है। कुछ सेकंड प्रतीक्षा करें और पुनः प्रयास करें।",
		ProvisionErrorDetail:   "इस समय पृथक OSCAR Academy सत्र उपलब्ध नहीं कराया जा सका। कृपया थोड़ी देर बाद पुनः प्रयास करें या अपने प्रशिक्षक से संपर्क करें।",
		RetryButton:            "पुनः प्रयास करें",
		EndedTitle:             "OSCAR Academy सत्र समाप्त",
		EndedHeading:           "सत्र समाप्त हो गया और अभ्यास डेटा मिटा दिया गया",
		EndedBody:              "आपके निजी OSCAR कंटेनर, डेटाबेस और सिम्युलेटेड अभ्यास रिकॉर्ड स्थायी रूप से हटा दिए गए हैं।",
		StartFreshButton:       "नया सत्र शुरू करें",
		IsolationFooter:           "अभ्यास डेटा कभी भी लाइव परिचालन पोर्टल को प्रभावित नहीं करता और सत्र समाप्त होने पर स्थायी रूप से मिटा दिया जाता है।",
		ActiveSlotsLabel:          "उपयोग में सीटें",
		QueuePositionPrefix:       "पंक्ति में आपका स्थान: #",
		QueueWaitingSuffix:        "प्रतीक्षारत",
		QueueAutoLaunchHint:       "यह पृष्ठ हर 5 सेकंड में जांचता है और सीट खाली होते ही आपका व्यक्तिगत सैंडबॉक्स स्वतः खोल देता है।",
		CapacityReasonMemory:      "होस्ट की सभी सक्रिय मेमोरी सीटें वर्तमान में भरी हुई हैं।",
		CapacityReasonDisk:        "होस्ट की सभी सक्रिय स्टोरेज सीटें वर्तमान में भरी हुई हैं।",
		CapacityReasonCpu:         "होस्ट की सभी सक्रिय CPU सीटें वर्तमान में भरी हुई हैं।",
		CapacityReasonMaxSessions: "कॉन्फ़िगर की गई सभी कक्षा सीटें वर्तमान में उपयोग में हैं।",
	},
	"ar": {
		LangCode:               "ar",
		Dir:                    "rtl",
		Badge:                  "OSCAR ACADEMY — بيئة تدريب معزولة",
		LoginTitle:             "تسجيل الدخول إلى OSCAR Academy",
		LoginHeading:           "تشغيل بيئة التدريب الشخصية الخاصة بك",
		LoginSubtitle:          "أدخل معرّف المتدرب ورمز الوصول للصف لبدء بيئة تدريب OSCAR مخصصة ومؤقتة.",
		TraineeIDLabel:         "معرّف المتدرب",
		TraineeIDHint:          "من 2 إلى 32 حرفًا: أحرف أو أرقام أو نقاط أو شرطات سفلية أو شرطات.",
		AccessCodeLabel:        "رمز الوصول للصف",
		SignInButton:           "بدء بيئة التدريب الشخصية",
		InvalidTraineeID:       "يجب أن يتراوح معرّف المتدرب بين 2 و32 حرفًا (أحرف، أرقام، ., _, -).",
		InvalidAccessCode:      "رمز الوصول للصف غير صالح. تحقق مع المدرب وحاول مرة أخرى.",
		RateLimited:            "محاولات تسجيل دخول كثيرة جدًا. انتظر دقيقة واحدة قبل المحاولة مجددًا.",
		StartingTitle:          "جارٍ تشغيل بيئة OSCAR التدريبية",
		StartingHeading:        "جارٍ تجهيز بيئة OSCAR المعزولة الخاصة بك",
		StartingSubtitle:       "جارٍ تشغيل قاعدة البيانات الخاصة وكواشف الاختبار المحلية ومحاكاة الكاميرا. ستفتح هذه الصفحة تلقائيًا عند الجاهزية.",
		PhaseQueued:            "جارٍ حجز فتحة جلسة معزولة…",
		PhaseNetwork:           "جارٍ إنشاء شبكة خاصة دون اتصال خارجي…",
		PhasePostgres:          "جارٍ تشغيل نسخة PostgreSQL 19 الخاصة…",
		PhaseOscar:             "جارٍ تشغيل بيئة OSCAR والمحاكي المحلي…",
		PhaseReady:             "جاهز — جارٍ فتح مساحة عمل OSCAR…",
		PhaseGeneric:           "جارٍ تشغيل حاويات التدريب المعزولة…",
		CapacityHeading:        "تم بلوغ السعة القصوى لـ Academy",
		CapacityDetail:         "جميع فتحات بيئة التدريب قيد الاستخدام حاليًا. انتظر انتهاء إحدى الجلسات النشطة أو تواصل مع مدربك.",
		MaintenanceHeading:     "تم إيقاف OSCAR Academy مؤقتًا للصيانة",
		MaintenanceDetail:      "تم تعليق جلسات التدريب الجديدة مؤقتًا أثناء تنفيذ التحقق المجدول أو صيانة النظام. يرجى المحاولة بعد قليل.",
		ErrorHeading:           "تعذر بدء جلسة بيئة التدريب",
		AgentUnavailableDetail: "وكيل المضيف لـ OSCAR Academy غير متاح مؤقتًا. انتظر بضع ثوانٍ ثم أعد المحاولة.",
		ProvisionErrorDetail:   "تعذر تجهيز جلسة OSCAR Academy معزولة في الوقت الحالي. أعد المحاولة لاحقًا أو تواصل مع مدربك.",
		RetryButton:            "إعادة المحاولة",
		EndedTitle:             "انتهت جلسة OSCAR Academy",
		EndedHeading:           "انتهت الجلسة وتم مسح بيانات التدريب",
		EndedBody:              "تم حذف حاويات OSCAR الخاصة وقاعدة البيانات وسجلات التدريب المحاكاة نهائيًا.",
		StartFreshButton:       "بدء جلسة جديدة",
		IsolationFooter:           "لا تمس بيانات التدريب بوابات التشغيل الفعلية أبدًا، ويتم مسحها نهائيًا عند انتهاء جلستك.",
		ActiveSlotsLabel:          "المقاعد المستخدمة",
		QueuePositionPrefix:       "موقعك في قائمة الانتظار: #",
		QueueWaitingSuffix:        "في الانتظار",
		QueueAutoLaunchHint:       "تتحقق هذه الصفحة كل 5 ثوانٍ وتفتح بيئة التدريب الخاصة بك تلقائيًا فور توفر مقعد.",
		CapacityReasonMemory:      "جميع مقاعد الذاكرة النشطة على المضيف مشغولة حاليًا.",
		CapacityReasonDisk:        "جميع مقاعد التخزين النشطة على المضيف مشغولة حاليًا.",
		CapacityReasonCpu:         "جميع مقاعد المعالج النشطة على المضيف مشغولة حاليًا.",
		CapacityReasonMaxSessions: "جميع مقاعد الصف المهيأة قيد الاستخدام حاليًا.",
	},
	"bn": {
		LangCode:               "bn",
		Dir:                    "ltr",
		Badge:                  "OSCAR ACADEMY — বিচ্ছিন্ন অনুশীলন স্যান্ডবক্স",
		LoginTitle:             "OSCAR Academy সাইন ইন",
		LoginHeading:           "আপনার ব্যক্তিগত অনুশীলন স্যান্ডবক্স চালু করুন",
		LoginSubtitle:          "একটি স্বতন্ত্র ও অস্থায়ী OSCAR প্রশিক্ষণ পরিবেশ শুরু করতে আপনার প্রশিক্ষণার্থী আইডি এবং ক্লাস অ্যাক্সেস কোড লিখুন।",
		TraineeIDLabel:         "প্রশিক্ষণার্থী আইডি",
		TraineeIDHint:          "২–৩২ অক্ষর: বর্ণ, সংখ্যা, ডট, আন্ডারস্কোর বা হাইফেন।",
		AccessCodeLabel:        "ক্লাস অ্যাক্সেস কোড",
		SignInButton:           "ব্যক্তিগত স্যান্ডবক্স শুরু করুন",
		InvalidTraineeID:       "প্রশিক্ষণার্থী আইডি ২–৩২ অক্ষরের হতে হবে (বর্ণ, সংখ্যা, ., _, -)।",
		InvalidAccessCode:      "ক্লাস অ্যাক্সেস কোড সঠিক নয়। আপনার প্রশিক্ষকের সাথে যাচাই করে আবার চেষ্টা করুন।",
		RateLimited:            "অত্যধিক সাইন-ইন চেষ্টা হয়েছে। আবার চেষ্টা করার আগে এক মিনিট অপেক্ষা করুন।",
		StartingTitle:          "আপনার OSCAR স্যান্ডবক্স শুরু হচ্ছে",
		StartingHeading:        "আপনার বিচ্ছিন্ন OSCAR স্যান্ডবক্স প্রস্তুত করা হচ্ছে",
		StartingSubtitle:       "আপনার ব্যক্তিগত ডাটাবেস, লুপব্যাক ডিটেক্টর এবং ক্যামেরা এমুলেটর চালু হচ্ছে। প্রস্তুত হলে এই পৃষ্ঠা স্বয়ংক্রিয়ভাবে খুলবে।",
		PhaseQueued:            "একটি বিচ্ছিন্ন সেশন স্লট সংরক্ষণ করা হচ্ছে…",
		PhaseNetwork:           "বহির্গমনবিহীন ব্যক্তিগত নেটওয়ার্ক তৈরি করা হচ্ছে…",
		PhasePostgres:          "ব্যক্তিগত PostgreSQL 19 ইনস্ট্যান্স চালু করা হচ্ছে…",
		PhaseOscar:             "OSCAR স্যান্ডবক্স ও লুপব্যাক মাইক্রো-এমুলেটর চালু করা হচ্ছে…",
		PhaseReady:             "প্রস্তুত — আপনার OSCAR ওয়ার্কস্পেস খোলা হচ্ছে…",
		PhaseGeneric:           "বিচ্ছিন্ন অনুশীলন কন্টেইনার চালু হচ্ছে…",
		CapacityHeading:        "Academy-এর ধারণক্ষমতা পূর্ণ হয়েছে",
		CapacityDetail:         "বর্তমানে সব প্রশিক্ষণ স্যান্ডবক্স স্লট ব্যবহৃত হচ্ছে। একটি সক্রিয় সেশন শেষ হওয়া পর্যন্ত অপেক্ষা করুন অথবা আপনার প্রশিক্ষকের সাথে যোগাযোগ করুন।",
		MaintenanceHeading:     "রক্ষণাবেক্ষণের জন্য OSCAR Academy সাময়িকভাবে বিরতিতে আছে",
		MaintenanceDetail:      "নির্ধারিত সিস্টেম যাচাই বা রক্ষণাবেক্ষণ চলাকালীন নতুন প্রশিক্ষণ স্যান্ডবক্স সেশন সাময়িকভাবে স্থগিত রয়েছে। কিছুক্ষণ পর আবার দেখুন।",
		ErrorHeading:           "স্যান্ডবক্স সেশন শুরু করা যায়নি",
		AgentUnavailableDetail: "OSCAR Academy হোস্ট এজেন্ট সাময়িকভাবে অনুপলব্ধ। কয়েক সেকেন্ড অপেক্ষা করে আবার চেষ্টা করুন।",
		ProvisionErrorDetail:   "এই মুহূর্তে একটি বিচ্ছিন্ন OSCAR Academy সেশন প্রস্তুত করা যায়নি। কিছুক্ষণ পর আবার চেষ্টা করুন বা আপনার প্রশিক্ষকের সাথে যোগাযোগ করুন।",
		RetryButton:            "আবার চেষ্টা করুন",
		EndedTitle:             "OSCAR Academy সেশন সমাপ্ত",
		EndedHeading:           "সেশন শেষ হয়েছে এবং অনুশীলন ডেটা মুছে ফেলা হয়েছে",
		EndedBody:              "আপনার ব্যক্তিগত OSCAR কন্টেইনার, ডাটাবেস এবং সিমুলেটেড অনুশীলন রেকর্ড স্থায়ীভাবে মুছে ফেলা হয়েছে।",
		StartFreshButton:       "নতুন সেশন শুরু করুন",
		IsolationFooter:           "অনুশীলন ডেটা কখনোই প্রকৃত অপারেশনাল পোর্টালকে স্পর্শ করে না এবং সেশন শেষ হলে স্থায়ীভাবে মুছে যায়।",
		ActiveSlotsLabel:          "ব্যবহৃত আসন",
		QueuePositionPrefix:       "সারিতে আপনার অবস্থান: #",
		QueueWaitingSuffix:        "অপেক্ষমাণ",
		QueueAutoLaunchHint:       "এই পৃষ্ঠা প্রতি ৫ সেকেন্ডে পরীক্ষা করে এবং আসন খালি হওয়া মাত্রই স্বয়ংক্রিয়ভাবে আপনার ব্যক্তিগত স্যান্ডবক্স খুলে দেয়।",
		CapacityReasonMemory:      "হোস্টের সব সক্রিয় মেমোরি আসন বর্তমানে পূর্ণ।",
		CapacityReasonDisk:        "হোস্টের সব সক্রিয় স্টোরেজ আসন বর্তমানে পূর্ণ।",
		CapacityReasonCpu:         "হোস্টের সব সক্রিয় CPU আসন বর্তমানে পূর্ণ।",
		CapacityReasonMaxSessions: "নির্ধারিত সব শ্রেণিকক্ষ আসন বর্তমানে ব্যবহৃত হচ্ছে।",
	},
	"pt": {
		LangCode:               "pt",
		Dir:                    "ltr",
		Badge:                  "OSCAR ACADEMY — AMBIENTE DE PRÁTICA ISOLADO",
		LoginTitle:             "Acesso ao OSCAR Academy",
		LoginHeading:           "Inicie seu ambiente pessoal de prática",
		LoginSubtitle:          "Informe seu ID de participante e o código de acesso da turma para iniciar um ambiente OSCAR dedicado e descartável.",
		TraineeIDLabel:         "ID de participante",
		TraineeIDHint:          "2 a 32 caracteres: letras, números, pontos, sublinhados ou hifens.",
		AccessCodeLabel:        "Código de acesso da turma",
		SignInButton:           "Iniciar ambiente pessoal",
		InvalidTraineeID:       "O ID de participante deve ter entre 2 e 32 caracteres (letras, números, ., _, -).",
		InvalidAccessCode:      "Código de acesso inválido. Confirme com seu instrutor e tente novamente.",
		RateLimited:            "Muitas tentativas de acesso. Aguarde um minuto antes de tentar novamente.",
		StartingTitle:          "Iniciando seu ambiente OSCAR",
		StartingHeading:        "Preparando seu ambiente isolado do OSCAR",
		StartingSubtitle:       "Seu banco de dados privado, detectores locais e emulador de câmera estão iniciando. Esta página abrirá automaticamente quando estiver pronta.",
		PhaseQueued:            "Reservando uma vaga de sessão isolada…",
		PhaseNetwork:           "Criando rede privada sem saída externa…",
		PhasePostgres:          "Iniciando instância privada do PostgreSQL 19…",
		PhaseOscar:             "Iniciando ambiente OSCAR e microemulador local…",
		PhaseReady:             "Pronto — abrindo seu espaço de trabalho OSCAR…",
		PhaseGeneric:           "Iniciando contêineres isolados de prática…",
		CapacityHeading:        "Capacidade máxima do Academy atingida",
		CapacityDetail:         "Todas as vagas de treinamento estão em uso no momento. Aguarde uma sessão ativa terminar ou entre em contato com seu instrutor.",
		MaintenanceHeading:     "O OSCAR Academy está pausado para manutenção",
		MaintenanceDetail:      "Novas sessões de treinamento estão temporariamente pausadas durante validação ou manutenção programada do sistema. Tente novamente em breve.",
		ErrorHeading:           "Não foi possível iniciar a sessão de prática",
		AgentUnavailableDetail: "O agente do host do OSCAR Academy está temporariamente indisponível. Aguarde alguns segundos e tente novamente.",
		ProvisionErrorDetail:   "Não foi possível provisionar uma sessão isolada do OSCAR Academy no momento. Tente novamente em breve ou contate seu instrutor.",
		RetryButton:            "Tentar novamente",
		EndedTitle:             "Sessão do OSCAR Academy encerrada",
		EndedHeading:           "Sessão encerrada e dados de prática apagados",
		EndedBody:              "Seus contêineres privados do OSCAR, banco de dados e registros simulados foram excluídos permanentemente.",
		StartFreshButton:       "Iniciar nova sessão",
		IsolationFooter:           "Os dados de prática nunca afetam portais operacionais reais e são apagados permanentemente ao fim da sessão.",
		ActiveSlotsLabel:          "Lugares em uso",
		QueuePositionPrefix:       "Sua posição na fila: #",
		QueueWaitingSuffix:        "em espera",
		QueueAutoLaunchHint:       "Esta página verifica a cada 5 segundos e abre seu ambiente pessoal automaticamente assim que um lugar ficar disponível.",
		CapacityReasonMemory:      "Todos os lugares de memória ativos do host estão ocupados no momento.",
		CapacityReasonDisk:        "Todos os lugares de armazenamento ativos do host estão ocupados no momento.",
		CapacityReasonCpu:         "Todos os lugares de CPU ativos do host estão ocupados no momento.",
		CapacityReasonMaxSessions: "Todos os lugares de turma configurados estão atualmente em uso.",
	},
	"ru": {
		LangCode:               "ru",
		Dir:                    "ltr",
		Badge:                  "OSCAR ACADEMY — ИЗОЛИРОВАННАЯ УЧЕБНАЯ ПЕСОЧНИЦА",
		LoginTitle:             "Вход в OSCAR Academy",
		LoginHeading:           "Запустите личную учебную песочницу",
		LoginSubtitle:          "Введите идентификатор слушателя и код доступа группы, чтобы запустить выделенную временную учебную среду OSCAR.",
		TraineeIDLabel:         "Идентификатор слушателя",
		TraineeIDHint:          "2–32 символа: буквы, цифры, точки, подчеркивания или дефисы.",
		AccessCodeLabel:        "Код доступа группы",
		SignInButton:           "Запустить личную песочницу",
		InvalidTraineeID:       "Идентификатор должен содержать 2–32 символа (буквы, цифры, ., _, -).",
		InvalidAccessCode:      "Неверный код доступа группы. Уточните у инструктора и повторите попытку.",
		RateLimited:            "Слишком много попыток входа. Подождите одну минуту и повторите попытку.",
		StartingTitle:          "Запуск песочницы OSCAR",
		StartingHeading:        "Подготовка вашей изолированной песочницы OSCAR",
		StartingSubtitle:       "Запускаются личная база данных, локальные детекторы и эмулятор камер. Страница откроется автоматически по готовности.",
		PhaseQueued:            "Резервирование слота изолированной сессии…",
		PhaseNetwork:           "Создание изолированной сети без внешнего выхода…",
		PhasePostgres:          "Запуск личного экземпляра PostgreSQL 19…",
		PhaseOscar:             "Запуск песочницы OSCAR и локального микроэмулятора…",
		PhaseReady:             "Готово — открытие рабочего пространства OSCAR…",
		PhaseGeneric:           "Запуск изолированных учебных контейнеров…",
		CapacityHeading:        "Достигнут лимит вместимости Academy",
		CapacityDetail:         "Все слоты учебных песочниц сейчас заняты. Дождитесь завершения активной сессии или обратитесь к инструктору.",
		MaintenanceHeading:     "OSCAR Academy приостановлена на обслуживание",
		MaintenanceDetail:      "Новые учебные сессии временно приостановлены на время плановой проверки или обслуживания системы. Повторите попытку позже.",
		ErrorHeading:           "Не удалось запустить учебную сессию",
		AgentUnavailableDetail: "Хост-агент OSCAR Academy временно недоступен. Подождите несколько секунд и повторите попытку.",
		ProvisionErrorDetail:   "Сейчас невозможно подготовить изолированную сессию OSCAR Academy. Повторите попытку позже или обратитесь к инструктору.",
		RetryButton:            "Повторить",
		EndedTitle:             "Сессия OSCAR Academy завершена",
		EndedHeading:           "Сессия завершена, учебные данные удалены",
		EndedBody:              "Ваши личные контейнеры OSCAR, база данных и смоделированные записи безвозвратно удалены.",
		StartFreshButton:       "Начать новую сессию",
		IsolationFooter:           "Учебные данные никогда не затрагивают рабочие порталы и полностью удаляются по завершении сессии.",
		ActiveSlotsLabel:          "Занято мест",
		QueuePositionPrefix:       "Ваша позиция в очереди: #",
		QueueWaitingSuffix:        "в очереди",
		QueueAutoLaunchHint:       "Страница проверяет каждые 5 секунд и автоматически откроет вашу личную песочницу, как только освободится место.",
		CapacityReasonMemory:      "Все доступные места по памяти хоста сейчас заняты.",
		CapacityReasonDisk:        "Все доступные места по диску хоста сейчас заняты.",
		CapacityReasonCpu:         "Все доступные места по CPU хоста сейчас заняты.",
		CapacityReasonMaxSessions: "Все настроенные учебные места сейчас заняты.",
	},
	"ur": {
		LangCode:               "ur",
		Dir:                    "rtl",
		Badge:                  "OSCAR ACADEMY — الگ تھلگ مشقی سینڈ باکس",
		LoginTitle:             "OSCAR Academy سائن اِن",
		LoginHeading:           "اپنا ذاتی مشقی سینڈ باکس شروع کریں",
		LoginSubtitle:          "مخصوص اور عارضی OSCAR تربیتی ماحول شروع کرنے کے لیے اپنی ٹرینی آئی ڈی اور کلاس رسائی کوڈ درج کریں۔",
		TraineeIDLabel:         "ٹرینی آئی ڈی",
		TraineeIDHint:          "2–32 حروف: حروفِ تہجی، اعداد، نقطے، انڈراسکور یا ہائفن۔",
		AccessCodeLabel:        "کلاس رسائی کوڈ",
		SignInButton:           "ذاتی سینڈ باکس شروع کریں",
		InvalidTraineeID:       "ٹرینی آئی ڈی 2–32 حروف پر مشتمل ہونی چاہیے (حروف، اعداد، ., _, -)۔",
		InvalidAccessCode:      "کلاس رسائی کوڈ درست نہیں ہے۔ اپنے انسٹرکٹر سے تصدیق کریں اور دوبارہ کوشش کریں۔",
		RateLimited:            "سائن اِن کی بہت زیادہ کوششیں ہو چکی ہیں۔ دوبارہ کوشش سے پہلے ایک منٹ انتظار کریں۔",
		StartingTitle:          "آپ کا OSCAR سینڈ باکس شروع ہو رہا ہے",
		StartingHeading:        "آپ کا الگ تھلگ OSCAR سینڈ باکس تیار کیا جا رہا ہے",
		StartingSubtitle:       "آپ کا نجی ڈیٹابیس، لوپ بیک ڈیٹیکٹرز اور کیمرہ ایمولیٹر شروع ہو رہے ہیں۔ تیار ہونے پر یہ صفحہ خودکار کھل جائے گا۔",
		PhaseQueued:            "الگ تھلگ سیشن سلاٹ محفوظ کیا جا رہا ہے…",
		PhaseNetwork:           "بغیر بیرونی رسائی کے نجی نیٹ ورک بنایا جا رہا ہے…",
		PhasePostgres:          "نجی PostgreSQL 19 انسٹینس شروع ہو رہا ہے…",
		PhaseOscar:             "OSCAR سینڈ باکس اور لوپ بیک مائیکرو ایمولیٹر شروع ہو رہا ہے…",
		PhaseReady:             "تیار — آپ کا OSCAR ورک اسپیس کھل رہا ہے…",
		PhaseGeneric:           "الگ تھلگ مشقی کنٹینرز شروع ہو رہے ہیں…",
		CapacityHeading:        "Academy کی گنجائش مکمل ہو چکی ہے",
		CapacityDetail:         "تمام تربیتی سینڈ باکس سلاٹس اس وقت استعمال میں ہیں۔ کسی فعال سیشن کے ختم ہونے کا انتظار کریں یا اپنے انسٹرکٹر سے رابطہ کریں۔",
		MaintenanceHeading:     "OSCAR Academy دیکھ بھال کے لیے عارضی طور پر بند ہے",
		MaintenanceDetail:      "شیڈول شدہ نظام کی جانچ یا دیکھ بھال کے دوران نئے تربیتی سینڈ باکس سیشن عارضی طور پر معطل ہیں۔ کچھ دیر بعد دوبارہ کوشش کریں۔",
		ErrorHeading:           "سینڈ باکس سیشن شروع نہیں ہو سکا",
		AgentUnavailableDetail: "OSCAR Academy ہوسٹ ایجنٹ عارضی طور پر دستیاب نہیں ہے۔ چند سیکنڈ انتظار کریں اور دوبارہ کوشش کریں۔",
		ProvisionErrorDetail:   "اس وقت الگ تھلگ OSCAR Academy سیشن فراہم نہیں کیا جا سکا۔ تھوڑی دیر بعد دوبارہ کوشش کریں یا اپنے انسٹرکٹر سے رابطہ کریں۔",
		RetryButton:            "دوبارہ کوشش کریں",
		EndedTitle:             "OSCAR Academy سیشن ختم ہو گیا",
		EndedHeading:           "سیشن ختم ہو گیا اور مشقی ڈیٹا مٹا دیا گیا",
		EndedBody:              "آپ کے نجی OSCAR کنٹینرز، ڈیٹابیس اور فرضی مشقی ریکارڈز مستقل طور پر حذف کر دیے گئے ہیں۔",
		StartFreshButton:       "نیا سیشن شروع کریں",
		IsolationFooter:           "مشقی ڈیٹا کبھی حقیقی آپریشنل پورٹلز کو متاثر نہیں کرتا اور سیشن ختم ہونے پر مستقل طور پر مٹا دیا جاتا ہے۔",
		ActiveSlotsLabel:          "زیرِ استعمال نشستیں",
		QueuePositionPrefix:       "قطار میں آپ کا نمبر: #",
		QueueWaitingSuffix:        "انتظار میں",
		QueueAutoLaunchHint:       "یہ صفحہ ہر 5 سیکنڈ بعد جانچتا ہے اور نشست خالی ہوتے ہی آپ کا ذاتی سینڈ باکس خودکار کھول دیتا ہے۔",
		CapacityReasonMemory:      "ہوسٹ کی تمام فعال میموری نشستیں اس وقت پُر ہیں۔",
		CapacityReasonDisk:        "ہوسٹ کی تمام فعال اسٹوریج نشستیں اس وقت پُر ہیں۔",
		CapacityReasonCpu:         "ہوسٹ کی تمام فعال CPU نشستیں اس وقت پُر ہیں۔",
		CapacityReasonMaxSessions: "تمام مقررہ کلاس نشستیں اس وقت استعمال میں ہیں۔",
	},
}

func lookupLocale(raw string) (localeStrings, bool) {
	norm := strings.ToLower(strings.TrimSpace(strings.ReplaceAll(raw, "_", "-")))
	if norm == "" {
		return localeStrings{}, false
	}
	if loc, ok := academyLocales[norm]; ok {
		return loc, true
	}
	if primary, _, found := strings.Cut(norm, "-"); found && primary != "" {
		if loc, ok := academyLocales[primary]; ok {
			return loc, true
		}
	}
	return localeStrings{}, false
}

func detectLocale(r *http.Request) localeStrings {
	if loc, ok := lookupLocale(r.URL.Query().Get("lang")); ok {
		return loc
	}
	if c, err := r.Cookie("OSCAR_ACADEMY_LANG"); err == nil {
		if loc, ok := lookupLocale(c.Value); ok {
			return loc
		}
	}
	if c, err := r.Cookie("osh-language"); err == nil {
		if loc, ok := lookupLocale(c.Value); ok {
			return loc
		}
	}
	accept := r.Header.Get("Accept-Language")
	for _, part := range strings.Split(accept, ",") {
		tag := strings.TrimSpace(strings.Split(part, ";")[0])
		if loc, ok := lookupLocale(tag); ok {
			return loc
		}
	}
	return academyLocales["en"]
}

const commonCSS = `
:root { color-scheme: light; font-family: system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; }
* { box-sizing: border-box; }
body { margin: 0; min-height: 100vh; display: grid; place-items: center; background: #f1f5f9; color: #0f172a; padding: 20px; }
main { width: 100%; max-width: 580px; background: #ffffff; border: 1px solid #cbd5e1; border-top: 4px solid #d97706; border-radius: 12px; padding: 28px; box-shadow: 0 12px 30px rgba(15, 23, 42, 0.08); }
.top-row { display: flex; justify-content: space-between; align-items: flex-start; gap: 10px; flex-wrap: wrap; margin-bottom: 14px; }
.badge { display: inline-block; background: #fef3c7; color: #92400e; font-weight: 700; font-size: 0.72rem; letter-spacing: 0.03em; padding: 4px 10px; border-radius: 999px; }
.langs { display: flex; gap: 5px; flex-wrap: wrap; }
.langs a { text-decoration: none; font-size: 0.76rem; font-weight: 600; color: #475569; padding: 3px 7px; border-radius: 6px; border: 1px solid #e2e8f0; }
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
html[dir="rtl"] .progress-fill { background: linear-gradient(270deg, #d97706, #f59e0b); }
.phase { font-weight: 600; color: #0f172a; font-size: 0.94rem; margin-bottom: 10px; }
.meta { font-size: 0.82rem; color: #64748b; margin-top: 16px; padding-top: 12px; border-top: 1px solid #e2e8f0; }
.hidden { display: none; }
`

var uiTmplFuncs = template.FuncMap{
	"locales": func() []localeNavOption {
		return academyLocaleNav
	},
}

var loginTmpl = template.Must(template.New("login").Funcs(uiTmplFuncs).Parse(`<!doctype html>
<html lang="{{.Loc.LangCode}}" dir="{{.Loc.Dir}}">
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
        {{- range locales}}
        <a href="/_academy/login?lang={{.Code}}" title="{{.Title}}" class="{{if eq $.Loc.LangCode .Code}}active{{end}}">{{.Label}}</a>
        {{- end}}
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

var startingTmpl = template.Must(template.New("starting").Funcs(uiTmplFuncs).Parse(`<!doctype html>
<html lang="{{.Loc.LangCode}}" dir="{{.Loc.Dir}}">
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
        {{- range locales}}
        <a href="/_academy/starting?lang={{.Code}}" title="{{.Title}}" class="{{if eq $.Loc.LangCode .Code}}active{{end}}">{{.Label}}</a>
        {{- end}}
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
    <button id="retry-btn" type="button" class="btn hidden" onclick="window.location.href=window.__oscarRetryUrl||'/_academy/starting?retry=1'">{{.Loc.RetryButton}}</button>
    <div class="meta">{{.Loc.IsolationFooter}}</div>
  </main>
  <script>
  (function() {
    var labels = {{.PhaseLabelsJSON}};
    var capHeading = {{.CapHeadingJSON}};
    var capDetail = {{.CapDetailJSON}};
    var maintHeading = {{.MaintHeadingJSON}};
    var maintDetail = {{.MaintDetailJSON}};
    var errHeading = {{.ErrHeadingJSON}};
    var slotsLabel = {{.SlotsLabelJSON}};
    window.__oscarRetryUrl = {{.RetryURLJSON}};
    var pctByPhase = { queued: 15, creating_network: 30, starting_postgres: 55, starting_oscar: 80, ready: 100 };
    function setProgress(pct) {
      var bar = document.getElementById('bar');
      if (bar) bar.style.width = pct + '%';
    }
    function poll() {
      fetch('/_academy/api/status?ensure=1', { credentials: 'same-origin', cache: 'no-store' })
        .then(function(r) { return r.json(); })
        .then(function(data) {
          var cap = data.effectiveMaxSessions || data.maxSessions || 0;
          if (cap > 0) {
            var sl = document.getElementById('slots-text');
            if (sl) sl.textContent = slotsLabel + ': ' + (data.activeSessions || 0) + ' / ' + cap;
          }
          if (data.status === 'ready') {
            setProgress(100);
            var ph = document.getElementById('phase-text');
            if (ph) ph.textContent = labels.ready || labels.generic;
            window.location.replace('/');
            return;
          }
          if (data.status === 'stopped') {
            window.location.replace('/_academy/ended');
            return;
          }
          if (data.status === 'maintenance') {
            document.getElementById('heading').textContent = maintHeading;
            document.getElementById('subtitle').textContent = data.drainReason || maintDetail;
            document.getElementById('phase-text').textContent = '';
            var track = document.querySelector('.progress-track');
            if (track) track.classList.add('hidden');
            document.getElementById('retry-btn').classList.remove('hidden');
            setTimeout(poll, 15000);
            return;
          }
          if (data.status === 'capacity_full') {
            window.location.replace('/_academy/starting?lang={{.Loc.LangCode}}');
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
          setTimeout(poll, 750);
        })
        .catch(function() {
          setTimeout(poll, 1500);
        });
    }
    setTimeout(poll, 750);
  })();
  </script>
</body>
</html>
`))

var endedTmpl = template.Must(template.New("ended").Funcs(uiTmplFuncs).Parse(`<!doctype html>
<html lang="{{.Loc.LangCode}}" dir="{{.Loc.Dir}}">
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
        {{- range locales}}
        <a href="/_academy/ended?lang={{.Code}}" title="{{.Title}}" class="{{if eq $.Loc.LangCode .Code}}active{{end}}">{{.Label}}</a>
        {{- end}}
      </nav>
    </div>
    <h1>{{.Loc.EndedHeading}}</h1>
    <p>{{.Loc.EndedBody}}</p>
    <a class="btn" href="{{if .RestartURL}}{{.RestartURL}}{{else}}/_academy/starting{{end}}">{{.Loc.StartFreshButton}}</a>
    <div class="meta">{{.Loc.IsolationFooter}}</div>
  </main>
</body>
</html>
`))

var capacityTmpl = template.Must(template.New("capacity").Funcs(uiTmplFuncs).Parse(`<!doctype html>
<html lang="{{.Loc.LangCode}}" dir="{{.Loc.Dir}}">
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
      <nav class="langs" aria-label="Language">
        {{- range locales}}
        <a href="/_academy/starting?lang={{.Code}}" title="{{.Title}}" class="{{if eq $.Loc.LangCode .Code}}active{{end}}">{{.Label}}</a>
        {{- end}}
      </nav>
    </div>
    <h1 id="cap-heading">{{.Loc.CapacityHeading}}</h1>
    <p id="cap-detail">{{.Loc.CapacityDetail}}</p>
    <p id="cap-reason" class="hint">{{.ReasonText}}</p>
    <p id="cap-slots" class="phase">{{if gt .EffectiveMaxSessions 0}}{{.Loc.ActiveSlotsLabel}}: {{.ActiveSessions}} / {{.EffectiveMaxSessions}}{{end}}</p>
    <p id="cap-queue" class="phase">{{if gt .QueuePosition 0}}{{.Loc.QueuePositionPrefix}}{{.QueuePosition}} ({{.QueueLength}} {{.Loc.QueueWaitingSuffix}}){{end}}</p>
    <p class="hint">{{.Loc.QueueAutoLaunchHint}}</p>
    <button type="button" class="btn" onclick="window.location.href='/_academy/starting?lang={{.Loc.LangCode}}'">{{.Loc.RetryButton}}</button>
    <div class="meta">{{.Loc.IsolationFooter}}</div>
  </main>
  <script>
  (function() {
    var slotsLabel = {{.SlotsLabelJSON}};
    var queuePrefix = {{.QueuePrefixJSON}};
    var queueWaiting = {{.QueueWaitingJSON}};
    var reasonLabels = {{.ReasonLabelsJSON}};
    var maintHeading = {{.MaintHeadingJSON}};
    var maintDetail = {{.MaintDetailJSON}};
    function pollQueue() {
      fetch('/_academy/api/status?ensure=1', { credentials: 'same-origin', cache: 'no-store' })
        .then(function(r) { return r.json(); })
        .then(function(data) {
          if (data.status === 'ready') {
            window.location.replace('/');
            return;
          }
          if (data.status === 'starting') {
            window.location.replace('/_academy/starting?lang={{.Loc.LangCode}}');
            return;
          }
          if (data.status === 'maintenance') {
            var h = document.getElementById('cap-heading');
            if (h) h.textContent = maintHeading;
            var d = document.getElementById('cap-detail');
            if (d) d.textContent = data.drainReason || maintDetail;
            var q = document.getElementById('cap-queue');
            if (q) q.textContent = '';
            setTimeout(pollQueue, 15000);
            return;
          }
          var cap = data.effectiveMaxSessions || data.maxSessions || 0;
          if (cap > 0) {
            var sl = document.getElementById('cap-slots');
            if (sl) sl.textContent = slotsLabel + ': ' + (data.activeSessions || 0) + ' / ' + cap;
          }
          var rs = document.getElementById('cap-reason');
          if (rs && data.capacityReason && reasonLabels[data.capacityReason]) {
            rs.textContent = reasonLabels[data.capacityReason];
          }
          var qe = document.getElementById('cap-queue');
          if (qe) {
            if (data.queuePosition > 0) {
              qe.textContent = queuePrefix + data.queuePosition + ' (' + (data.queueLength || data.queuePosition) + ' ' + queueWaiting + ')';
            } else {
              qe.textContent = '';
            }
          }
          setTimeout(pollQueue, 5000);
        })
        .catch(function() {
          setTimeout(pollQueue, 5000);
        });
    }
    setTimeout(pollQueue, 5000);
  })();
  </script>
</body>
</html>
`))

var maintenanceTmpl = template.Must(template.New("maintenance").Funcs(uiTmplFuncs).Parse(`<!doctype html>
<html lang="{{.Loc.LangCode}}" dir="{{.Loc.Dir}}">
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
      <nav class="langs" aria-label="Language">
        {{- range locales}}
        <a href="?lang={{.Code}}" title="{{.Title}}" class="{{if eq $.Loc.LangCode .Code}}active{{end}}">{{.Label}}</a>
        {{- end}}
      </nav>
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

var sessionErrorTmpl = template.Must(template.New("session_error").Funcs(uiTmplFuncs).Parse(`<!doctype html>
<html lang="{{.Loc.LangCode}}" dir="{{.Loc.Dir}}">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>{{.Loc.ErrorHeading}}</title>
  <style>` + commonCSS + `</style>
</head>
<body>
  <main>
    <div class="top-row">
      <span class="badge">{{.Loc.Badge}}</span>
      <nav class="langs" aria-label="Language">
        {{- range locales}}
        <a href="?lang={{.Code}}" title="{{.Title}}" class="{{if eq $.Loc.LangCode .Code}}active{{end}}">{{.Label}}</a>
        {{- end}}
      </nav>
    </div>
    <h1>{{.Loc.ErrorHeading}}</h1>
    <div class="alert" role="alert">{{.Detail}}</div>
    <button type="button" class="btn" onclick="window.location.href='{{if .RetryURL}}{{.RetryURL}}{{else}}/_academy/starting?retry=1{{end}}'">{{.Loc.RetryButton}}</button>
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

func capacityReasonText(loc localeStrings, reason string) string {
	switch reason {
	case "memory":
		return loc.CapacityReasonMemory
	case "disk":
		return loc.CapacityReasonDisk
	case "cpu":
		return loc.CapacityReasonCpu
	case "max_sessions":
		return loc.CapacityReasonMaxSessions
	default:
		return loc.CapacityReasonMaxSessions
	}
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
