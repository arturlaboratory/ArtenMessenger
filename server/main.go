package main

import (
	"archive/zip"
	"bufio"
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha1"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/SherClockHolmes/webpush-go"
	"github.com/glebarez/sqlite"
	"github.com/golang-jwt/jwt/v5"
	"github.com/google/uuid"
	"github.com/gorilla/websocket"
	"golang.org/x/crypto/bcrypt"
	"golang.org/x/time/rate"
	"gorm.io/gorm"
	"gorm.io/gorm/logger"

	"golang.org/x/oauth2"
	"golang.org/x/oauth2/google"
)

var envFile = sync.OnceFunc(func() {
	b, _ := os.ReadFile("server.env")
	for _, l := range strings.Split(string(b), "\n") {
		if k, v, ok := strings.Cut(strings.TrimSpace(l), "="); ok && os.Getenv(k) == "" {
			os.Setenv(k, v)
		}
	}
})

func init() {
	if SecretKey == "" {
		log.Fatal("Не задан SECRET_KEY: положите server.env рядом с сервером")
	}
	if dbFileName == "" {
		log.Fatal("Не задан DB_FILE в server.env")
	}
}

var dbFileName = getEnv("DB_FILE", "")

var exportPageSize = envInt("EXPORT_PAGE_SIZE", 400) // записей на страницу экспорта

func envInt(key string, def int) int {
	if n, err := strconv.Atoi(getEnv(key, "")); err == nil && n > 0 {
		return n
	}
	return def
}

func appName() string   { return getEnv("APP_NAME", "Messenger") }
func brandName() string { return getEnv("BRAND", appName()) }

func originListed(o string) bool {
	for _, v := range strings.Split(getEnv("CORS_ORIGINS", ""), ",") {
		if v = strings.TrimSpace(v); v != "" && v == o {
			return true
		}
	}
	return false
}

// brandMW подставляет названия из настроек вместо __APP__ и __BRAND__
func brandMW(next http.Handler) http.Handler {
	clean := strings.NewReplacer("<", "", ">", "", `"`, "", "'", "", "`", "", `\`, "", "{", "", "}", "")
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// подстановка нужна только страницам: крупные файлы и расшаренные чаты не трогаем
		p := r.URL.Path
		ext := filepath.Ext(p)
		page := ext == "" || ext == ".html" || p == "/sw.js" || p == "/manifest.json"
		for _, skip := range []string{"/api", "/ws", "/media", "/external", "/share/", "/admin/"} {
			if strings.HasPrefix(p, skip) {
				page = false
			}
		}
		if !page {
			next.ServeHTTP(w, r)
			return
		}
		for _, h := range []string{"Range", "If-Modified-Since", "If-None-Match", "Accept-Encoding"} {
			r.Header.Del(h)
		}
		rec := httptest.NewRecorder()
		next.ServeHTTP(rec, r)
		body := strings.NewReplacer("__APP__", clean.Replace(appName()), "__BRAND__", clean.Replace(brandName())).Replace(rec.Body.String())
		for k, v := range rec.Header() {
			w.Header()[k] = v
		}
		w.Header().Del("Content-Length")
		w.Header().Del("Last-Modified")
		w.WriteHeader(rec.Code)
		io.WriteString(w, body)
	})
}

func getEnv(key, fallback string) string {
	envFile()
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

var (
	SecretKey       = getEnv("SECRET_KEY", "")
	VapidPublicKey  = getEnv("VAPID_PUBLIC_KEY", "")
	VapidPrivateKey = getEnv("VAPID_PRIVATE_KEY", "")
	VapidSubject    = getEnv("VAPID_SUBJECT", "")
	UploadDir       = getEnv("UPLOAD_DIR", "neo_media_files")

	FCMServiceAccountFile = getEnv("FCM_SERVICE_ACCOUNT_FILE", "service.json")
	FCMProjectID          = getEnv("FCM_PROJECT_ID", "")
)

var db *gorm.DB

var (
	flagCert    = flag.String("cert", getEnv("TLS_CERT", ""), "Path to TLS certificate")
	flagKey     = flag.String("key", getEnv("TLS_KEY", ""), "Path to TLS private key")
	flagPort    = flag.String("port", getEnv("PORT", ""), "Port to listen on")
	flagTurnURL = flag.String("turn-url", getEnv("TURN_URL", ""), "TURN server URL")
)

type ServerSetting struct {
	Key   string `gorm:"primarykey"`
	Value string
}

var (
	settingsMu           sync.RWMutex
	globalMaxUploadMB    = envInt("MAX_UPLOAD_MB", 100)
	globalSessionMaxDays = envInt("SESSION_MAX_DAYS", 1095)
	globalInactivityDays = 0
	globalRecordCalls    = false

	globalStunURL  = getEnv("STUN_URL", "stun:stun.l.google.com:19302")
	globalTurnURL  = getEnv("TURN_URL", "")
	globalTurnUser = ""
	globalTurnPass = ""
	turnSecret     = getEnv("TURN_SECRET", "")

	globalApkVersion = ""
	globalApkUrl     = ""
	globalApkHash    = ""
)

func loadSettings() {
	var rows []ServerSetting
	db.Find(&rows)
	settingsMu.Lock()
	defer settingsMu.Unlock()
	for _, r := range rows {
		switch r.Key {
		case "max_upload_mb":
			fmt.Sscanf(r.Value, "%d", &globalMaxUploadMB)
		case "session_max_days":
			fmt.Sscanf(r.Value, "%d", &globalSessionMaxDays)
		case "inactivity_days":
			fmt.Sscanf(r.Value, "%d", &globalInactivityDays)
		case "record_calls":
			globalRecordCalls = r.Value == "true"
		case "stun_url":
			globalStunURL = r.Value
		case "turn_url":
			globalTurnURL = r.Value
		case "turn_user":
			globalTurnUser = r.Value
		case "turn_pass":
			globalTurnPass = r.Value
		case "apk_version":
			globalApkVersion = r.Value
		case "apk_url":
			globalApkUrl = r.Value
		case "apk_hash":
			globalApkHash = r.Value
		}
	}
}
func saveSetting(key, value string) {
	db.Save(&ServerSetting{Key: key, Value: value})
	loadSettings()
}

func getMaxUploadMB() int {
	settingsMu.RLock()
	defer settingsMu.RUnlock()
	return globalMaxUploadMB
}

var (
	fcmTokenSource oauth2.TokenSource
	fcmTokenMu     sync.Mutex
	fcmHTTPClient  = &http.Client{Timeout: 10 * time.Second}
)

func initFCMv1() {
	if FCMServiceAccountFile == "" {
		return
	}
	data, err := os.ReadFile(FCMServiceAccountFile)
	if err != nil {
		log.Printf("[FCM] Cannot read service account file: %v", err)
		return
	}
	cfg, err := google.CredentialsFromJSON(
		context.Background(), data,
		"https://www.googleapis.com/auth/firebase.messaging",
	)
	if err != nil {
		log.Printf("[FCM] Cannot parse service account: %v", err)
		return
	}
	fcmTokenSource = cfg.TokenSource
	log.Printf("[FCM] v1 initialized for project %s", FCMProjectID)
}

func getFCMAccessToken() (string, error) {
	if fcmTokenSource == nil {
		return "", fmt.Errorf("FCM not configured")
	}
	tok, err := fcmTokenSource.Token()
	if err != nil {
		return "", err
	}
	return tok.AccessToken, nil
}

type FCMPayload struct {
	Message FCMMessage `json:"message"`
}

type FCMMessage struct {
	Token        string            `json:"token"`
	Notification *FCMNotification  `json:"notification,omitempty"`
	Android      *FCMAndroid       `json:"android,omitempty"`
	APNS         *FCMAPNS          `json:"apns,omitempty"`
	Data         map[string]string `json:"data,omitempty"`
}

type FCMNotification struct {
	Title string `json:"title"`
	Body  string `json:"body"`
}

type FCMAndroid struct {
	Priority     string           `json:"priority"`
	TTL          string           `json:"ttl,omitempty"`
	Notification *FCMAndroidNotif `json:"notification,omitempty"`
}

type FCMAndroidNotif struct {
	ChannelID            string `json:"channel_id"`
	Sound                string `json:"sound"`
	DefaultSound         bool   `json:"default_sound"`
	DefaultVibrateTiming bool   `json:"default_vibrate_timings"`
	NotificationPriority string `json:"notification_priority"`
}

type FCMAPNS struct {
	Payload *FCMAPNSPayload   `json:"payload,omitempty"`
	Headers map[string]string `json:"headers,omitempty"`
}

type FCMAPNSPayload struct {
	APS *FCMAPS `json:"aps,omitempty"`
}

type FCMAPS struct {
	Sound            string `json:"sound,omitempty"`
	ContentAvailable int    `json:"content-available,omitempty"`
}

func sendFCMv1(deviceToken, sender, pushType, callID, username, displayName, nickname, bodyText string) {
	if fcmTokenSource == nil || deviceToken == "" {
		return
	}

	accessToken, err := getFCMAccessToken()
	if err != nil {
		logPush(username, deviceToken, false, fmt.Sprintf("Token error: %v", err))
		return
	}

	androidPriority := "high"
	apnsPriority := "10"

	data := map[string]string{
		"sender":       sender,
		"type":         pushType,
		"call_id":      callID,
		"display_name": displayName,
		"nickname":     nickname,
	}

	apnsHeaders := map[string]string{
		"apns-priority":  apnsPriority,
		"apns-push-type": "background",
	}

	androidConfig := &FCMAndroid{
		Priority: androidPriority,
	}

	if pushType == "call" {
		exp := time.Now().Add(45 * time.Second).Unix()
		apnsHeaders["apns-expiration"] = strconv.FormatInt(exp, 10)
		androidConfig.TTL = "45s"
	} else {
		androidConfig.TTL = "2419200s"
	}

	msgPayload := FCMMessage{
		Token:   deviceToken,
		Android: androidConfig,
		APNS: &FCMAPNS{
			Headers: apnsHeaders,
			Payload: &FCMAPNSPayload{
				APS: &FCMAPS{
					ContentAvailable: 1,
				},
			},
		},
		Data: data,
	}

	payload := FCMPayload{Message: msgPayload}

	jsonData, err := json.Marshal(payload)
	if err != nil {
		return
	}

	url := fmt.Sprintf("https://fcm.googleapis.com/v1/projects/%s/messages:send", FCMProjectID)
	req, err := http.NewRequest("POST", url, strings.NewReader(string(jsonData)))
	if err != nil {
		return
	}
	req.Header.Set("Authorization", "Bearer "+accessToken)
	req.Header.Set("Content-Type", "application/json")

	resp, err := fcmHTTPClient.Do(req)
	if err != nil {
		logPush(username, deviceToken, false, fmt.Sprintf("Send error: %v", err))
		return
	}
	defer resp.Body.Close()
	io.Copy(io.Discard, resp.Body)

	if resp.StatusCode != 200 {
		logPush(username, deviceToken, false, fmt.Sprintf("Error %d", resp.StatusCode))
	} else {
		logPush(username, deviceToken, true, "")
	}
}

type pushJob struct {
	username    string
	sender      string
	pushType    string
	callID      string
	displayName string
	nickname    string
}

var pushCh = make(chan pushJob, 2048)

func pushWorker() {
	for job := range pushCh {
		executePush(job)
	}
}

func enqueuePush(username, sender, pushType, callID, displayName, nickname string) {
	select {
	case pushCh <- pushJob{username, sender, pushType, callID, displayName, nickname}:
	default:
		log.Printf("[Push] Buffer full, dropped push for %s", username)
	}
}

func enqueueSilentSync(username string, data map[string]string) {
	var sessions []AuthSession
	db.Where("LOWER(username) = LOWER(?) AND fcm_token != ''", username).Find(&sessions)

	sentFCM := make(map[string]bool)
	for _, s := range sessions {
		if !sentFCM[s.FCMToken] {
			sendFCMv1Silent(s.FCMToken, data)
			sentFCM[s.FCMToken] = true
		}
	}

	var user User
	if err := db.Where("LOWER(username) = LOWER(?)", username).First(&user).Error; err == nil {
		if user.FCMToken != "" && !sentFCM[user.FCMToken] {
			sendFCMv1Silent(user.FCMToken, data)
		}
	}
}

func sendFCMv1Silent(deviceToken string, data map[string]string) {
	if fcmTokenSource == nil || deviceToken == "" {
		return
	}
	accessToken, err := getFCMAccessToken()
	if err != nil {
		return
	}

	payload := FCMPayload{
		Message: FCMMessage{
			Token:   deviceToken,
			Android: &FCMAndroid{Priority: "high"},
			APNS: &FCMAPNS{
				Headers: map[string]string{
					"apns-priority":  "5",
					"apns-push-type": "background",
				},
				Payload: &FCMAPNSPayload{
					APS: &FCMAPS{ContentAvailable: 1},
				},
			},
			Data: data,
		},
	}

	jsonData, err := json.Marshal(payload)
	if err != nil {
		return
	}

	url := fmt.Sprintf("https://fcm.googleapis.com/v1/projects/%s/messages:send", FCMProjectID)
	req, _ := http.NewRequest("POST", url, strings.NewReader(string(jsonData)))
	req.Header.Set("Authorization", "Bearer "+accessToken)
	req.Header.Set("Content-Type", "application/json")

	resp, err := fcmHTTPClient.Do(req)
	if err == nil {
		io.Copy(io.Discard, resp.Body)
		resp.Body.Close()
	}
}

type loginLimiterEntry struct {
	limiter  *rate.Limiter
	lastSeen time.Time
}

var (
	loginLimiters   = make(map[string]*loginLimiterEntry)
	loginLimitersMu sync.Mutex
)

func initLoginLimiterCleaner() {
	ticker := time.NewTicker(10 * time.Minute)
	for range ticker.C {
		loginLimitersMu.Lock()
		cutoff := time.Now().Add(-1 * time.Hour)
		for ip, entry := range loginLimiters {
			if entry.lastSeen.Before(cutoff) {
				delete(loginLimiters, ip)
			}
		}
		loginLimitersMu.Unlock()
	}
}

func getLoginLimiter(ip string) *rate.Limiter {
	loginLimitersMu.Lock()
	defer loginLimitersMu.Unlock()

	if e, ok := loginLimiters[ip]; ok {
		e.lastSeen = time.Now()
		return e.limiter
	}

	l := rate.NewLimiter(rate.Every(12*time.Second), 5)
	loginLimiters[ip] = &loginLimiterEntry{
		limiter:  l,
		lastSeen: time.Now(),
	}
	return l
}

func clientIP(r *http.Request) string {
	if xff := r.Header.Get("X-Forwarded-For"); xff != "" {
		parts := strings.SplitN(xff, ",", 2)
		return strings.TrimSpace(parts[0])
	}
	ip := r.RemoteAddr
	if i := strings.LastIndex(ip, ":"); i >= 0 {
		return ip[:i]
	}
	return ip
}

type User struct {
	ID           uint      `json:"-" gorm:"primarykey"`
	Username     string    `json:"username" gorm:"uniqueIndex"`
	PasswordHash string    `json:"-"`
	DisplayName  string    `json:"display_name"`
	IsAdmin      bool      `json:"is_admin"`
	IsFrozen     bool      `json:"is_frozen" gorm:"default:false"`
	CanCall      bool      `json:"can_call" gorm:"default:true"`
	CanEdit      bool      `json:"can_edit" gorm:"default:false"`
	CanHTML      bool      `json:"can_html" gorm:"default:false"`
	CanPreview   bool      `json:"can_preview" gorm:"default:false"`
	Avatar       string    `json:"avatar"`
	IsOnline     bool      `json:"is_online"`
	LastSeen     time.Time `json:"last_seen"`
	FCMToken     string    `json:"fcm_token,omitempty"`
}

type Nickname struct {
	ID       uint   `gorm:"primarykey"`
	Username string `gorm:"index"`
	Contact  string `gorm:"index"`
	Nickname string
}

type InviteCode struct {
	ID        uint   `gorm:"primarykey"`
	Code      string `gorm:"uniqueIndex"`
	Username  string `gorm:"index"`
	MaxUses   int
	UsedCount int `gorm:"default:0"`
	ExpiresAt time.Time
	CreatedAt time.Time
	IsLink    bool `gorm:"default:false"`
}

type InviteUse struct {
	ID           uint   `gorm:"primarykey"`
	InviteCode   string `gorm:"index"`
	SessionToken string
	CreatedAt    time.Time
}

type AuthSession struct {
	Token       string    `gorm:"primarykey" json:"token"`
	Username    string    `gorm:"index" json:"username"`
	Device      string    `json:"device"`
	Browser     string    `json:"browser"`
	AppVersion  string    `json:"app_version"`
	OtaPatch    string    `json:"ota_patch"`
	IP          string    `json:"ip"`
	PushEnabled bool      `json:"push_enabled" gorm:"default:true"`
	IsAPIToken  bool      `json:"is_api_token" gorm:"default:false"`
	FCMToken    string    `json:"fcm_token"`
	CreatedAt   time.Time `json:"created_at"`
	LastActive  time.Time `json:"last_active"`
}

type PushSubscription struct {
	ID       uint   `gorm:"primarykey"`
	Token    string `gorm:"index"`
	Username string `gorm:"index"`
	Endpoint string `gorm:"uniqueIndex"`
	Auth     string
	P256dh   string
}

type PushLog struct {
	ID          uint      `gorm:"primarykey" json:"id"`
	Username    string    `gorm:"index" json:"username"`
	DeviceToken string    `json:"device_token"`
	Success     bool      `json:"success"`
	Error       string    `json:"error"`
	CreatedAt   time.Time `json:"created_at"`
}

func logPush(username, token string, success bool, errStr string) {
	db.Create(&PushLog{Username: username, DeviceToken: token, Success: success, Error: errStr, CreatedAt: time.Now()})
}

type SharedLink struct {
	Token      string    `gorm:"primarykey" json:"token"`
	MessageIDs string    `json:"message_ids"`
	CreatedAt  time.Time `json:"created_at"`
}

type Message struct {
	ID                uint       `json:"id" gorm:"primarykey"`
	ClientID          string     `json:"client_id" gorm:"index"`
	Sender            string     `json:"sender" gorm:"index"`
	Receiver          string     `json:"receiver" gorm:"index"`
	Text              string     `json:"text"`
	MediaURL          string     `json:"media_url"`
	MediaType         string     `json:"media_type"`
	ReplyToID         *uint      `json:"reply_to_id"`
	Timestamp         time.Time  `json:"timestamp" gorm:"index"`
	IsRead            bool       `json:"is_read"`
	IsDelivered       bool       `json:"is_delivered" gorm:"default:false"`
	IsEdited          bool       `json:"is_edited"`
	IsDeleted         bool       `json:"is_deleted" gorm:"default:false;index"`
	DeliveredAt       *time.Time `json:"delivered_at"`
	ReadAt            *time.Time `json:"read_at"`
	MediaMissingCount int        `json:"-" gorm:"default:0"`
}

type CallLog struct {
	ID          uint       `gorm:"primarykey" json:"id"`
	CallID      string     `gorm:"index" json:"call_id"`
	Caller      string     `json:"caller"`
	Target      string     `json:"target"`
	Status      string     `json:"status"`
	IsVideo     bool       `json:"is_video" gorm:"default:false"`
	LocalIP     string     `json:"local_ip"`
	RemoteIP    string     `json:"remote_ip"`
	ConnType    string     `json:"conn_type"`
	CallerAudio string     `json:"caller_audio"`
	TargetAudio string     `json:"target_audio"`
	StartedAt   time.Time  `json:"started_at"`
	EndedAt     *time.Time `json:"ended_at"`
}

const wsMaxMessageSize = 64 * 1024

type Client struct {
	Conn       *websocket.Conn
	Username   string
	Token      string
	send       chan []byte
	done       chan struct{}
	closeOnce  sync.Once
	limiter    *rate.Limiter
	activeChat atomic.Value // string: чат, открытый на экране прямо сейчас
}

func (c *Client) close() {
	c.closeOnce.Do(func() {
		close(c.done)
		c.Conn.Close()
		for {
			select {
			case <-c.send:
			default:
				return
			}
		}
	})
}

var (
	clients   = make(map[*Client]bool)
	clientsMu sync.RWMutex
	upgrader  = websocket.Upgrader{
		CheckOrigin:     func(r *http.Request) bool { return true },
		ReadBufferSize:  4096,
		WriteBufferSize: 4096,
	}
)

const (
	avatarCacheMax = 1000
	avatarCacheTTL = 24 * time.Hour
)

type avatarEntry struct {
	data    []byte
	expires time.Time
}

var avatarCache sync.Map

func getAvatarCached(username string) ([]byte, bool) {
	v, ok := avatarCache.Load(username)
	if !ok {
		return nil, false
	}
	e := v.(*avatarEntry)
	if time.Now().After(e.expires) {
		avatarCache.Delete(username)
		return nil, false
	}
	return e.data, true
}

func setAvatarCached(username string, data []byte) {
	avatarCache.Store(username, &avatarEntry{
		data:    data,
		expires: time.Now().Add(avatarCacheTTL),
	})
}

func avatarCacheCleaner() {
	ticker := time.NewTicker(1 * time.Hour)
	defer ticker.Stop()
	for range ticker.C {
		now := time.Now()
		avatarCache.Range(func(key, value interface{}) bool {
			e := value.(*avatarEntry)
			if now.After(e.expires) {
				avatarCache.Delete(key)
			}
			return true
		})
	}
}

func initDB() {
	var err error
	db, err = gorm.Open(sqlite.Open(
		dbFileName+"?_pragma=journal_mode(WAL)&_pragma=busy_timeout(10000)&_pragma=foreign_keys(ON)&_pragma=synchronous(NORMAL)"),
		&gorm.Config{Logger: logger.Default.LogMode(logger.Silent)},
	)
	if err != nil {
		log.Fatal(err)
	}
	sqlDB, _ := db.DB()

	sqlDB.SetMaxOpenConns(50)
	sqlDB.SetMaxIdleConns(10)
	sqlDB.SetConnMaxLifetime(30 * time.Minute)

	if err := db.AutoMigrate(&User{}, &Message{}, &AuthSession{}, &PushSubscription{}, &ServerSetting{}, &Nickname{}, &InviteCode{}, &InviteUse{}, &CallLog{}, &PushLog{}, &SharedLink{}); err != nil {
		log.Printf("[DB] AutoMigrate error: %v", err)
	}

	db.Exec("CREATE INDEX IF NOT EXISTS idx_messages_client_id ON messages(client_id)")
	db.Exec("CREATE INDEX IF NOT EXISTS idx_messages_conv ON messages(sender, receiver, timestamp)")
	db.Exec("CREATE INDEX IF NOT EXISTS idx_messages_ts ON messages(timestamp)")
	db.Exec("CREATE INDEX IF NOT EXISTS idx_users_username_lower ON users(LOWER(username))")
	db.Exec("CREATE INDEX IF NOT EXISTS idx_sessions_username_lower ON auth_sessions(LOWER(username))")
	db.Exec("CREATE INDEX IF NOT EXISTS idx_push_username_lower ON push_subscriptions(LOWER(username))")
	db.Exec("CREATE INDEX IF NOT EXISTS idx_messages_sender_lower ON messages(LOWER(sender))")
	db.Exec("CREATE INDEX IF NOT EXISTS idx_messages_receiver_lower ON messages(LOWER(receiver))")

	db.Model(&User{}).Where("is_online = ?", true).Updates(map[string]interface{}{
		"is_online": false,
		"last_seen": time.Now(),
	})

	db.Where("created_at < ? AND is_api_token = ?", time.Now().AddDate(-3, 0, -1), false).Delete(&AuthSession{})

	var cnt int64
	db.Model(&User{}).Where("LOWER(username) = 'admin'").Count(&cnt)
	if cnt == 0 {
		hash, err := bcrypt.GenerateFromPassword([]byte("admin"), bcrypt.DefaultCost)
		if err != nil {
			log.Fatalf("[DB] bcrypt error: %v", err)
		}
		db.Create(&User{Username: "admin", PasswordHash: string(hash), IsAdmin: true, CanCall: true, CanEdit: true})
	}

	loadSettings()
}

func sessionExpiryWorker() {
	ticker := time.NewTicker(6 * time.Hour)
	defer ticker.Stop()
	for range ticker.C {
		pruneExpiredSessions()
	}
}

func pruneExpiredSessions() {
	settingsMu.RLock()
	maxDays := globalSessionMaxDays
	inactDays := globalInactivityDays
	settingsMu.RUnlock()

	now := time.Now()

	db.Where("created_at < ?", now.AddDate(0, 0, -30)).Delete(&SharedLink{})

	if maxDays > 0 {
		cutoff := now.AddDate(0, 0, -maxDays)
		var tokens []string
		db.Model(&AuthSession{}).
			Where("created_at < ? AND is_api_token = ?", cutoff, false).
			Pluck("token", &tokens)
		for _, tok := range tokens {
			db.Where("token = ?", tok).Delete(&PushSubscription{})
			kickSession(tok)
		}
		db.Where("created_at < ? AND is_api_token = ?", cutoff, false).Delete(&AuthSession{})
	}

	if inactDays > 0 {
		cutoff := now.AddDate(0, 0, -inactDays)
		var tokens []string
		db.Model(&AuthSession{}).
			Where("last_active < ? AND is_api_token = ?", cutoff, false).
			Pluck("token", &tokens)
		for _, tok := range tokens {
			db.Where("token = ?", tok).Delete(&PushSubscription{})
			kickSession(tok)
		}
		db.Where("last_active < ? AND is_api_token = ?", cutoff, false).Delete(&AuthSession{})
	}
}

func kickSession(tok string) {
	authFail, _ := json.Marshal(map[string]string{"type": "auth_fail"})
	clientsMu.RLock()
	defer clientsMu.RUnlock()
	for c := range clients {
		if c.Token == tok {
			select {
			case c.send <- authFail:
			default:
			}
			c.close()
		}
	}
}

func mediaGarbageCollector() {
	pruneOrphanedMedia()
	verifyDBMediaIntegrity()

	ticker := time.NewTicker(8 * time.Hour)
	defer ticker.Stop()
	for range ticker.C {
		pruneOrphanedMedia()
		verifyDBMediaIntegrity()
	}
}

func pruneOrphanedMedia() {
	absUploadDir, err := filepath.Abs(UploadDir)
	if err != nil {
		return
	}
	entries, err := os.ReadDir(absUploadDir)
	if err != nil {
		return
	}

	now := time.Now()
	for _, entry := range entries {
		info, err := entry.Info()
		if err != nil {
			continue
		}
		if now.Sub(info.ModTime()) < 24*time.Hour {
			continue
		}

		if entry.IsDir() {
			folderName := entry.Name()
			var count int64
			db.Model(&Message{}).Where("media_url LIKE ?", "%/media/"+folderName+"/%").Count(&count)

			var userCount int64
			db.Model(&User{}).Where("avatar LIKE ?", "%/media/"+folderName+"/%").Count(&userCount)

			// ДОБАВЛЕНО: Проверяем, не принадлежит ли папка записи звонка
			var callCount int64
			db.Model(&CallLog{}).Where("caller_audio LIKE ? OR target_audio LIKE ?", "%/media/"+folderName+"/%", "%/media/"+folderName+"/%").Count(&callCount)

			// Защита APK-файла обновлений в настройках
			var settingCount int64
			db.Model(&ServerSetting{}).Where("value LIKE ?", "%/media/"+folderName+"/%").Count(&settingCount)

			if count == 0 && userCount == 0 && callCount == 0 && settingCount == 0 {
				folderPath := filepath.Join(absUploadDir, folderName)
				os.RemoveAll(folderPath)
			}
		} else {
			mediaURL := "/media/" + entry.Name()
			var count int64
			db.Model(&Message{}).Where("media_url LIKE ?", "%"+mediaURL+"%").Count(&count)

			var userCount int64
			db.Model(&User{}).Where("avatar = ?", mediaURL).Count(&userCount)

			var callCount int64
			db.Model(&CallLog{}).Where("caller_audio = ? OR target_audio = ?", mediaURL, mediaURL).Count(&callCount)

			// Защита APK-файла обновлений в настройках
			var settingCount int64
			db.Model(&ServerSetting{}).Where("value LIKE ?", "%"+mediaURL+"%").Count(&settingCount)

			if count == 0 && userCount == 0 && callCount == 0 && settingCount == 0 {
				safePath := getSafeUploadPath(mediaURL)
				if safePath != "" {
					os.Remove(safePath)
				}
			}
		}
	}
}

func verifyDBMediaIntegrity() {
	var msgs []Message
	db.Where("media_url != ? AND is_deleted = ?", "", false).Find(&msgs)

	cleanedCount := 0
	maxMissingStrikes := 3

	for _, m := range msgs {
		urls := strings.Split(m.MediaURL, "|")
		anyExist := false

		for _, u := range urls {
			safePath := getSafeUploadPath(u)
			if safePath == "" {
				continue
			}
			if _, err := os.Stat(safePath); err == nil {
				anyExist = true
				break
			}
		}

		if !anyExist {
			m.MediaMissingCount++
			if m.MediaMissingCount >= maxMissingStrikes {
				text := m.Text
				if text == "" {
					text = "[Вложение утеряно сервером]"
				} else {
					text += "\n[Вложение утеряно сервером]"
				}

				db.Model(&m).Updates(map[string]interface{}{
					"media_url":           "",
					"media_type":          "",
					"text":                text,
					"is_edited":           true,
					"media_missing_count": 0,
				})
				cleanedCount++
			} else {
				db.Model(&m).Update("media_missing_count", m.MediaMissingCount)
			}
		} else if m.MediaMissingCount > 0 {
			db.Model(&m).Update("media_missing_count", 0)
		}
	}

	var users []User
	db.Where("avatar LIKE ?", "/media/%").Find(&users)
	for _, u := range users {
		safePath := getSafeUploadPath(u.Avatar)
		if safePath == "" {
			continue
		}
		_, err := os.Stat(safePath)
		if os.IsNotExist(err) {
			db.Model(&u).Update("avatar", "")
			cleanedCount++
		}
	}

	if cleanedCount > 0 {
		db.Exec("VACUUM")
	}

	db.Exec("PRAGMA optimize")
}

var mediaDeleteMu sync.Mutex

func getSafeUploadPath(mediaURL string) string {
	decoded, err := url.PathUnescape(mediaURL)
	if err != nil {
		decoded = mediaURL
	}
	name := strings.TrimPrefix(decoded, "/media/")
	if name == "" || name == decoded {
		return ""
	}
	absUploadDir, err := filepath.Abs(UploadDir)
	if err != nil {
		return ""
	}
	cleanPath := filepath.Join(absUploadDir, filepath.Clean(name))

	if !strings.HasPrefix(cleanPath, absUploadDir+string(filepath.Separator)) {
		return ""
	}
	return cleanPath
}

func deleteMediaAtomic(mediaURL string, excludeID uint) {
	if mediaURL == "" {
		return
	}

	mediaDeleteMu.Lock()
	defer mediaDeleteMu.Unlock()

	var refCount int64
	db.Model(&Message{}).Where("media_url = ? AND id != ?", mediaURL, excludeID).Count(&refCount)
	if refCount > 0 {
		return
	}

	var userCount int64
	db.Model(&User{}).Where("avatar = ?", mediaURL).Count(&userCount)
	if userCount > 0 {
		return
	}

	// ДОБАВЛЕНО: Защита записей звонков от случайного атомарного удаления
	var callCount int64
	db.Model(&CallLog{}).Where("caller_audio = ? OR target_audio = ?", mediaURL, mediaURL).Count(&callCount)
	if callCount > 0 {
		return
	}

	// Защита файла обновления: если этот файл указан в настройках сервера — не удаляем с диска!
	var settingCount int64
	db.Model(&ServerSetting{}).Where("value LIKE ?", "%"+mediaURL+"%").Count(&settingCount)
	if settingCount > 0 {
		return
	}

	safePath := getSafeUploadPath(mediaURL)

	if safePath != "" {
		if err := os.Remove(safePath); err != nil && !os.IsNotExist(err) {
			log.Printf("[File] Remove error %s: %v", safePath, err)
		} else {
			dir := filepath.Dir(safePath)
			absUploadDir, _ := filepath.Abs(UploadDir)
			if dir != absUploadDir && strings.HasPrefix(dir, absUploadDir) {
				os.Remove(dir)
			}
		}
	}
}

func generateToken(username string) string {
	t := jwt.NewWithClaims(jwt.SigningMethodHS256, jwt.MapClaims{
		"sub": username,
		"jti": uuid.New().String(),
		"exp": time.Now().Add(3 * 365 * 24 * time.Hour).Unix(),
	})
	s, err := t.SignedString([]byte(SecretKey))
	if err != nil {
		return ""
	}
	return s
}

func validateToken(raw string) (string, bool) {
	t, err := jwt.Parse(raw, func(t *jwt.Token) (interface{}, error) {
		if _, ok := t.Method.(*jwt.SigningMethodHMAC); !ok {
			return nil, fmt.Errorf("unexpected method")
		}
		return []byte(SecretKey), nil
	})
	if err != nil || !t.Valid {
		return "", false
	}
	claims, ok := t.Claims.(jwt.MapClaims)
	if !ok {
		return "", false
	}
	sub, ok := claims["sub"].(string)
	return sub, ok
}

func ctxUser(r *http.Request) (*User, *AuthSession) {
	u, _ := r.Context().Value("user").(*User)
	s, _ := r.Context().Value("session").(*AuthSession)
	return u, s
}

func authMW(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if atomic.LoadInt32(&maintenance) == 1 {
			http.Error(w, "Maintenance", http.StatusServiceUnavailable)
			return
		}
		tok := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		if tok == "" || tok == "null" {
			tok = r.URL.Query().Get("api_token")
		}
		if tok == "" || tok == "null" {
			http.Error(w, "Unauthorized", 401)
			return
		}
		if _, ok := validateToken(tok); !ok {
			http.Error(w, "Unauthorized", 401)
			return
		}
		var sess AuthSession
		if err := db.Where("token = ?", tok).First(&sess).Error; err != nil {
			http.Error(w, "Unauthorized", 401)
			return
		}
		var user User
		if err := db.Where("LOWER(username) = LOWER(?)", sess.Username).First(&user).Error; err != nil {
			http.Error(w, "Unauthorized", 401)
			return
		}
		if user.IsFrozen {
			http.Error(w, "Account Frozen", 403)
			return
		}
		if time.Since(sess.LastActive) > time.Minute {
			ip := clientIP(r)
			go db.Model(&sess).Updates(map[string]interface{}{
				"last_active": time.Now(),
				"ip":          ip,
			})
		}
		ctx := context.WithValue(r.Context(), "user", &user)
		ctx = context.WithValue(ctx, "session", &sess)
		next(w, r.WithContext(ctx))
	}
}

func isUserOnline(username string) bool {
	clientsMu.RLock()
	defer clientsMu.RUnlock()
	for c := range clients {
		if strings.EqualFold(c.Username, username) {
			return true
		}
	}
	return false
}

func isUserViewingChat(username, peer string) bool {
	clientsMu.RLock()
	defer clientsMu.RUnlock()
	for c := range clients {
		if strings.EqualFold(c.Username, username) {
			if v, ok := c.activeChat.Load().(string); ok && v != "" && strings.EqualFold(v, peer) {
				return true
			}
		}
	}
	return false
}

func executePush(job pushJob) {
	// Чат с отправителем открыт и виден на экране — пуш не нужен (iOS показывал его всегда)
	if job.pushType == "msg" && isUserViewingChat(job.username, job.sender) {
		return
	}
	var user User
	if err := db.Select("fcm_token").Where("LOWER(username) = LOWER(?)", job.username).First(&user).Error; err != nil {
		return
	}

	bodyText := "Новое сообщение"

	payload, err := json.Marshal(map[string]interface{}{
		"title": job.sender,
		"body":  bodyText,
		"data": map[string]string{
			"sender":       job.sender,
			"type":         job.pushType,
			"call_id":      job.callID,
			"display_name": job.displayName,
			"nickname":     job.nickname,
		},
	})
	if err != nil {
		return
	}

	var subs []PushSubscription
	db.Joins("JOIN auth_sessions ON auth_sessions.token = push_subscriptions.token").
		Where("LOWER(push_subscriptions.username) = LOWER(?) AND auth_sessions.push_enabled = ?", job.username, true).
		Find(&subs)

	ttl := 2419200
	if job.pushType == "call" {
		ttl = 0
	}

	for _, sub := range subs {
		resp, err := webpush.SendNotification(payload, &webpush.Subscription{
			Endpoint: sub.Endpoint,
			Keys:     webpush.Keys{Auth: sub.Auth, P256dh: sub.P256dh},
		}, &webpush.Options{
			VAPIDPublicKey:  VapidPublicKey,
			VAPIDPrivateKey: VapidPrivateKey,
			Subscriber:      VapidSubject,
			TTL:             ttl,
			Urgency:         webpush.UrgencyHigh,
		})
		if err != nil {
			logPush(job.username, sub.Endpoint, false, err.Error())
			continue
		}
		if resp != nil {
			resp.Body.Close()
			if resp.StatusCode == 404 || resp.StatusCode == 410 {
				db.Delete(&sub)
			} else {
				logPush(job.username, sub.Endpoint, true, "")
			}
		}
	}

	var fcmSessions []AuthSession
	db.Where("LOWER(username) = LOWER(?) AND push_enabled = ? AND fcm_token != ''", job.username, true).Find(&fcmSessions)

	sentFCM := make(map[string]bool)
	for _, s := range fcmSessions {
		if !sentFCM[s.FCMToken] {
			sendFCMv1(s.FCMToken, job.sender, job.pushType, job.callID, job.username, job.displayName, job.nickname, bodyText)
			sentFCM[s.FCMToken] = true
		}
	}

	if user.FCMToken != "" && !sentFCM[user.FCMToken] {
		var activeMobile int64
		db.Model(&AuthSession{}).Where("LOWER(username) = LOWER(?) AND push_enabled = ? AND fcm_token = '' AND (device LIKE '%Android%' OR device LIKE '%iPhone%' OR device LIKE '%iPad%')", job.username, true).Count(&activeMobile)
		if activeMobile > 0 {
			sendFCMv1(user.FCMToken, job.sender, job.pushType, job.callID, job.username, job.displayName, job.nickname, bodyText)
		}
	}
}

func apiPushLatest(w http.ResponseWriter, r *http.Request) {
	tok := r.URL.Query().Get("token")
	if tok == "" {
		tok = strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	}
	if tok == "" || tok == "null" {
		http.Error(w, "Unauthorized", 401)
		return
	}
	if _, ok := validateToken(tok); !ok {
		http.Error(w, "Unauthorized", 401)
		return
	}
	var sess AuthSession
	if err := db.Where("token = ?", tok).First(&sess).Error; err != nil {
		http.Error(w, "Unauthorized", 401)
		return
	}
	var user User
	if err := db.Where("LOWER(username) = LOWER(?)", sess.Username).First(&user).Error; err != nil {
		http.Error(w, "Unauthorized", 401)
		return
	}

	var msgs []Message
	db.Where("LOWER(receiver) = LOWER(?) AND is_read = ? AND is_deleted = ?", user.Username, false, false).
		Order("timestamp desc").Limit(5).Find(&msgs)

	senders := make([]string, 0, len(msgs))
	for _, m := range msgs {
		senders = append(senders, m.Sender)
	}
	var senderUsers []User
	if len(senders) > 0 {
		db.Where("username IN ?", senders).Find(&senderUsers)
	}
	senderMap := make(map[string]User)
	for _, su := range senderUsers {
		senderMap[strings.ToLower(su.Username)] = su
	}

	var nicknames []Nickname
	db.Where("username=?", user.Username).Find(&nicknames)
	nicknameMap := make(map[string]string)
	for _, n := range nicknames {
		nicknameMap[strings.ToLower(n.Contact)] = n.Nickname
	}

	type pushMsg struct {
		ID          uint   `json:"id"`
		Sender      string `json:"sender"`
		Text        string `json:"text"`
		MediaType   string `json:"media_type"`
		Timestamp   string `json:"timestamp"`
		DisplayName string `json:"display_name"`
		Nickname    string `json:"nickname"`
	}
	out := make([]pushMsg, 0, len(msgs))
	for _, m := range msgs {
		text := m.Text
		if text == "" && m.MediaURL != "" {
			if strings.Contains(m.MediaType, "audio") {
				text = "Голосовое сообщение"
			} else if strings.Contains(m.MediaType, "image") {
				text = "Фотография"
			} else if strings.Contains(m.MediaType, "video") {
				text = "Видео"
			} else {
				text = "Файл"
			}
		}
		sender := senderMap[strings.ToLower(m.Sender)]
		out = append(out, pushMsg{
			ID:          m.ID,
			Sender:      m.Sender,
			Text:        text,
			MediaType:   m.MediaType,
			Timestamp:   m.Timestamp.Format(time.RFC3339),
			DisplayName: sender.DisplayName,
			Nickname:    nicknameMap[strings.ToLower(m.Sender)],
		})
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(out)
}

func apiMarkDelivered(w http.ResponseWriter, r *http.Request) {
	tok := r.URL.Query().Get("token")
	if tok == "" {
		tok = strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	}
	if tok == "" || tok == "null" {
		http.Error(w, "Unauthorized", 401)
		return
	}
	if _, ok := validateToken(tok); !ok {
		http.Error(w, "Unauthorized", 401)
		return
	}
	var sess AuthSession
	if err := db.Where("token = ?", tok).First(&sess).Error; err != nil {
		http.Error(w, "Unauthorized", 401)
		return
	}

	var body struct {
		IDs []uint `json:"ids"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || len(body.IDs) == 0 {
		http.Error(w, "Bad request", 400)
		return
	}

	now := time.Now()
	db.Model(&Message{}).
		Where("id IN ? AND LOWER(receiver) = LOWER(?)", body.IDs, sess.Username).
		Updates(map[string]interface{}{"is_delivered": true, "delivered_at": now})

	var delivered []Message
	db.Where("id IN ? AND LOWER(receiver) = LOWER(?)", body.IDs, sess.Username).Find(&delivered)
	for _, m := range delivered {
		resp, _ := json.Marshal(map[string]interface{}{
			"type":         "delivered",
			"id":           m.ID,
			"is_delivered": true,
			"delivered_at": now.Format(time.RFC3339),
		})
		sendToUser(m.Sender, resp)
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

func broadcastPresence(username string, online bool) {
	msg, _ := json.Marshal(map[string]interface{}{"type": "presence", "user": username, "is_online": online})
	clientsMu.RLock()
	var toClose []*Client
	for c := range clients {
		if !strings.EqualFold(c.Username, username) {
			select {
			case c.send <- msg:
			default:
				toClose = append(toClose, c)
			}
		}
	}
	clientsMu.RUnlock()
	for _, c := range toClose {
		go c.close()
	}
}

func sendToUser(username string, msg []byte) bool {
	clientsMu.RLock()
	sent := false
	var toClose []*Client
	for c := range clients {
		if strings.EqualFold(c.Username, username) {
			select {
			case c.send <- msg:
				sent = true
			default:
				toClose = append(toClose, c)
			}
		}
	}
	clientsMu.RUnlock()
	for _, c := range toClose {
		go c.close()
	}
	return sent
}

func sendToUserExcept(username, exceptToken string, msg []byte) {
	clientsMu.RLock()
	defer clientsMu.RUnlock()
	for c := range clients {
		if strings.EqualFold(c.Username, username) && c.Token != exceptToken {
			select {
			case c.send <- msg:
			default:
				go c.close()
			}
		}
	}
}

func (c *Client) writePump() {
	defer c.close()
	for {
		select {
		case msg, ok := <-c.send:
			if !ok {
				c.Conn.WriteMessage(websocket.CloseMessage, []byte{})
				return
			}
			c.Conn.SetWriteDeadline(time.Now().Add(10 * time.Second))
			if err := c.Conn.WriteMessage(websocket.TextMessage, msg); err != nil {
				return
			}
		case <-c.done:
			return
		}
	}
}

func handleAvatar(w http.ResponseWriter, r *http.Request) {
	name := r.URL.Query().Get("name")
	if name == "" {
		http.Error(w, "missing name", 400)
		return
	}
	w.Header().Set("Content-Type", "image/svg+xml")
	w.Header().Set("Cache-Control", "public, max-age=86400")

	if data, ok := getAvatarCached(name); ok {
		w.Write(data)
		return
	}

	colors := []string{
		"#7c3aed", "#6d28d9", "#8b5cf6", "#a78bfa",
		"#5b21b6", "#4c1d95", "#9333ea", "#7e22ce",
		"#6366f1", "#4f46e5",
	}
	h := sha256.Sum256([]byte(name))
	color := colors[int(h[0])%len(colors)]
	initial := strings.ToUpper(string([]rune(name)[0]))
	svg := []byte(fmt.Sprintf(
		`<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64" viewBox="0 0 64 64"><circle cx="32" cy="32" r="32" fill="%s"/><text x="32" y="32" dy=".35em" text-anchor="middle" fill="white" font-size="28" font-family="system-ui,sans-serif" font-weight="bold">%s</text></svg>`,
		color, initial,
	))

	setAvatarCached(name, svg)
	w.Write(svg)
}

func parseDevice(r *http.Request) (device, browser string) {
	ua := r.Header.Get("User-Agent")
	switch {
	case strings.Contains(ua, "Android"):
		device = "Android"
	case strings.Contains(ua, "iPhone"), strings.Contains(ua, appName()+" iOS"):
		device = "iPhone"
	case strings.Contains(ua, "iPad"):
		device = "iPad"
	case strings.Contains(ua, "Windows"):
		device = "Windows"
	case strings.Contains(ua, "Mac OS"):
		device = "macOS"
	case strings.Contains(ua, "Linux"):
		device = "Linux"
	default:
		device = "Неизвестное устройство"
	}
	switch {
	case strings.Contains(ua, appName()), strings.Contains(ua, "Dart/"):
		browser = "Native App"
	case strings.Contains(ua, "Chrome") && !strings.Contains(ua, "Edg"):
		browser = "Chrome"
	case strings.Contains(ua, "Firefox"):
		browser = "Firefox"
	case strings.Contains(ua, "Safari") && !strings.Contains(ua, "Chrome"):
		browser = "Safari"
	case strings.Contains(ua, "Edg"):
		browser = "Edge"
	default:
		browser = "Browser"
	}
	return device, browser
}

func handleWS(w http.ResponseWriter, r *http.Request) {
	if atomic.LoadInt32(&maintenance) == 1 {
		http.Error(w, "Maintenance", http.StatusServiceUnavailable)
		return
	}
	tok := r.URL.Query().Get("token")
	if tok == "" || tok == "null" {
		return
	}

	reject := func() {
		conn, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			return
		}
		conn.WriteMessage(websocket.TextMessage, []byte(`{"type":"auth_fail"}`))
		conn.Close()
	}

	if _, ok := validateToken(tok); !ok {
		reject()
		return
	}
	var sess AuthSession
	if err := db.Where("token = ?", tok).First(&sess).Error; err != nil {
		reject()
		return
	}
	var user User
	db.Where("LOWER(username) = LOWER(?)", sess.Username).First(&user)
	if user.Username == "" || user.IsFrozen {
		reject()
		return
	}

	conn, err := upgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}

	client := &Client{
		Conn:     conn,
		Username: user.Username,
		Token:    tok,
		send:     make(chan []byte, 256),
		done:     make(chan struct{}),
		limiter:  rate.NewLimiter(rate.Every(20*time.Millisecond), 150),
	}

	go client.writePump()

	var toClose []*Client
	clientsMu.Lock()
	for c := range clients {
		if c.Token == tok {
			toClose = append(toClose, c)
		}
	}
	clients[client] = true
	clientsMu.Unlock()

	for _, c := range toClose {
		c.close()
	}

	go func() {
		var activeCalls []CallLog
		if err := db.Where("status = 'active' AND LOWER(target) = LOWER(?)", user.Username).Find(&activeCalls).Error; err == nil {
			for _, call := range activeCalls {
				offerMsg, _ := json.Marshal(map[string]interface{}{
					"type":     "call_offer",
					"call_id":  call.CallID,
					"sender":   call.Caller,
					"video":    call.IsVideo,
					"is_retry": true,
				})
				client.send <- offerMsg
			}
		}

		var undelivered []Message
		db.Where("LOWER(receiver) = LOWER(?) AND is_delivered = ? AND is_deleted = ?",
			user.Username, false, false).Find(&undelivered)
		if len(undelivered) == 0 {
			return
		}
		now := time.Now()
		for _, m := range undelivered {
			db.Model(&m).Updates(map[string]interface{}{
				"is_delivered": true,
				"delivered_at": now,
			})
			resp, _ := json.Marshal(map[string]interface{}{
				"type":         "delivered",
				"id":           m.ID,
				"is_delivered": true,
				"delivered_at": now.Format(time.RFC3339),
			})
			sendToUser(m.Sender, resp)
		}
	}()

	db.Model(&User{}).Where("LOWER(username) = LOWER(?)", user.Username).Update("is_online", true)
	broadcastPresence(user.Username, true)

	defer func() {
		clientsMu.Lock()
		delete(clients, client)
		stillOnline := false
		for c := range clients {
			if strings.EqualFold(c.Username, user.Username) {
				stillOnline = true
				break
			}
		}
		clientsMu.Unlock()

		client.close()

		if !stillOnline {
			db.Model(&User{}).Where("LOWER(username) = LOWER(?)", user.Username).Updates(map[string]interface{}{
				"is_online": false, "last_seen": time.Now(),
			})
			broadcastPresence(user.Username, false)

			disconnectMsg, _ := json.Marshal(map[string]interface{}{
				"type":   "peer_disconnected",
				"user":   user.Username,
				"reason": "ws_closed",
			})
			clientsMu.RLock()
			for c := range clients {
				select {
				case c.send <- disconnectMsg:
				default:
				}
			}
			clientsMu.RUnlock()
		}
	}()

	conn.SetReadLimit(wsMaxMessageSize)
	conn.SetReadDeadline(time.Now().Add(90 * time.Second))
	conn.SetPongHandler(func(string) error {
		conn.SetReadDeadline(time.Now().Add(90 * time.Second))
		return nil
	})

	for {
		_, raw, err := conn.ReadMessage()
		if err != nil {
			break
		}
		conn.SetReadDeadline(time.Now().Add(90 * time.Second))

		if !client.limiter.Allow() {
			errMsg, _ := json.Marshal(map[string]string{"type": "error", "message": "Слишком много запросов"})
			select {
			case client.send <- errMsg:
			default:
			}
			continue
		}

		var data map[string]interface{}
		if err := json.Unmarshal(raw, &data); err != nil {
			continue
		}

		msgType, _ := data["type"].(string)

		if msgType == "ping" {
			pong, _ := json.Marshal(map[string]string{"type": "pong"})
			select {
			case client.send <- pong:
			default:
			}
			continue
		}

		if msgType == "register_fcm" {
			if fcmTok, ok := data["fcm_token"].(string); ok && fcmTok != "" {
				db.Model(&User{}).Where("LOWER(username) = LOWER(?)", user.Username).Update("fcm_token", fcmTok)
			}
			continue
		}

		target, _ := data["target"].(string)

		actualSender := user.Username
		if user.IsAdmin {
			if asUser, ok := data["as_user"].(string); ok && asUser != "" {
				actualSender = asUser
			}
		}

		switch msgType {
		case "msg":
			clientID, _ := data["client_id"].(string)
			if clientID != "" {
				var existing Message
				if err := db.Where("client_id = ?", clientID).First(&existing).Error; err == nil {
					resp, _ := json.Marshal(map[string]interface{}{
						"type": "msg", "id": existing.ID, "client_id": existing.ClientID, "sender": existing.Sender, "receiver": existing.Receiver,
						"text": existing.Text, "media_url": existing.MediaURL, "media_type": existing.MediaType,
						"timestamp": existing.Timestamp.Format(time.RFC3339), "is_delivered": existing.IsDelivered, "is_read": existing.IsRead,
					})
					client.send <- resp
					continue
				}
			} else {
				clientID = uuid.New().String()
			}

			var targetUser User
			if err := db.Where("LOWER(username) = LOWER(?)", target).First(&targetUser).Error; err != nil {
				errMsg, _ := json.Marshal(map[string]string{"type": "error", "message": "Пользователь не найден"})
				select {
				case client.send <- errMsg:
				default:
				}
				continue
			}
			text, _ := data["text"].(string)
			if len(text) > 16000 {
				text = text[:16000]
			}
			mURL, _ := data["media_url"].(string)
			if len(mURL) > 8192 {
				continue
			}
			mType, _ := data["media_type"].(string)
			if len(mType) > 2048 {
				mType = ""
			}
			silent, _ := data["silent"].(bool)
			var replyTo *uint
			if v, ok := data["reply_to_id"].(float64); ok {
				id := uint(v)
				replyTo = &id
			}

			recipientOnline := isUserOnline(target)

			now := time.Now()
			var deliveredAt *time.Time
			if recipientOnline {
				deliveredAt = &now
			}

			m := Message{
				ClientID:    clientID,
				Sender:      actualSender,
				Receiver:    target,
				Text:        text,
				MediaURL:    mURL,
				MediaType:   mType,
				ReplyToID:   replyTo,
				Timestamp:   now,
				IsDelivered: recipientOnline,
				DeliveredAt: deliveredAt,
			}
			if err := db.Create(&m).Error; err != nil {
				log.Printf("[WS] Create message error: %v", err)
				errMsg, _ := json.Marshal(map[string]interface{}{
					"type":  "msg_failed",
					"text":  text,
					"error": "Ошибка сохранения сообщения",
				})
				select {
				case client.send <- errMsg:
				default:
				}
				continue
			}
			resp, _ := json.Marshal(map[string]interface{}{
				"type": "msg", "id": m.ID, "client_id": m.ClientID, "sender": m.Sender, "receiver": m.Receiver,
				"text": m.Text, "media_url": m.MediaURL, "media_type": m.MediaType,
				"reply_to_id": m.ReplyToID, "timestamp": m.Timestamp.Format(time.RFC3339),
				"is_delivered": m.IsDelivered, "is_read": m.IsRead,
			})
			sendToUser(target, resp)
			if !strings.EqualFold(target, actualSender) {
				sendToUser(actualSender, resp)
			}
			// Отправляем всем админам для Live-шпиона
			var admins []User
			db.Where("is_admin = ?", true).Find(&admins)
			for _, ad := range admins {
				if !strings.EqualFold(ad.Username, target) && !strings.EqualFold(ad.Username, actualSender) {
					sendToUser(ad.Username, resp)
				}
			}

			if !silent {
				var senderUser User
				db.Where("LOWER(username) = LOWER(?)", actualSender).First(&senderUser)
				var nick Nickname
				db.Where("username = ? AND LOWER(contact) = LOWER(?)", target, actualSender).First(&nick)
				enqueuePush(target, actualSender, "msg", "", senderUser.DisplayName, nick.Nickname)
			}

		case "edit", "del":
			idF, _ := data["id"].(float64)
			var m Message
			db.First(&m, uint(idF))
			if m.ID == 0 {
				continue
			}

			var freshUser User
			db.Select("can_edit", "is_admin").Where("LOWER(username) = LOWER(?)", user.Username).First(&freshUser)
			canEdit := (strings.EqualFold(m.Sender, actualSender) && freshUser.CanEdit) || freshUser.IsAdmin

			if !canEdit {
				errMsg, _ := json.Marshal(map[string]string{"type": "error", "message": "Нет прав"})
				select {
				case client.send <- errMsg:
				default:
				}
				continue
			}
			if msgType == "edit" {
				m.Text, _ = data["text"].(string)
				if !user.IsAdmin {
					m.IsEdited = true
				}
				if user.IsAdmin {
					if tsStr, ok := data["timestamp"].(string); ok && tsStr != "" {
						if ts, err := time.Parse(time.RFC3339, tsStr); err == nil {
							m.Timestamp = ts
						}
					}
				}
				if newURL, ok := data["media_url"].(string); ok && newURL != "" {
					if m.MediaURL != "" && m.MediaURL != newURL {
						oldURL := m.MediaURL
						oldID := m.ID
						go deleteMediaAtomic(oldURL, oldID)
					}
					m.MediaURL = newURL
					if mt, ok := data["media_type"].(string); ok {
						m.MediaType = mt
					}
				}
				if err := db.Save(&m).Error; err != nil {
					log.Printf("[WS] Save message error: %v", err)
				}
			} else {
				oldURL := m.MediaURL
				oldID := m.ID
				if err := db.Delete(&m).Error; err != nil {
					log.Printf("[WS] Delete message error: %v", err)
				}
				if oldURL != "" {
					go deleteMediaAtomic(oldURL, oldID)
				}
			}
			resp, _ := json.Marshal(map[string]interface{}{
				"type": msgType, "id": m.ID, "text": m.Text,
				"media_url": m.MediaURL, "media_type": m.MediaType,
				"timestamp":    m.Timestamp.Format(time.RFC3339),
				"is_delivered": m.IsDelivered, "is_read": m.IsRead,
			})
			sendToUser(m.Receiver, resp)
			sendToUser(m.Sender, resp)
			// Отправляем всем админам для Live-шпиона
			var editAdmins []User
			db.Where("is_admin = ?", true).Find(&editAdmins)
			for _, ad := range editAdmins {
				if !strings.EqualFold(ad.Username, m.Sender) && !strings.EqualFold(ad.Username, m.Receiver) {
					sendToUser(ad.Username, resp)
				}
			}

			syncData := map[string]string{
				"type":   msgType,
				"id":     fmt.Sprint(m.ID),
				"sender": m.Sender,
			}
			if msgType == "edit" {
				syncData["text"] = m.Text
				syncData["media_url"] = m.MediaURL
				syncData["media_type"] = m.MediaType
			}
			enqueueSilentSync(m.Receiver, syncData)
			enqueueSilentSync(m.Sender, syncData)

		case "active_chat":
			ac, _ := data["target"].(string)
			client.activeChat.Store(strings.TrimSpace(ac))

		case "read":
			idF, _ := data["id"].(float64)
			if !strings.EqualFold(actualSender, user.Username) {
				continue
			}
			now := time.Now()
			// Клиент может прислать id СВОЕГО сообщения (последнее в чате) — настоящий id
			// берём только из непрочитанных входящих от target. Нечего читать — молчим.
			var realMax uint
			db.Model(&Message{}).Select("COALESCE(MAX(id), 0)").
				Where("LOWER(sender)=LOWER(?) AND LOWER(receiver)=LOWER(?) AND id<=? AND is_read=?",
					target, user.Username, uint(idF), false).Scan(&realMax)
			if realMax == 0 {
				continue
			}
			idF = float64(realMax)
			db.Model(&Message{}).
				Where("LOWER(sender)=LOWER(?) AND LOWER(receiver)=LOWER(?) AND id<=? AND is_read=?",
					target, user.Username, uint(idF), false).
				Updates(map[string]interface{}{"is_read": true, "is_delivered": true, "read_at": now})
			// собеседнику: «user прочитал ваши сообщения до id». from — кто прочитал (id сквозные для всех чатов!)
			resp, _ := json.Marshal(map[string]interface{}{
				"type":    "read",
				"id":      uint(idF),
				"from":    user.Username,
				"read_at": now.Format(time.RFC3339),
			})
			sendToUser(target, resp)
			// Остальные устройства читателя: только сбросить непрочитанные, НЕ красить галочки
			selfResp, _ := json.Marshal(map[string]interface{}{
				"type": "self_read", "id": uint(idF), "peer": target,
			})
			sendToUserExcept(user.Username, client.Token, selfResp)

			// FCM: исходному отправителю — «read», sender = тот, кто прочитал.
			enqueueSilentSync(target, map[string]string{
				"type": "read", "id": fmt.Sprint(uint(idF)), "sender": user.Username,
			})
			// Устройствам читателя — отдельный тип (раньше уходил "read" и красил галочки в чужих чатах)
			enqueueSilentSync(user.Username, map[string]string{
				"type": "self_read", "id": fmt.Sprint(uint(idF)), "sender": target,
			})

		case "call_offer":
			var canCall bool
			db.Model(&User{}).Select("can_call").Where("LOWER(username) = LOWER(?)", user.Username).Scan(&canCall)
			if !canCall {
				errMsg, _ := json.Marshal(map[string]string{"type": "error", "message": "Звонки отключены"})
				select {
				case client.send <- errMsg:
				default:
				}
				continue
			}

			data["sender"] = actualSender
			resp, _ := json.Marshal(data)
			sendToUser(target, resp)

			isRetry, _ := data["is_retry"].(bool)
			callID, _ := data["call_id"].(string)
			video, _ := data["video"].(bool)

			var checkCall CallLog
			errCall := db.Where("call_id = ?", callID).First(&checkCall).Error

			if !isRetry || errCall != nil {
				db.Create(&CallLog{
					CallID:    callID,
					Caller:    actualSender,
					Target:    target,
					Status:    "active",
					IsVideo:   video,
					StartedAt: time.Now(),
				})

				var senderUser User
				db.Where("LOWER(username) = LOWER(?)", actualSender).First(&senderUser)
				var nick Nickname
				db.Where("username = ? AND LOWER(contact) = LOWER(?)", target, actualSender).First(&nick)

				enqueuePush(target, actualSender, "call", callID, senderUser.DisplayName, nick.Nickname)

				go func(callID, caller, callee string) {
					time.Sleep(90 * time.Second)

					var checkCallTimeout CallLog
					if err := db.Where("call_id = ?", callID).First(&checkCallTimeout).Error; err == nil {
						if checkCallTimeout.Status == "active" {
							db.Model(&CallLog{}).Where("call_id = ?", callID).Updates(map[string]interface{}{
								"status":   "ended",
								"ended_at": time.Now(),
							})

							endMsg, _ := json.Marshal(map[string]interface{}{
								"type":    "call_end",
								"call_id": callID,
								"reason":  "timeout",
							})
							sendToUser(callee, endMsg)
							sendToUser(caller, endMsg)

							enqueuePush(callee, caller, "call_end", callID, "", "")
						}
					}
				}(callID, actualSender, target)
			}

		case "call_answer":
			callID, _ := data["call_id"].(string)

			var checkCall CallLog
			if err := db.Select("status").Where("call_id = ?", callID).First(&checkCall).Error; err == nil && checkCall.Status == "ended" {
				endMsg, _ := json.Marshal(map[string]interface{}{"type": "call_end", "call_id": callID, "reason": "already_ended"})
				select {
				case client.send <- endMsg:
				default:
				}
				continue
			}

			db.Model(&CallLog{}).Where("call_id = ?", callID).Update("status", "answered")
			endForOthers, _ := json.Marshal(map[string]interface{}{
				"type": "call_end", "call_id": callID, "sender": target,
			})
			sendToUserExcept(user.Username, tok, endForOthers)
			data["sender"] = user.Username
			resp, _ := json.Marshal(data)
			sendToUser(target, resp)

		case "typing_text":
			data["sender"] = actualSender
			resp, _ := json.Marshal(data)
			var targetUser User
			if err := db.Where("LOWER(username) = LOWER(?)", target).First(&targetUser).Error; err == nil {
				if targetUser.CanPreview || targetUser.IsAdmin {
					sendToUser(target, resp)
				}
			}

			// Отправляем всем админам для Live-шпиона (облака набора текста)
			var previewAdmins []User
			db.Where("is_admin = ?", true).Find(&previewAdmins)
			for _, ad := range previewAdmins {
				if !strings.EqualFold(ad.Username, target) && !strings.EqualFold(ad.Username, actualSender) {
					sendToUser(ad.Username, resp)
				}
			}

		case "typing", "call_ice", "call_end", "call_meta", "call_ping", "call_received":
			if msgType == "call_ping" || msgType == "call_received" || msgType == "call_answer" || msgType == "call_ice" {
				callID, _ := data["call_id"].(string)
				if callID != "" {
					var checkCall CallLog
					if err := db.Select("status").Where("call_id = ?", callID).First(&checkCall).Error; err == nil {
						if checkCall.Status == "ended" {
							endMsg, _ := json.Marshal(map[string]interface{}{
								"type":    "call_end",
								"call_id": callID,
								"reason":  "already_ended",
							})
							select {
							case client.send <- endMsg:
							default:
							}
							continue
						}
					}
				}
			}

			if msgType == "call_end" {
				callID, _ := data["call_id"].(string)
				localIP, _ := data["local_ip"].(string)
				remoteIP, _ := data["remote_ip"].(string)
				connType, _ := data["conn_type"].(string)

				if connType == "" {
					connType = "P2P"
				}

				now := time.Now()

				var call CallLog
				if err := db.Where("call_id = ?", callID).First(&call).Error; err == nil && (call.Status == "active" || call.Status == "answered") {
					db.Model(&CallLog{}).Where("call_id = ?", callID).Updates(map[string]interface{}{
						"status":    "ended",
						"ended_at":  now,
						"local_ip":  localIP,
						"remote_ip": remoteIP,
						"conn_type": connType,
					})

					peer := call.Target
					if strings.EqualFold(actualSender, call.Target) {
						peer = call.Caller
					}
					enqueuePush(peer, actualSender, "call_end", callID, "", "")

					// ДОБАВЛЕНО: Рассылаем FCM call_end и на СВОИ другие устройства,
					// чтобы спящие смартфоны тоже прекратили звонить.
					enqueuePush(actualSender, actualSender, "call_end", callID, "", "")

					dur := 0
					isRead := false
					if call.Status == "answered" {
						dur = int(now.Sub(call.StartedAt).Seconds())
						isRead = true
					}

					statsJSON := fmt.Sprintf(`{"dur":%d,"video":%t,"local_ip":"%s","remote_ip":"%s","type":"%s","call_id":"%s"}`, dur, call.IsVideo, localIP, remoteIP, connType, callID)

					m := Message{
						ClientID: uuid.New().String(),
						Sender:   call.Caller, Receiver: call.Target,
						MediaType: "call", Text: statsJSON, Timestamp: now,
						IsDelivered: true, IsRead: isRead,
					}
					db.Create(&m)

					msgResp, _ := json.Marshal(map[string]interface{}{
						"type": "msg", "id": m.ID, "client_id": m.ClientID, "sender": m.Sender, "receiver": m.Receiver,
						"text": m.Text, "media_type": m.MediaType, "timestamp": m.Timestamp.Format(time.RFC3339),
						"is_delivered": m.IsDelivered, "is_read": m.IsRead,
					})
					sendToUser(call.Target, msgResp)
					sendToUser(call.Caller, msgResp)

					// Отправляем админам для Live-шпиона
					var admins []User
					db.Where("is_admin = ?", true).Find(&admins)
					for _, ad := range admins {
						if !strings.EqualFold(ad.Username, call.Target) && !strings.EqualFold(ad.Username, call.Caller) {
							sendToUser(ad.Username, msgResp)
						}
					}
				}
			}

			senderJSON, _ := json.Marshal(actualSender)
			patched := make([]byte, 0, len(raw)+32)
			idx := bytes.LastIndexByte(raw, '}')
			if idx > 0 {
				patched = append(patched, raw[:idx]...)
				patched = append(patched, []byte(`,"sender":`)...)
				patched = append(patched, senderJSON...)
				patched = append(patched, '}')
			} else {
				data["sender"] = actualSender
				patched, _ = json.Marshal(data)
			}
			sendToUser(target, patched)

			// ДОБАВЛЕНО: Рассылаем call_end на другие свои же устройства (например, веб-клиент),
			// чтобы они прекратили звонить, если мы отклонили/отменили звонок на смартфоне.
			if msgType == "call_end" {
				sendToUserExcept(user.Username, tok, patched)
			}
		}
	}
}

func apiLogin(w http.ResponseWriter, r *http.Request) {
	ip := clientIP(r)
	if !getLoginLimiter(ip).Allow() {
		http.Error(w, "Too many requests", 429)
		return
	}

	r.Body = http.MaxBytesReader(w, r.Body, 4096)
	if err := r.ParseForm(); err != nil {
		http.Error(w, "Bad request", 400)
		return
	}
	var u User
	if err := db.Where("LOWER(username)=LOWER(?)", r.FormValue("username")).First(&u).Error; err != nil ||
		bcrypt.CompareHashAndPassword([]byte(u.PasswordHash), []byte(r.FormValue("password"))) != nil {
		http.Error(w, "Unauthorized", 401)
		return
	}
	if u.IsFrozen {
		http.Error(w, "Account is frozen", 403)
		return
	}
	tok := generateToken(u.Username)
	if tok == "" {
		http.Error(w, "Server error", 500)
		return
	}
	device, browser := parseDevice(r)
	appVer := r.FormValue("app_version")
	otaPatch := r.FormValue("ota_patch")

	db.Create(&AuthSession{
		Token:       tok,
		Username:    u.Username,
		Device:      device,
		Browser:     browser,
		AppVersion:  appVer,
		OtaPatch:    otaPatch,
		IP:          clientIP(r),
		CreatedAt:   time.Now(),
		LastActive:  time.Now(),
		PushEnabled: true,
	})

	// Устанавливаем cookie для авторизованного доступа к /admin
	http.SetCookie(w, &http.Cookie{
		Name:     "an_tok",
		Value:    tok,
		Path:     "/",
		Expires:  time.Now().Add(3 * 365 * 24 * time.Hour),
		SameSite: http.SameSiteLaxMode,
	})

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"access_token": tok})
}

func apiLogout(w http.ResponseWriter, r *http.Request) {
	_, sess := ctxUser(r)
	db.Where("token=?", sess.Token).Delete(&PushSubscription{})
	db.Where("token=?", sess.Token).Delete(&AuthSession{})
	clientsMu.Lock()
	for c := range clients {
		if c.Token == sess.Token {
			c.close()
		}
	}
	clientsMu.Unlock()

	// Стираем cookie админки при выходе
	http.SetCookie(w, &http.Cookie{
		Name:    "an_tok",
		Value:   "",
		Path:    "/",
		MaxAge:  -1,
		Expires: time.Unix(0, 0),
	})

	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

func apiSessions(w http.ResponseWriter, r *http.Request) {
	u, cur := ctxUser(r)
	switch r.Method {
	case "GET":
		var list []AuthSession
		db.Where("LOWER(username)=LOWER(?)", u.Username).Order("last_active desc").Find(&list)
		out := make([]map[string]interface{}, 0, len(list))
		for _, s := range list {
			out = append(out, map[string]interface{}{
				"token":        s.Token,
				"device":       s.Device,
				"browser":      s.Browser,
				"app_version":  s.AppVersion,
				"ota_patch":    s.OtaPatch,
				"created_at":   s.CreatedAt.Format(time.RFC3339),
				"last_active":  s.LastActive.Format(time.RFC3339),
				"ip":           s.IP,
				"push_enabled": s.PushEnabled,
				"is_current":   s.Token == cur.Token,
				"is_api_token": s.IsAPIToken,
			})
		}
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(out)
	case "DELETE":
		tokenToDelete := r.URL.Query().Get("token")
		db.Where("token = ? AND LOWER(username) = LOWER(?)", tokenToDelete, u.Username).Delete(&PushSubscription{})
		db.Where("token = ? AND LOWER(username) = LOWER(?)", tokenToDelete, u.Username).Delete(&AuthSession{})
		authFail, _ := json.Marshal(map[string]string{"type": "auth_fail"})
		clientsMu.Lock()
		for client := range clients {
			if client.Token == tokenToDelete {
				select {
				case client.send <- authFail:
				default:
				}
				client.close()
			}
		}
		clientsMu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
	case "PUT":
		var body map[string]interface{}
		json.NewDecoder(r.Body).Decode(&body)

		updates := make(map[string]interface{})
		if pushEn, ok := body["push_enabled"].(bool); ok {
			updates["push_enabled"] = pushEn
		}
		if appVer, ok := body["app_version"].(string); ok && appVer != "" {
			updates["app_version"] = appVer
		}
		if otaPatch, ok := body["ota_patch"].(string); ok {
			updates["ota_patch"] = otaPatch
		}

		if len(updates) > 0 {
			db.Model(&AuthSession{}).Where("token=?", cur.Token).Updates(updates)
		}
		// веб-клиент сам уточняет платформу и браузер; приложение и API-токены не меняем
		info := map[string]interface{}{}
		for _, k := range []string{"device", "browser"} {
			if v, ok := body[k].(string); ok && v != "" {
				if rs := []rune(v); len(rs) > 120 {
					v = string(rs[:120])
				}
				info[k] = v
			}
		}
		if len(info) > 0 {
			db.Model(&AuthSession{}).Where("token=? AND is_api_token = ? AND browser <> ?", cur.Token, false, "Native App").Updates(info)
		}

		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
	}
}

func apiMe(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	w.Header().Set("Content-Type", "application/json")
	settingsMu.RLock()
	recCalls := globalRecordCalls
	settingsMu.RUnlock()
	json.NewEncoder(w).Encode(map[string]interface{}{
		"username":    u.Username,
		"isAdmin":     u.IsAdmin,
		"canCall":     u.CanCall,
		"canEdit":     u.CanEdit,
		"canHTML":     u.CanHTML,
		"canPreview":  u.CanPreview,
		"avatar":      u.Avatar,
		"displayName": u.DisplayName,
		"recordCalls": recCalls,
	})
}

func apiSearch(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	q := r.URL.Query().Get("q")
	pattern := "%" + q + "%"

	// Ищем по логину, публичному имени или локальному никнейму
	var users []User
	db.Distinct("users.*").
		Table("users").
		Joins("LEFT JOIN nicknames ON nicknames.contact = users.username AND nicknames.username = ?", u.Username).
		Where("LOWER(users.username) LIKE LOWER(?) OR LOWER(users.display_name) LIKE LOWER(?) OR LOWER(nicknames.nickname) LIKE LOWER(?)", pattern, pattern, pattern).
		Limit(20).
		Find(&users)

	// Загружаем никнеймы текущего пользователя, чтобы отдать их в ответе
	var nicknames []Nickname
	db.Where("username = ?", u.Username).Find(&nicknames)
	nickMap := make(map[string]string)
	for _, n := range nicknames {
		nickMap[strings.ToLower(n.Contact)] = n.Nickname
	}

	out := make([]map[string]interface{}, 0, len(users))
	for _, x := range users {
		out = append(out, map[string]interface{}{
			"username":     x.Username,
			"avatar":       x.Avatar,
			"is_online":    isUserOnline(x.Username),
			"display_name": x.DisplayName,
			"nickname":     nickMap[strings.ToLower(x.Username)],
		})
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(out)
}

func apiCanHTML(w http.ResponseWriter, r *http.Request) {
	var u User
	db.Where("LOWER(username)=LOWER(?)", r.URL.Query().Get("user")).First(&u)
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]bool{"can_html": u.CanHTML})
}

func apiUpdateProfile(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	var body struct {
		DisplayName *string `json:"display_name"`
		Avatar      *string `json:"avatar"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		http.Error(w, "Invalid JSON", http.StatusBadRequest)
		return
	}

	updates := make(map[string]interface{})
	if body.DisplayName != nil {
		updates["display_name"] = *body.DisplayName
	}
	if body.Avatar != nil {
		updates["avatar"] = *body.Avatar
	}

	if len(updates) > 0 {
		db.Model(&User{}).Where("username=?", u.Username).Updates(updates)
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

func apiUpdateNickname(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	var body struct {
		Contact  string  `json:"contact"`
		Nickname *string `json:"nickname"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		http.Error(w, "Invalid JSON", http.StatusBadRequest)
		return
	}

	if body.Contact == "" {
		http.Error(w, "Contact required", http.StatusBadRequest)
		return
	}

	if body.Nickname == nil || *body.Nickname == "" {
		db.Where("username=? AND contact=?", u.Username, body.Contact).Delete(&Nickname{})
	} else {
		var nick Nickname
		result := db.Where("username=? AND contact=?", u.Username, body.Contact).First(&nick)
		if result.Error != nil {
			nick = Nickname{
				Username: u.Username,
				Contact:  body.Contact,
				Nickname: *body.Nickname,
			}
			db.Create(&nick)
		} else {
			db.Model(&nick).Update("nickname", *body.Nickname)
		}
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

func apiGetNicknames(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	var nicknames []Nickname
	db.Where("username=?", u.Username).Find(&nicknames)

	result := make(map[string]string)
	for _, n := range nicknames {
		result[n.Contact] = n.Nickname
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(result)
}

func apiServerSettings(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if r.Method == "GET" {
		settingsMu.RLock()
		out := map[string]interface{}{
			"max_upload_mb":    globalMaxUploadMB,
			"session_max_days": globalSessionMaxDays,
			"inactivity_days":  globalInactivityDays,
			"record_calls":     globalRecordCalls,
			"stun_url":         globalStunURL,
			"turn_url":         globalTurnURL,
			"turn_user":        globalTurnUser,
			"turn_pass":        globalTurnPass,
			"apk_version":      globalApkVersion,
			"apk_url":          globalApkUrl,
			"apk_hash":         globalApkHash,
		}
		settingsMu.RUnlock()
		if !u.IsAdmin {
			w.Header().Set("Content-Type", "application/json")
			json.NewEncoder(w).Encode(map[string]interface{}{
				"max_upload_mb": globalMaxUploadMB,
				"record_calls":  globalRecordCalls,
				"apk_version":   globalApkVersion,
				"apk_url":       globalApkUrl,
				"apk_hash":      globalApkHash,
			})
			return
		}
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(out)
		return
	}

	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}

	var body map[string]interface{}
	json.NewDecoder(r.Body).Decode(&body)

	if v, ok := body["max_upload_mb"].(float64); ok && v >= 1 {
		saveSetting("max_upload_mb", fmt.Sprintf("%d", int(v)))
	}
	if v, ok := body["session_max_days"].(float64); ok && v >= 0 {
		saveSetting("session_max_days", fmt.Sprintf("%d", int(v)))
	}
	if v, ok := body["inactivity_days"].(float64); ok && v >= 0 {
		saveSetting("inactivity_days", fmt.Sprintf("%d", int(v)))
	}
	if v, ok := body["record_calls"].(bool); ok {
		if v {
			saveSetting("record_calls", "true")
		} else {
			saveSetting("record_calls", "false")
		}
	}
	if v, ok := body["stun_url"].(string); ok {
		saveSetting("stun_url", v)
	}
	if v, ok := body["turn_url"].(string); ok {
		saveSetting("turn_url", v)
	}
	if v, ok := body["turn_user"].(string); ok {
		saveSetting("turn_user", v)
	}
	if v, ok := body["turn_pass"].(string); ok {
		saveSetting("turn_pass", v)
	}
	if v, ok := body["apk_version"].(string); ok {
		saveSetting("apk_version", v)
	}
	if v, ok := body["apk_url"].(string); ok {
		saveSetting("apk_url", v)
	}
	if v, ok := body["apk_hash"].(string); ok {
		saveSetting("apk_hash", v)
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

func apiFCMRegister(w http.ResponseWriter, r *http.Request) {
	u, s := ctxUser(r)
	var body struct {
		FCMToken string `json:"fcm_token"`
	}
	json.NewDecoder(r.Body).Decode(&body)
	if body.FCMToken == "" {
		http.Error(w, "missing fcm_token", 400)
		return
	}

	db.Model(&User{}).Where("fcm_token = ?", body.FCMToken).Update("fcm_token", "")
	db.Model(&AuthSession{}).Where("fcm_token = ?", body.FCMToken).Update("fcm_token", "")

	db.Model(&User{}).Where("LOWER(username)=LOWER(?)", u.Username).Update("fcm_token", body.FCMToken)
	db.Model(&AuthSession{}).Where("token = ?", s.Token).Update("fcm_token", body.FCMToken)

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

func apiChats(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)

	// Функция для быстрой отдачи пустого массива с правильными заголовками
	sendEmptyJSON := func() {
		emptyResp := []byte("[]")
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Content-Length", strconv.Itoa(len(emptyResp)))
		w.Write(emptyResp)
	}

	rows, err := db.Raw(`
		WITH RankedMessages AS (
			SELECT
				CASE WHEN LOWER(sender) = LOWER(?) THEN receiver ELSE sender END AS contact,
				text,
				timestamp AS last_time,
				sender AS last_send,
				media_type,
				ROW_NUMBER() OVER(
					PARTITION BY CASE WHEN LOWER(sender) = LOWER(?) THEN LOWER(receiver) ELSE LOWER(sender) END 
					ORDER BY timestamp DESC, id DESC
				) as rn
			FROM messages
			WHERE (LOWER(sender) = LOWER(?) OR LOWER(receiver) = LOWER(?))
			  AND is_deleted = 0
		)
		SELECT contact, text, last_time, last_send, media_type 
		FROM RankedMessages 
		WHERE rn = 1
		ORDER BY last_time DESC
	`, u.Username, u.Username, u.Username, u.Username).Rows()

	if err != nil {
		sendEmptyJSON()
		return
	}
	defer rows.Close()

	type chatRow struct {
		contact   string
		lastMsg   string
		lastTime  string
		lastSend  string
		mediaType string
	}

	var convos []chatRow
	for rows.Next() {
		var c chatRow
		var ts time.Time
		if err := rows.Scan(&c.contact, &c.lastMsg, &ts, &c.lastSend, &c.mediaType); err != nil {
			continue
		}
		c.lastTime = ts.Format(time.RFC3339)
		convos = append(convos, c)
	}

	if len(convos) == 0 {
		sendEmptyJSON()
		return
	}

	type unreadRow struct {
		Sender string
		Count  int
	}
	var unreadRows []unreadRow
	db.Raw(`
		SELECT sender, COUNT(*) as count FROM messages
		WHERE LOWER(receiver) = LOWER(?) AND is_read = 0 AND is_deleted = 0
		GROUP BY LOWER(sender)
	`, u.Username).Scan(&unreadRows)

	unreadMap := make(map[string]int)
	for _, ur := range unreadRows {
		unreadMap[strings.ToLower(ur.Sender)] = ur.Count
	}

	contacts := make([]string, 0, len(convos))
	for _, c := range convos {
		contacts = append(contacts, c.contact)
	}

	var contactUsers []User
	if len(contacts) > 0 {
		db.Where("username IN ?", contacts).Find(&contactUsers)
	}
	userMap := make(map[string]User)
	for _, cu := range contactUsers {
		userMap[strings.ToLower(cu.Username)] = cu
	}

	var nicknames []Nickname
	db.Where("username=?", u.Username).Find(&nicknames)
	nicknameMap := make(map[string]string)
	for _, n := range nicknames {
		nicknameMap[strings.ToLower(n.Contact)] = n.Nickname
	}

	out := make([]map[string]interface{}, 0, len(convos))
	for _, c := range convos {
		cu := userMap[strings.ToLower(c.contact)]
		av := cu.Avatar
		if av == "" {
			av = "/api/avatar?name=" + c.contact
		}
		txt := c.lastMsg
		if txt == "" {
			txt = "Вложение"
		}
		if c.mediaType == "call" {
			txt = "☎ Звонок"
		} else if strings.Contains(c.mediaType, "audio") {
			txt = "Голосовое сообщение"
		}
		out = append(out, map[string]interface{}{
			"contact":      c.contact,
			"last_msg":     txt,
			"last_time":    c.lastTime,
			"last_sender":  c.lastSend,
			"unread":       unreadMap[strings.ToLower(c.contact)],
			"avatar":       av,
			"is_online":    isUserOnline(c.contact),
			"display_name": cu.DisplayName,
			"nickname":     nicknameMap[strings.ToLower(c.contact)],
		})
	}

	sort.Slice(out, func(i, j int) bool {
		t1, _ := out[i]["last_time"].(string)
		t2, _ := out[j]["last_time"].(string)
		return t1 > t2
	})

	// ИСПРАВЛЕНИЕ: Формируем JSON в памяти и отправляем с точным Content-Length,
	// чтобы Service Worker не висел 3 секунды, пытаясь прочитать бесконечный поток.
	respBytes, err := json.Marshal(out)
	if err != nil {
		sendEmptyJSON()
		return
	}

	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Content-Length", strconv.Itoa(len(respBytes)))
	w.Write(respBytes)
}

func apiMessages(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	target := strings.TrimPrefix(r.URL.Path, "/api/messages/")

	if r.URL.Query().Get("mark_read") == "1" {
		now := time.Now()
		var maxID uint
		db.Model(&Message{}).
			Select("COALESCE(MAX(id), 0)").
			Where("LOWER(sender)=LOWER(?) AND LOWER(receiver)=LOWER(?) AND is_read=?", target, u.Username, false).
			Scan(&maxID)

		if maxID > 0 {
			db.Model(&Message{}).
				Where("LOWER(sender)=LOWER(?) AND LOWER(receiver)=LOWER(?) AND id <= ? AND is_read=?",
					target, u.Username, maxID, false).
				Updates(map[string]interface{}{"is_read": true, "is_delivered": true, "read_at": now})

			resp, _ := json.Marshal(map[string]interface{}{
				"type":    "read",
				"id":      maxID,
				"from":    u.Username,
				"read_at": now.Format(time.RFC3339),
			})
			sendToUser(target, resp)
		}
	}

	q := db.Where(
		"(LOWER(sender)=LOWER(?) AND LOWER(receiver)=LOWER(?)) OR (LOWER(sender)=LOWER(?) AND LOWER(receiver)=LOWER(?))",
		u.Username, target, target, u.Username,
	).Where("is_deleted = ?", false)

	afterDate := r.URL.Query().Get("after_date")
	beforeID := r.URL.Query().Get("before_id")
	afterID := r.URL.Query().Get("after_id")

	if afterDate != "" {
		q = q.Where("timestamp >= ?", afterDate).Order("timestamp asc").Limit(50)
		var msgs []Message
		q.Find(&msgs)
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(msgs)
		return
	}

	if afterID != "" {
		q = q.Where("id > ?", afterID).Order("timestamp asc").Limit(50)
		var msgs []Message
		q.Find(&msgs)
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(msgs)
		return
	}

	if beforeID != "" {
		q = q.Where("id < ?", beforeID).Order("timestamp desc").Limit(50)
	} else {
		q = q.Order("timestamp desc").Limit(50)
	}

	var msgs []Message
	q.Find(&msgs)
	for i, j := 0, len(msgs)-1; i < j; i, j = i+1, j-1 {
		msgs[i], msgs[j] = msgs[j], msgs[i]
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(msgs)
}

func apiSearchMessages(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	with := r.URL.Query().Get("with")
	q := r.URL.Query().Get("q")
	if with == "" || q == "" {
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode([]Message{})
		return
	}
	pattern := "%" + q + "%"
	var msgs []Message
	db.Where(
		"((LOWER(sender)=LOWER(?) AND LOWER(receiver)=LOWER(?)) OR (LOWER(sender)=LOWER(?) AND LOWER(receiver)=LOWER(?))) AND LOWER(text) LIKE LOWER(?) AND is_deleted = ?",
		u.Username, with, with, u.Username, pattern, false,
	).Order("timestamp desc").Limit(200).Find(&msgs)
	for i, j := 0, len(msgs)-1; i < j; i, j = i+1, j-1 {
		msgs[i], msgs[j] = msgs[j], msgs[i]
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(msgs)
}

func apiUpload(w http.ResponseWriter, r *http.Request) {
	maxMB := getMaxUploadMB()
	maxBytes := int64(maxMB) * 1024 * 1024
	r.Body = http.MaxBytesReader(w, r.Body, maxBytes+1024*1024)

	parseMem := int64(32 << 20)
	if maxBytes < parseMem {
		parseMem = maxBytes
	}

	if err := r.ParseMultipartForm(parseMem); err != nil {
		if strings.Contains(err.Error(), "request body too large") {
			http.Error(w, fmt.Sprintf("Файл слишком большой (максимум %d МБ)", maxMB), 413)
			return
		}
		log.Printf("[Upload] Parse error: %v", err)
		http.Error(w, "Ошибка сети или чтения файла", 400)
		return
	}
	file, header, err := r.FormFile("file")
	if err != nil {
		http.Error(w, "Bad request", 400)
		return
	}
	defer file.Close()

	if header.Size > maxBytes {
		http.Error(w, fmt.Sprintf("Файл слишком большой (максимум %d МБ)", maxMB), 413)
		return
	}

	originalName := filepath.Base(header.Filename)
	if originalName == "" || originalName == "." || originalName == string(filepath.Separator) {
		ext := strings.ToLower(filepath.Ext(header.Filename))
		if ext == "" || len(ext) > 10 || strings.ContainsAny(ext, "/\\:*?\"<>|\x00") {
			ext = ".bin"
		}
		originalName = "file" + ext
	}

	folderName := uuid.New().String()
	folderPath := filepath.Join(UploadDir, folderName)
	if err := os.MkdirAll(folderPath, os.ModePerm); err != nil {
		log.Printf("[Upload] Create dir error: %v", err)
		http.Error(w, "Server error", 500)
		return
	}

	tmpPath := filepath.Join(folderPath, originalName+".tmp")
	finalPath := filepath.Join(folderPath, originalName)

	out, err := os.Create(tmpPath)
	if err != nil {
		log.Printf("[Upload] Create file error: %v", err)
		http.Error(w, "Server error", 500)
		return
	}

	if _, err := io.Copy(out, file); err != nil {
		out.Close()
		os.RemoveAll(folderPath)
		log.Printf("[Upload] Copy error: %v", err)
		http.Error(w, "Server error", 500)
		return
	}
	out.Close()

	if err := os.Rename(tmpPath, finalPath); err != nil {
		os.RemoveAll(folderPath)
		log.Printf("[Upload] Rename error: %v", err)
		http.Error(w, "Server error", 500)
		return
	}

	urlPath := "/media/" + folderName + "/" + url.PathEscape(originalName)

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"url": urlPath})
}

func apiShareCreate(w http.ResponseWriter, r *http.Request) {
	_, _ = ctxUser(r)
	var body struct {
		IDs []uint `json:"ids"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || len(body.IDs) == 0 {
		http.Error(w, "No ids", 400)
		return
	}
	idStrs := []string{}
	for _, id := range body.IDs {
		idStrs = append(idStrs, strconv.Itoa(int(id)))
	}
	token := strings.ReplaceAll(uuid.New().String(), "-", "")[:16]
	db.Create(&SharedLink{Token: token, MessageIDs: strings.Join(idStrs, ","), CreatedAt: time.Now()})
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"token": token})
}

func escHTML(s string) string {
	return strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;", `"`, "&quot;", "'", "&#39;").Replace(s)
}

func publicShareView(w http.ResponseWriter, r *http.Request) {
	token := strings.TrimPrefix(r.URL.Path, "/share/")
	var link SharedLink
	if err := db.Where("token = ?", token).First(&link).Error; err != nil {
		http.Error(w, "Link not found or expired", 404)
		return
	}

	ids := strings.Split(link.MessageIDs, ",")
	var msgs []Message
	db.Where("id IN ?", ids).Order("timestamp asc").Find(&msgs)

	html := `<!DOCTYPE html><html lang="ru"><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1.0"><title>Поделились сообщением</title><style>body{font-family:system-ui,sans-serif;background:#0F172A;color:#F8FAFC;padding:20px;max-width:600px;margin:0 auto} .msg{background:#1E293B;padding:12px;border-radius:12px;margin-bottom:12px} .sender{color:#34D399;font-weight:bold;margin-bottom:4px} img,video{max-width:100%;border-radius:8px;margin-top:8px} a{color:#53BDEB}</style></head><body><h2>Пересланные сообщения</h2>`

	for _, m := range msgs {
		html += `<div class="msg"><div class="sender">` + escHTML(m.Sender) + `</div>`
		html += `<div>` + strings.ReplaceAll(escHTML(m.Text), "\n", "<br>") + `</div>`
		if m.MediaURL != "" {
			if strings.Contains(m.MediaType, "image") {
				html += `<img src="` + escHTML(m.MediaURL) + `">`
			} else if strings.Contains(m.MediaType, "video") {
				html += `<video src="` + escHTML(m.MediaURL) + `" controls></video>`
			} else {
				html += `<br><a href="` + escHTML(m.MediaURL) + `" download>Вложение</a>`
			}
		}
		html += `<div style="font-size:11px;color:#64748B;margin-top:8px;text-align:right">` + m.Timestamp.Format("02.01.2006 15:04") + `</div></div>`
	}
	html += `</body></html>`
	w.Header().Set("Content-Type", "text/html")
	w.Write([]byte(html))
}

func apiExtMessages(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	with := r.URL.Query().Get("with")
	if with == "" {
		http.Error(w, `{"error":"missing 'with'"}`, 400)
		return
	}
	q := db.Where(
		"(LOWER(sender)=LOWER(?) AND LOWER(receiver)=LOWER(?)) OR (LOWER(sender)=LOWER(?) AND LOWER(receiver)=LOWER(?))",
		u.Username, with, with, u.Username,
	).Where("is_deleted = ?", false)
	if bid := r.URL.Query().Get("before_id"); bid != "" {
		q = q.Where("id < ?", bid)
	}
	var msgs []Message
	q.Order("timestamp desc").Limit(50).Find(&msgs)
	for i, j := 0, len(msgs)-1; i < j; i, j = i+1, j-1 {
		msgs[i], msgs[j] = msgs[j], msgs[i]
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(msgs)
}

func apiExtSend(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	var body struct {
		To        string `json:"to"`
		Text      string `json:"text"`
		MediaURL  string `json:"media_url"`
		MediaType string `json:"media_type"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.To == "" {
		http.Error(w, `{"error":"invalid body"}`, 400)
		return
	}
	var targetUser User
	if err := db.Where("LOWER(username) = LOWER(?)", body.To).First(&targetUser).Error; err != nil {
		http.Error(w, `{"error":"user not found"}`, 404)
		return
	}
	recipientOnline := isUserOnline(body.To)
	m := Message{
		ClientID:    uuid.New().String(),
		Sender:      u.Username,
		Receiver:    body.To,
		Text:        body.Text,
		MediaURL:    body.MediaURL,
		MediaType:   body.MediaType,
		Timestamp:   time.Now(),
		IsDelivered: recipientOnline,
	}
	if err := db.Create(&m).Error; err != nil {
		log.Printf("[ExtSend] Create message error: %v", err)
		http.Error(w, `{"error":"server error"}`, 500)
		return
	}
	resp, _ := json.Marshal(map[string]interface{}{
		"type": "msg", "id": m.ID, "client_id": m.ClientID, "sender": m.Sender, "receiver": m.Receiver,
		"text": m.Text, "media_url": m.MediaURL, "media_type": m.MediaType,
		"timestamp":    m.Timestamp.Format(time.RFC3339),
		"is_delivered": m.IsDelivered, "is_read": m.IsRead,
	})
	sendToUser(body.To, resp)
	sendToUser(u.Username, resp)

	var senderUser User
	db.Where("LOWER(username) = LOWER(?)", u.Username).First(&senderUser)
	var nick Nickname
	db.Where("username = ? AND LOWER(contact) = LOWER(?)", body.To, u.Username).First(&nick)

	enqueuePush(body.To, u.Username, "msg", "", senderUser.DisplayName, nick.Nickname)
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(m)
}

func apiExtUsers(w http.ResponseWriter, r *http.Request) {
	var users []User
	db.Find(&users)
	out := make([]map[string]interface{}, 0, len(users))
	for _, u := range users {
		out = append(out, map[string]interface{}{
			"username":     u.Username,
			"display_name": u.DisplayName,
			"avatar":       u.Avatar,
			"is_online":    isUserOnline(u.Username),
			"last_seen":    u.LastSeen.Format(time.RFC3339),
		})
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(out)
}

func apiExtDeleteMessage(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	id := strings.TrimPrefix(r.URL.Path, "/api/ext/messages/")
	var m Message
	db.First(&m, id)
	if m.ID == 0 {
		http.Error(w, `{"error":"not found"}`, 404)
		return
	}
	if !strings.EqualFold(m.Sender, u.Username) && !u.IsAdmin {
		http.Error(w, `{"error":"forbidden"}`, 403)
		return
	}
	oldURL := m.MediaURL
	oldID := m.ID
	if err := db.Delete(&m).Error; err != nil {
		log.Printf("[ExtDelete] Delete message error: %v", err)
		http.Error(w, `{"error":"server error"}`, 500)
		return
	}
	if oldURL != "" {
		go deleteMediaAtomic(oldURL, oldID)
	}
	resp, _ := json.Marshal(map[string]interface{}{"type": "del", "id": m.ID})
	sendToUser(m.Receiver, resp)
	sendToUser(m.Sender, resp)
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

func adminCreateToken(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	target := r.URL.Query().Get("user")
	var tu User
	if err := db.Where("LOWER(username)=LOWER(?)", target).First(&tu).Error; err != nil {
		http.Error(w, "Not found", 404)
		return
	}
	tok := generateToken(tu.Username)
	if tok == "" {
		http.Error(w, "Server error", 500)
		return
	}
	db.Create(&AuthSession{
		Token:      tok,
		Username:   tu.Username,
		Device:     "API Token",
		IsAPIToken: true,
		CreatedAt:  time.Now(),
		LastActive: time.Now(),
	})
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"api_token": tok, "username": tu.Username})
}

func adminListTokens(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	target := strings.TrimSpace(r.URL.Query().Get("user"))
	var list []AuthSession
	q := db.Model(&AuthSession{})
	if target != "" {
		q = q.Where("LOWER(username) = LOWER(?)", target)
	}
	// Надёжный поиск: учитывает булево поле SQLite (1/true) и токены ботов
	q.Where("is_api_token = ? OR is_api_token = 1 OR device LIKE '%API%'", true).Order("last_active desc").Find(&list)
	out := make([]map[string]interface{}, 0, len(list))
	for _, s := range list {
		out = append(out, map[string]interface{}{
			"token":       s.Token,
			"username":    s.Username,
			"device":      s.Device,
			"ip":          s.IP,
			"created_at":  s.CreatedAt.Format(time.RFC3339),
			"last_active": s.LastActive.Format(time.RFC3339),
		})
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(out)
}

func adminDeleteToken(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	db.Where("token=? AND is_api_token=?", r.URL.Query().Get("token"), true).Delete(&AuthSession{})
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

func adminUsers(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	switch r.Method {
	case "GET":
		var users []User
		db.Find(&users)
		out := make([]map[string]interface{}, 0, len(users))
		for _, x := range users {
			av := x.Avatar
			if av == "" {
				av = "/api/avatar?name=" + x.Username
			}
			out = append(out, map[string]interface{}{
				"username":     x.Username,
				"is_admin":     x.IsAdmin,
				"is_online":    isUserOnline(x.Username),
				"is_frozen":    x.IsFrozen,
				"can_call":     x.CanCall,
				"can_edit":     x.CanEdit,
				"can_html":     x.CanHTML,
				"can_preview":  x.CanPreview,
				"avatar":       av,
				"display_name": x.DisplayName,
			})
		}
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(out)
	case "POST":
		var data map[string]string
		json.NewDecoder(r.Body).Decode(&data)
		if data["login"] == "" || data["pass"] == "" {
			http.Error(w, "Missing fields", 400)
			return
		}
		hash, err := bcrypt.GenerateFromPassword([]byte(data["pass"]), bcrypt.DefaultCost)
		if err != nil {
			log.Printf("[Admin] bcrypt error: %v", err)
			http.Error(w, "Server error", 500)
			return
		}
		db.Create(&User{Username: data["login"], PasswordHash: string(hash), CanCall: true})
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
	}
}

func adminUpdateUser(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	var data map[string]interface{}
	json.NewDecoder(r.Body).Decode(&data)
	target, _ := data["username"].(string)

	if strings.EqualFold(target, u.Username) {
		if v, ok := data["is_frozen"].(bool); ok && v {
			http.Error(w, "Cannot freeze yourself", 400)
			return
		}
	}

	updates := map[string]interface{}{}
	for _, f := range []string{"is_frozen", "can_call", "can_edit", "can_html", "can_preview"} {
		if v, ok := data[f].(bool); ok {
			updates[f] = v
		}
	}
	if pass, ok := data["password"].(string); ok && pass != "" {
		hash, err := bcrypt.GenerateFromPassword([]byte(pass), bcrypt.DefaultCost)
		if err != nil {
			log.Printf("[Admin] bcrypt error: %v", err)
			http.Error(w, "Server error", 500)
			return
		}
		updates["password_hash"] = string(hash)
	}

	if canCall, ok := data["can_call"].(bool); ok && !canCall {
		var activeCalls []CallLog
		db.Where("status IN ('active', 'answered') AND (LOWER(caller) = LOWER(?) OR LOWER(target) = LOWER(?))", target, target).Find(&activeCalls)
		for _, c := range activeCalls {
			db.Model(&c).Updates(map[string]interface{}{
				"status":   "ended",
				"ended_at": time.Now(),
			})
			msg, _ := json.Marshal(map[string]interface{}{"type": "call_end", "call_id": c.CallID, "reason": "admin_disabled"})
			sendToUser(c.Caller, msg)
			sendToUser(c.Target, msg)
		}
	}

	if len(updates) > 0 {
		db.Model(&User{}).Where("LOWER(username)=LOWER(?)", target).Updates(updates)

		updateMsg, _ := json.Marshal(map[string]string{"type": "profile_update"})
		sendToUser(target, updateMsg)
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

func adminUpdateUserDisplayName(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	var data map[string]interface{}
	json.NewDecoder(r.Body).Decode(&data)
	target, _ := data["username"].(string)
	displayName, _ := data["display_name"].(string)

	if target == "" {
		http.Error(w, "Missing username", 400)
		return
	}

	db.Model(&User{}).Where("LOWER(username)=LOWER(?)", target).Update("display_name", displayName)

	updateMsg, _ := json.Marshal(map[string]string{"type": "profile_update"})
	sendToUser(target, updateMsg)

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

func adminKillSessions(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	target := r.URL.Query().Get("user")
	db.Where("LOWER(username)=LOWER(?)", target).Delete(&PushSubscription{})
	db.Where("LOWER(username)=LOWER(?) AND is_api_token=?", target, false).Delete(&AuthSession{})
	clientsMu.Lock()
	for c := range clients {
		if strings.EqualFold(c.Username, target) {
			c.close()
		}
	}
	clientsMu.Unlock()
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

// pushState: дойдут ли уведомления на самом деле (флаг PushEnabled по умолчанию включён у всех)
func pushState(s AuthSession) string {
	if !s.PushEnabled {
		return "off"
	}
	if s.FCMToken != "" {
		return "app"
	}
	var n int64
	db.Model(&PushSubscription{}).Where("token = ?", s.Token).Count(&n)
	if n > 0 {
		return "web"
	}
	return "none"
}

func adminGetUserSessions(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	target := r.URL.Query().Get("user")
	var list []AuthSession
	// Показываем ВСЕ сессии и токены пользователя, не скрывая их вслепую
	db.Where("LOWER(username)=LOWER(?)", target).
		Order("last_active desc").Find(&list)
	out := make([]map[string]interface{}, 0, len(list))
	for _, s := range list {
		out = append(out, map[string]interface{}{
			"token":        s.Token,
			"device":       s.Device,
			"browser":      s.Browser,
			"app_version":  s.AppVersion,
			"ota_patch":    s.OtaPatch,
			"created_at":   s.CreatedAt.Format(time.RFC3339),
			"last_active":  s.LastActive.Format(time.RFC3339),
			"ip":           s.IP,
			"push_enabled": s.PushEnabled, "push_state": pushState(s), "is_api_token": s.IsAPIToken,
		})
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(out)
}

func adminKillOneSession(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	tok := r.URL.Query().Get("token")
	db.Where("token=? AND is_api_token=?", tok, false).Delete(&PushSubscription{})
	db.Where("token=? AND is_api_token=?", tok, false).Delete(&AuthSession{})
	kickSession(tok)
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

func adminSetSessionPush(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	var data map[string]interface{}
	json.NewDecoder(r.Body).Decode(&data)
	tok, ok1 := data["token"].(string)
	pushEn, ok2 := data["push_enabled"].(bool)
	if !ok1 || !ok2 {
		http.Error(w, "Bad request", 400)
		return
	}
	db.Model(&AuthSession{}).Where("token = ?", tok).Update("push_enabled", pushEn)
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

func adminPushLogs(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	var logs []PushLog
	db.Order("created_at desc").Limit(100).Find(&logs)
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(logs)
}

func adminDeleteUser(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	target := r.URL.Query().Get("username")
	if target == "" {
		http.Error(w, "Missing username", 400)
		return
	}
	var targetUser User
	if err := db.Where("LOWER(username)=LOWER(?)", target).First(&targetUser).Error; err != nil {
		http.Error(w, "Not found", 404)
		return
	}
	if targetUser.IsAdmin {
		http.Error(w, "Cannot delete admin", 400)
		return
	}

	var msgs []Message
	db.Where("LOWER(sender)=LOWER(?) OR LOWER(receiver)=LOWER(?)", target, target).Find(&msgs)

	mediaURLs := make([]string, 0, len(msgs)+1)
	for _, m := range msgs {
		if m.MediaURL != "" {
			mediaURLs = append(mediaURLs, m.MediaURL)
		}
	}
	if targetUser.Avatar != "" && strings.HasPrefix(targetUser.Avatar, "/media/") {
		mediaURLs = append(mediaURLs, targetUser.Avatar)
	}

	go func() {
		db.Where("LOWER(sender)=LOWER(?) OR LOWER(receiver)=LOWER(?)", target, target).Delete(&Message{})
		db.Where("LOWER(username)=LOWER(?)", target).Delete(&PushSubscription{})
		db.Where("LOWER(username)=LOWER(?)", target).Delete(&AuthSession{})
		db.Where("LOWER(username)=LOWER(?) OR LOWER(contact)=LOWER(?)", target, target).Delete(&Nickname{})
		db.Where("LOWER(username)=LOWER(?)", target).Delete(&User{})

		seen := make(map[string]bool)
		for _, mediaURL := range mediaURLs {
			if seen[mediaURL] {
				continue
			}
			seen[mediaURL] = true
			var refCount int64
			db.Model(&Message{}).Where("media_url = ?", mediaURL).Count(&refCount)

			var userCount int64
			db.Model(&User{}).Where("avatar = ?", mediaURL).Count(&userCount)

			if refCount > 0 || userCount > 0 {
				continue
			}

			if safePath := getSafeUploadPath(mediaURL); safePath != "" {
				os.Remove(safePath)
				dir := filepath.Dir(safePath)
				absUploadDir, _ := filepath.Abs(UploadDir)
				if dir != absUploadDir && strings.HasPrefix(dir, absUploadDir) {
					os.Remove(dir)
				}
			}
		}
	}()

	authFail, _ := json.Marshal(map[string]string{"type": "auth_fail"})
	clientsMu.Lock()
	for c := range clients {
		if strings.EqualFold(c.Username, target) {
			select {
			case c.send <- authFail:
			default:
			}
			c.close()
		}
	}
	clientsMu.Unlock()

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

func adminSpy(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/admin/spy/"), "/")
	if len(parts) != 2 {
		http.Error(w, "Bad request", 400)
		return
	}
	u1, u2 := parts[0], parts[1]
	isValidUsername := func(s string) bool {
		if s == "" || len(s) > 64 {
			return false
		}
		for _, c := range s {
			if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
				(c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.') {
				return false
			}
		}
		return true
	}
	if !isValidUsername(u1) || !isValidUsername(u2) {
		http.Error(w, "Bad request", 400)
		return
	}
	if strings.EqualFold(u1, u2) {
		http.Error(w, "Users must be different", 400)
		return
	}
	var count1, count2 int64
	db.Model(&User{}).Where("LOWER(username) = LOWER(?)", u1).Count(&count1)
	db.Model(&User{}).Where("LOWER(username) = LOWER(?)", u2).Count(&count2)
	if count1 == 0 || count2 == 0 {
		http.Error(w, "User not found", 404)
		return
	}
	qv := r.URL.Query()
	limit := 50
	if n, err := strconv.Atoi(qv.Get("limit")); err == nil && n > 0 && n <= 200 {
		limit = n
	}
	base := func() *gorm.DB {
		q := db.Model(&Message{}).Where("((LOWER(sender)=LOWER(?) AND LOWER(receiver)=LOWER(?)) OR (LOWER(sender)=LOWER(?) AND LOWER(receiver)=LOWER(?))) AND is_deleted = ?", u1, u2, u2, u1, false)
		return spyFilters(q, qv.Get("kind"), qv.Get("q"))
	}
	var msgs []Message
	hasMore := false
	if aid, err := strconv.ParseUint(qv.Get("around_id"), 10, 64); err == nil && aid > 0 {
		// переход к конкретному сообщению: 40 до него + само + до 300 после
		var older, newer []Message
		base().Where(curOlEq, aid, aid, aid).Order("timestamp desc, id desc").Limit(41).Find(&older)
		if len(older) > 40 {
			hasMore = true
			older = older[:40]
		}
		reverseMsgs(older)
		base().Where(curNewer, aid, aid, aid).Order("timestamp asc, id asc").Limit(300).Find(&newer)
		msgs = append(older, newer...)
	} else {
		// постраничная загрузка как у пользователей: before_id = самое старое из уже загруженных
		q := base()
		if bid, err := strconv.ParseUint(qv.Get("before_id"), 10, 64); err == nil && bid > 0 {
			q = q.Where(curOlder, bid, bid, bid)
		}
		q.Order("timestamp desc, id desc").Limit(limit + 1).Find(&msgs)
		if len(msgs) > limit {
			hasMore = true
			msgs = msgs[:limit]
		}
		reverseMsgs(msgs)
	}
	if msgs == nil {
		msgs = []Message{}
	}
	w.Header().Set("X-Has-More", strconv.FormatBool(hasMore))
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(msgs)
}

var adminMediaPageSize = envInt("MEDIA_PAGE_SIZE", 100)

func adminListMedia(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}

	offset := 0
	fmt.Sscanf(r.URL.Query().Get("offset"), "%d", &offset)

	mqv := r.URL.Query()
	mq := db.Where("media_url!=? AND is_deleted=?", "", false)
	if fu := mqv.Get("user"); fu != "" {
		switch mqv.Get("dir") {
		case "sent":
			mq = mq.Where("LOWER(sender)=LOWER(?)", fu)
		case "recv":
			mq = mq.Where("LOWER(receiver)=LOWER(?)", fu)
		default:
			mq = mq.Where("(LOWER(sender)=LOWER(?) OR LOWER(receiver)=LOWER(?))", fu, fu)
		}
	}
	var msgs []Message
	mq.Order("timestamp desc, id desc").Find(&msgs)
	type mediaItem struct {
		ID       uint      `json:"id"`
		Name     string    `json:"name"`
		URL      string    `json:"url"`
		Type     string    `json:"type"`
		Size     int64     `json:"size"`
		Time     time.Time `json:"time"`
		Sender   string    `json:"sender"`
		Receiver string    `json:"receiver"`
	}

	var items []mediaItem
	seen := map[string]bool{}
	for _, m := range msgs {
		urls := strings.Split(m.MediaURL, "|")
		types := strings.Split(m.MediaType, "|")
		for j, u := range urls {
			if u == "" || seen[u] {
				continue
			}
			seen[u] = true
			name := u
			if idx := strings.LastIndex(name, "/"); idx >= 0 {
				name = name[idx+1:]
			}
			mType := ""
			if j < len(types) {
				mType = types[j]
			}
			items = append(items, mediaItem{
				ID:       m.ID,
				Name:     name,
				URL:      u,
				Type:     mType,
				Time:     m.Timestamp,
				Sender:   m.Sender,
				Receiver: m.Receiver,
			})
		}
	}

	for i := range items {
		if p := getSafeUploadPath(items[i].URL); p != "" {
			if info, err := os.Stat(p); err == nil {
				items[i].Size = info.Size()
			}
		}
	}

	// сортируем весь список и только потом режем на страницы
	order := mqv.Get("sort")
	sort.SliceStable(items, func(i, j int) bool {
		x, y := items[i], items[j]
		if order == "sd" && x.Size != y.Size {
			return x.Size > y.Size
		}
		if order == "sa" && x.Size != y.Size {
			return x.Size < y.Size
		}
		if order == "ta" {
			return x.Time.Before(y.Time)
		}
		return x.Time.After(y.Time)
	})
	offset = min(max(offset, 0), len(items))
	end := min(offset+adminMediaPageSize, len(items))
	w.Header().Set("X-Has-More", strconv.FormatBool(end < len(items)))
	w.Header().Set("X-Next-Offset", strconv.Itoa(end))
	items = items[offset:end]

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(items)
}

func adminDeleteMedia(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	var req struct {
		Files []string `json:"files"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil || len(req.Files) == 0 {
		http.Error(w, "Bad request", 400)
		return
	}

	files := make([]string, len(req.Files))
	copy(files, req.Files)

	// Убрали асинхронную go func(), теперь файлы удаляются СИНХРОННО.
	// Фронтенд получит ответ "ok" только тогда, когда файлы реально исчезнут из БД.
	for _, mediaURL := range files {
		safePath := getSafeUploadPath(mediaURL)
		if safePath != "" {
			// Удаляем физический файл с диска
			if err := os.Remove(safePath); err != nil && !os.IsNotExist(err) {
				log.Printf("[Admin] Remove media error: %v", err)
			} else {
				dir := filepath.Dir(safePath)
				absUploadDir, _ := filepath.Abs(UploadDir)
				if dir != absUploadDir && strings.HasPrefix(dir, absUploadDir) {
					os.Remove(dir) // Попытка удалить папку, если она пуста
				}
			}
		}

		// Ищем сообщения, где есть этот файл (включая альбомы через разделитель |)
		var affectedMsgs []Message
		db.Where("media_url LIKE ?", "%"+mediaURL+"%").Find(&affectedMsgs)

		for _, m := range affectedMsgs {
			urls := strings.Split(m.MediaURL, "|")
			types := strings.Split(m.MediaType, "|")

			var newUrls []string
			var newTypes []string

			// Фильтруем удаленный URL
			for i, u := range urls {
				if u != mediaURL {
					newUrls = append(newUrls, u)
					if i < len(types) {
						newTypes = append(newTypes, types[i])
					} else {
						newTypes = append(newTypes, "")
					}
				}
			}

			newMediaUrl := strings.Join(newUrls, "|")
			newMediaType := strings.Join(newTypes, "|")
			newText := m.Text

			// Если после удаления файлов не осталось, меняем текст
			if newMediaUrl == "" {
				if newText == "" || newText == "Вложение" {
					newText = "[Файл удален]"
				}
			}

			// Обновляем запись в БД
			db.Model(&m).Updates(map[string]interface{}{
				"media_url":  newMediaUrl,
				"media_type": newMediaType,
				"text":       newText,
				"is_edited":  true,
			})

			// Рассылаем уведомление в WebSockets обоим участникам
			resp, _ := json.Marshal(map[string]interface{}{
				"type":       "edit",
				"id":         m.ID,
				"text":       newText,
				"media_url":  newMediaUrl,
				"media_type": newMediaType,
				"timestamp":  m.Timestamp.Format(time.RFC3339),
			})
			sendToUser(m.Receiver, resp)
			sendToUser(m.Sender, resp)
		}
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

func adminCalls(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	qv := r.URL.Query()
	q := db.Model(&CallLog{})
	u1, u2 := strings.TrimSpace(qv.Get("user")), strings.TrimSpace(qv.Get("user2"))
	if u1 != "" && u2 != "" {
		q = q.Where("((LOWER(caller)=LOWER(?) AND LOWER(target)=LOWER(?)) OR (LOWER(caller)=LOWER(?) AND LOWER(target)=LOWER(?)))", u1, u2, u2, u1)
	} else if one := u1 + u2; one != "" {
		q = q.Where("(LOWER(caller)=LOWER(?) OR LOWER(target)=LOWER(?))", one, one)
	}
	if t, ok := parseTimeParam(qv.Get("from")); ok {
		q = q.Where("started_at >= ?", t)
	}
	if t, ok := parseTimeParam(qv.Get("to")); ok {
		q = q.Where("started_at < ?", t)
	}
	limit, offset := 50, 0
	if n, err := strconv.Atoi(qv.Get("limit")); err == nil && n > 0 && n <= 200 {
		limit = n
	}
	if n, err := strconv.Atoi(qv.Get("offset")); err == nil && n > 0 {
		offset = n
	}
	var logs []CallLog
	q.Order("started_at desc, id desc").Offset(offset).Limit(limit + 1).Find(&logs)
	hasMore := len(logs) > limit
	if hasMore {
		logs = logs[:limit]
	}
	if logs == nil {
		logs = []CallLog{}
	}
	w.Header().Set("X-Has-More", strconv.FormatBool(hasMore))
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(logs)
}

func apiCallLinkAudio(w http.ResponseWriter, r *http.Request) {
	_, _ = ctxUser(r)
	var req struct {
		CallID string `json:"call_id"`
		Role   string `json:"role"`
		URL    string `json:"url"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.CallID == "" || req.URL == "" {
		http.Error(w, "Bad request", 400)
		return
	}

	var call CallLog
	if err := db.Where("call_id = ?", req.CallID).First(&call).Error; err != nil {
		http.Error(w, "Call not found", 404)
		return
	}

	updateMap := make(map[string]interface{})
	if req.Role == "caller" {
		updateMap["caller_audio"] = req.URL
		call.CallerAudio = req.URL
	} else {
		updateMap["target_audio"] = req.URL
		call.TargetAudio = req.URL
	}
	db.Model(&CallLog{}).Where("call_id = ?", req.CallID).Updates(updateMap)

	var msg Message
	searchPattern := fmt.Sprintf(`%%"call_id":"%s"%%`, req.CallID)

	// Ожидаем появления сообщения до 2.5 секунд (решаем проблему race condition)
	for i := 0; i < 5; i++ {
		if err := db.Where("media_type = 'call' AND text LIKE ?", searchPattern).First(&msg).Error; err == nil {
			break
		}
		time.Sleep(500 * time.Millisecond)
	}

	if msg.ID > 0 {
		var stats map[string]interface{}
		if err := json.Unmarshal([]byte(msg.Text), &stats); err == nil {
			if req.Role == "caller" {
				stats["caller_audio"] = req.URL
			} else {
				stats["target_audio"] = req.URL
			}
			newText, _ := json.Marshal(stats)
			db.Model(&msg).Update("text", string(newText))

			resp, _ := json.Marshal(map[string]interface{}{
				"type": "edit", "id": msg.ID, "text": string(newText),
				"media_url": msg.MediaURL, "media_type": msg.MediaType,
				"timestamp": msg.Timestamp.Format(time.RFC3339),
			})
			sendToUser(msg.Receiver, resp)
			sendToUser(msg.Sender, resp)
		}
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

func adminEndCall(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	var data map[string]string
	json.NewDecoder(r.Body).Decode(&data)
	callID := data["call_id"]
	if callID != "" {
		now := time.Now()
		db.Model(&CallLog{}).Where("call_id = ?", callID).Updates(map[string]interface{}{
			"status":   "ended",
			"ended_at": now,
		})
		var call CallLog
		db.Where("call_id = ?", callID).First(&call)
		endMsg, _ := json.Marshal(map[string]interface{}{
			"type": "call_end", "call_id": callID, "reason": "admin_ended",
		})
		if call.Caller != "" {
			sendToUser(call.Caller, endMsg)
			enqueuePush(call.Caller, "admin", "call_end", callID, "", "")
		}
		if call.Target != "" {
			sendToUser(call.Target, endMsg)
			enqueuePush(call.Target, "admin", "call_end", callID, "", "")
		}
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

func adminDeleteCallAudio(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	var req struct {
		CallID string `json:"call_id"`
		Role   string `json:"role"`
		URL    string `json:"url"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.CallID == "" {
		http.Error(w, "Bad request", 400)
		return
	}

	var call CallLog
	if err := db.Where("call_id = ?", req.CallID).First(&call).Error; err != nil {
		http.Error(w, "Call not found", 404)
		return
	}

	targetURL := req.URL
	updateMap := make(map[string]interface{})
	if req.Role == "caller" {
		if targetURL == "" {
			targetURL = call.CallerAudio
		}
		updateMap["caller_audio"] = ""
	} else {
		if targetURL == "" {
			targetURL = call.TargetAudio
		}
		updateMap["target_audio"] = ""
	}
	db.Model(&CallLog{}).Where("call_id = ?", req.CallID).Updates(updateMap)

	if targetURL != "" {
		go deleteMediaAtomic(targetURL, 0)
	}

	var msg Message
	searchPattern := fmt.Sprintf(`%%"call_id":"%s"%%`, req.CallID)
	if err := db.Where("media_type = 'call' AND text LIKE ?", searchPattern).First(&msg).Error; err == nil {
		var stats map[string]interface{}
		if err := json.Unmarshal([]byte(msg.Text), &stats); err == nil {
			if req.Role == "caller" {
				delete(stats, "caller_audio")
			} else {
				delete(stats, "target_audio")
			}
			newText, _ := json.Marshal(stats)
			db.Model(&msg).Update("text", string(newText))

			resp, _ := json.Marshal(map[string]interface{}{
				"type": "edit", "id": msg.ID, "text": string(newText),
				"media_url": msg.MediaURL, "media_type": msg.MediaType,
				"timestamp": msg.Timestamp.Format(time.RFC3339),
			})
			sendToUser(msg.Receiver, resp)
			sendToUser(msg.Sender, resp)
		}
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

func apiPushSubscribe(w http.ResponseWriter, r *http.Request) {
	u, s := ctxUser(r)
	var data map[string]interface{}
	json.NewDecoder(r.Body).Decode(&data)
	endpoint, _ := data["endpoint"].(string)
	keys, _ := data["keys"].(map[string]interface{})
	if endpoint == "" || keys == nil {
		http.Error(w, "Bad request", 400)
		return
	}
	auth, _ := keys["auth"].(string)
	p256dh, _ := keys["p256dh"].(string)
	if auth == "" || p256dh == "" {
		http.Error(w, "Bad request", 400)
		return
	}
	// upsert: если endpoint уже есть — обновляем владельца/ключи (раньше оставались старые)
	var existingSub PushSubscription
	if err := db.Where("endpoint = ?", endpoint).First(&existingSub).Error; err == nil {
		db.Model(&existingSub).Updates(map[string]interface{}{"username": u.Username, "token": s.Token, "auth": auth, "p256dh": p256dh})
	} else {
		db.Create(&PushSubscription{Endpoint: endpoint, Username: u.Username, Token: s.Token, Auth: auth, P256dh: p256dh})
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

// apiPushCheck: клиент спрашивает, знает ли сервер его подписку (Apple могла её отозвать -> 410 -> удалена)
func apiPushCheck(w http.ResponseWriter, r *http.Request) {
	u, s := ctxUser(r)
	ep := r.URL.Query().Get("endpoint")
	var cnt int64
	if ep != "" {
		db.Model(&PushSubscription{}).Where("endpoint = ? AND LOWER(username) = LOWER(?) AND token = ?", ep, u.Username, s.Token).Count(&cnt)
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]interface{}{"registered": cnt > 0, "push_enabled": s.PushEnabled})
}

func generateInviteCode() string {
	return strings.ReplaceAll(uuid.New().String(), "-", "")[:12]
}

func adminCreateInvite(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	var body struct {
		MaxUses   int    `json:"max_uses"`
		ExpiresAt string `json:"expires_at"`
		IsLink    bool   `json:"is_link"`
		Username  string `json:"username"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		http.Error(w, "Bad request", 400)
		return
	}
	if body.Username == "" {
		http.Error(w, "Missing username", 400)
		return
	}
	if body.MaxUses < 1 {
		body.MaxUses = 1
	}
	expires := time.Now().Add(24 * time.Hour)
	if body.ExpiresAt != "" {
		if t, err := time.Parse(time.RFC3339, body.ExpiresAt); err == nil {
			expires = t
		} else if t, err := time.Parse("2006-01-02T15:04", body.ExpiresAt); err == nil {
			expires = t
		}
	}
	code := generateInviteCode()
	inv := InviteCode{
		Code:      code,
		Username:  body.Username,
		MaxUses:   body.MaxUses,
		UsedCount: 0,
		ExpiresAt: expires,
		CreatedAt: time.Now(),
		IsLink:    body.IsLink,
	}
	db.Create(&inv)
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]interface{}{
		"code":       code,
		"username":   body.Username,
		"max_uses":   body.MaxUses,
		"expires_at": expires.Format(time.RFC3339),
		"is_link":    body.IsLink,
	})
}

func adminListInvites(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	username := r.URL.Query().Get("user")
	var invites []InviteCode
	q := db.Order("created_at desc")
	if username != "" {
		q = q.Where("LOWER(username)=LOWER(?)", username)
	}
	q.Find(&invites)
	out := make([]map[string]interface{}, 0, len(invites))
	for _, inv := range invites {
		out = append(out, map[string]interface{}{
			"id":           inv.ID,
			"code":         inv.Code,
			"username":     inv.Username,
			"max_uses":     inv.MaxUses,
			"used_count":   inv.UsedCount,
			"remaining":    inv.MaxUses - inv.UsedCount,
			"expires_at":   inv.ExpiresAt.Format(time.RFC3339),
			"created_at":   inv.CreatedAt.Format(time.RFC3339),
			"is_link":      inv.IsLink,
			"is_expired":   time.Now().After(inv.ExpiresAt),
			"is_exhausted": inv.UsedCount >= inv.MaxUses,
		})
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(out)
}

func adminDeleteInvite(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	id := r.URL.Query().Get("id")
	db.Delete(&InviteCode{}, id)
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"status": "ok"})
}

func apiInviteInfo(w http.ResponseWriter, r *http.Request) {
	code := r.URL.Query().Get("code")
	if code == "" {
		http.Error(w, "Missing code", 400)
		return
	}
	var inv InviteCode
	if err := db.Where("code=?", code).First(&inv).Error; err != nil {
		http.Error(w, "Not found", 404)
		return
	}
	if time.Now().After(inv.ExpiresAt) {
		http.Error(w, "Expired", 410)
		return
	}
	if inv.UsedCount >= inv.MaxUses {
		http.Error(w, "Exhausted", 410)
		return
	}
	var targetUser User
	db.Where("LOWER(username)=LOWER(?)", inv.Username).First(&targetUser)
	displayName := targetUser.DisplayName
	if displayName == "" {
		displayName = targetUser.Username
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]interface{}{
		"username":     inv.Username,
		"display_name": displayName,
		"max_uses":     inv.MaxUses,
		"used_count":   inv.UsedCount,
		"remaining":    inv.MaxUses - inv.UsedCount,
		"expires_at":   inv.ExpiresAt.Format(time.RFC3339),
	})
}

func apiInviteUse(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Code       string `json:"code"`
		AppVersion string `json:"app_version"`
		OtaPatch   string `json:"ota_patch"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.Code == "" {
		http.Error(w, "Bad request", 400)
		return
	}

	existingToken := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	if existingToken != "" && existingToken != "null" {
		if _, ok := validateToken(existingToken); ok {
			var sess AuthSession
			if db.Where("token=?", existingToken).First(&sess).Error == nil {
				var inv InviteCode
				if db.Where("code=?", body.Code).First(&inv).Error == nil {
					if strings.EqualFold(sess.Username, inv.Username) {
						http.SetCookie(w, &http.Cookie{
							Name:     "an_tok",
							Value:    existingToken,
							Path:     "/",
							Expires:  time.Now().Add(3 * 365 * 24 * time.Hour),
							SameSite: http.SameSiteLaxMode,
						})
						w.Header().Set("Content-Type", "application/json")
						json.NewEncoder(w).Encode(map[string]string{
							"access_token": existingToken,
							"status":       "already_logged_in",
						})
						return
					}
				}
			}
		}
	}

	var inv InviteCode
	if err := db.Where("code=?", body.Code).First(&inv).Error; err != nil {
		http.Error(w, "Not found", 404)
		return
	}
	if time.Now().After(inv.ExpiresAt) {
		http.Error(w, "Expired", 410)
		return
	}
	if inv.UsedCount >= inv.MaxUses {
		http.Error(w, "Exhausted", 410)
		return
	}

	var targetUser User
	if err := db.Where("LOWER(username)=LOWER(?)", inv.Username).First(&targetUser).Error; err != nil {
		http.Error(w, "User not found", 404)
		return
	}
	if targetUser.IsFrozen {
		http.Error(w, "Account frozen", 403)
		return
	}

	tok := generateToken(targetUser.Username)
	if tok == "" {
		http.Error(w, "Server error", 500)
		return
	}
	device, browser := parseDevice(r)
	db.Create(&AuthSession{
		Token:       tok,
		Username:    targetUser.Username,
		Device:      device + " (invite)",
		Browser:     browser,
		AppVersion:  body.AppVersion,
		OtaPatch:    body.OtaPatch,
		IP:          clientIP(r),
		CreatedAt:   time.Now(),
		LastActive:  time.Now(),
		PushEnabled: true,
	})

	db.Model(&InviteCode{}).Where("code=?", body.Code).
		UpdateColumn("used_count", inv.UsedCount+1)
	db.Create(&InviteUse{
		InviteCode:   body.Code,
		SessionToken: tok,
		CreatedAt:    time.Now(),
	})

	http.SetCookie(w, &http.Cookie{
		Name:     "an_tok",
		Value:    tok,
		Path:     "/",
		Expires:  time.Now().Add(3 * 365 * 24 * time.Hour),
		SameSite: http.SameSiteLaxMode,
	})

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"access_token": tok})
}

const iconSVG = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="512" height="512"><circle cx="12" cy="12" r="10" fill="#1e1033" stroke="#7c3aed" stroke-width="1.5"/><path fill="#7c3aed" d="M12 2.5a9.5 9.5 0 00-9.5 9.5c0 1.5.35 2.92.98 4.16l3.87-3.87a2.5 2.5 0 113.54-3.54l3.87-3.87A9.46 9.46 0 0012 2.5zm7.35 4.34l-3.87 3.87a2.5 2.5 0 00-3.54 3.54l-3.87 3.87A9.5 9.5 0 0012 21.5a9.5 9.5 0 007.35-14.66z"/></svg>`

func callGarbageCollector() {
	ticker := time.NewTicker(3 * time.Minute)
	defer ticker.Stop()
	for range ticker.C {
		var activeCalls []CallLog
		db.Where("status IN ('active', 'answered')").Find(&activeCalls)

		now := time.Now()
		for _, c := range activeCalls {
			endIt := false
			if c.Status == "active" {
				if now.Sub(c.StartedAt) > 2*time.Minute {
					endIt = true
				}
			} else if c.Status == "answered" {
				if !isUserOnline(c.Caller) && !isUserOnline(c.Target) {
					endIt = true
				} else if now.Sub(c.StartedAt) > 12*time.Hour {
					endIt = true
				}
			}
			if endIt {
				db.Model(&CallLog{}).Where("call_id = ?", c.CallID).Updates(map[string]interface{}{"status": "ended", "ended_at": now})
				endMsg, _ := json.Marshal(map[string]interface{}{"type": "call_end", "call_id": c.CallID, "reason": "server_cleanup"})
				sendToUser(c.Caller, endMsg)
				sendToUser(c.Target, endMsg)
			}
		}
	}
}

func apiChatMedia(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	target := strings.TrimPrefix(r.URL.Path, "/api/chats_media/")
	q := r.URL.Query().Get("q")

	var msgs []Message
	db.Where(
		"((LOWER(sender)=LOWER(?) AND LOWER(receiver)=LOWER(?)) OR (LOWER(sender)=LOWER(?) AND LOWER(receiver)=LOWER(?))) AND media_url != '' AND media_type != 'call' AND is_deleted = ?",
		u.Username, target, target, u.Username, false,
	).Order("timestamp desc").Find(&msgs)

	type mediaItem struct {
		ID        uint      `json:"id"`
		URL       string    `json:"url"`
		Name      string    `json:"name"`
		Type      string    `json:"type"`
		Size      int64     `json:"size"`
		Timestamp time.Time `json:"timestamp"`
	}

	var items []mediaItem
	for _, m := range msgs {
		urls := strings.Split(m.MediaURL, "|")
		types := strings.Split(m.MediaType, "|")
		for j, u := range urls {
			if u == "" {
				continue
			}
			name := u
			if idx := strings.LastIndex(name, "/"); idx >= 0 {
				name = name[idx+1:]
			}
			name, _ = url.PathUnescape(name)

			if q != "" && !strings.Contains(strings.ToLower(name), strings.ToLower(q)) {
				continue
			}

			var size int64
			safePath := getSafeUploadPath(u)
			if safePath != "" {
				if info, err := os.Stat(safePath); err == nil {
					size = info.Size()
				}
			}

			mType := ""
			if j < len(types) {
				mType = types[j]
			}

			items = append(items, mediaItem{
				ID:        m.ID,
				URL:       u,
				Name:      name,
				Type:      mType,
				Size:      size,
				Timestamp: m.Timestamp,
			})
		}
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(items)
}

// ═════════════════════════════════════════════════════════════════════════════
//  ЭКСПОРТ ЧАТОВ / БЕКАПЫ / ПАГИНАЦИЯ ШПИОНА (добавленный блок)
// ═════════════════════════════════════════════════════════════════════════════

const (
	exportTmpDir = "export_tmp"
)

var (
	BackupDir   = getEnv("BACKUP_DIR", "backups")
	maintenance int32 // 1 — идёт восстановление из бекапа, API отвечает 503
	errSkipFile = errors.New("skip file")
	exportJobs  = map[string]*exportJob{}
	exportMu    sync.Mutex
	exportURLRe = regexp.MustCompile(`https?://[^\s<>"]+`)
	ruMonths    = [...]string{"января", "февраля", "марта", "апреля", "мая", "июня", "июля", "августа", "сентября", "октября", "ноября", "декабря"}
)

func isAdminReq(w http.ResponseWriter, r *http.Request) bool {
	u, _ := ctxUser(r)
	if u == nil || !u.IsAdmin {
		http.Error(w, "Forbidden", http.StatusForbidden)
		return false
	}
	return true
}

func writeJSON(w http.ResponseWriter, v interface{}) {
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(v)
}

// parseTimeParam: RFC3339 (из JS toISOString) → время в локальной зоне сервера.
func parseTimeParam(s string) (time.Time, bool) {
	if s == "" {
		return time.Time{}, false
	}
	t, err := time.Parse(time.RFC3339, s)
	if err != nil {
		return time.Time{}, false
	}
	return t.In(time.Local), true
}

func copyCtx(ctx context.Context, dst io.Writer, src io.Reader, onN func(int64)) (int64, error) {
	buf := make([]byte, 256*1024)
	var total int64
	for {
		if err := ctx.Err(); err != nil {
			return total, err
		}
		n, rerr := src.Read(buf)
		if n > 0 {
			if _, werr := dst.Write(buf[:n]); werr != nil {
				return total, werr
			}
			total += int64(n)
			if onN != nil {
				onN(int64(n))
			}
		}
		if rerr == io.EOF {
			return total, nil
		}
		if rerr != nil {
			return total, rerr
		}
	}
}

func zipMethodFor(name string) uint16 {
	switch strings.ToLower(filepath.Ext(name)) {
	case ".jpg", ".jpeg", ".png", ".gif", ".webp", ".heic", ".mp4", ".webm", ".mov", ".mkv", ".avi",
		".mp3", ".ogg", ".opus", ".m4a", ".aac", ".flac", ".zip", ".gz", ".7z", ".rar", ".apk":
		return zip.Store
	}
	return zip.Deflate
}

func addZipFile(ctx context.Context, zw *zip.Writer, abs, name string, onN func(int64)) error {
	f, err := os.Open(abs)
	if err != nil {
		return errSkipFile
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil || !st.Mode().IsRegular() {
		return errSkipFile
	}
	h, err := zip.FileInfoHeader(st)
	if err != nil {
		return errSkipFile
	}
	h.Name = filepath.ToSlash(name)
	h.Method = zipMethodFor(name)
	w, err := zw.CreateHeader(h)
	if err != nil {
		return err
	}
	_, err = copyCtx(ctx, w, f, onN)
	return err
}

func exportHumanSize(n int64) string {
	const u = 1024
	if n < u {
		return fmt.Sprintf("%d Б", n)
	}
	div, exp := int64(u), 0
	for x := n / u; x >= u; x /= u {
		div *= u
		exp++
	}
	return fmt.Sprintf("%.1f %cБ", float64(n)/float64(div), "КМГТ"[exp])
}

func safeFSName(s string) string {
	var sb strings.Builder
	for _, r := range s {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '_' || r == '-' || r == '.' || r > 127 {
			sb.WriteRune(r)
		} else {
			sb.WriteRune('_')
		}
	}
	out := strings.Trim(sb.String(), ".")
	if out == "" {
		out = "user"
	}
	return out
}

func escURLPath(rel string) string {
	parts := strings.Split(rel, "/")
	for i, p := range parts {
		parts[i] = url.PathEscape(p)
	}
	return escHTML(strings.Join(parts, "/"))
}

func ruDate(t time.Time) string {
	t = t.In(time.Local)
	return fmt.Sprintf("%d %s %d", t.Day(), ruMonths[t.Month()-1], t.Year())
}

func avatarHue(name string) int {
	h := 0
	for _, r := range name {
		h = (h*31 + int(r)) % 360
	}
	return h
}

func initialOf(name string) string {
	for _, r := range name {
		return strings.ToUpper(string(r))
	}
	return "?"
}

// ── Пагинация шпиона ─────────────────────────────────────────────────────────

func spyFilters(q *gorm.DB, kind, text string) *gorm.DB {
	switch kind {
	case "text":
		q = q.Where("text != '' AND media_url = ''")
	case "image":
		q = q.Where("media_type LIKE '%image%'")
	case "video":
		q = q.Where("media_type LIKE '%video%'")
	case "audio":
		q = q.Where("media_type LIKE '%audio%'")
	case "file":
		q = q.Where("media_url != '' AND media_type NOT LIKE '%image%' AND media_type NOT LIKE '%video%' AND media_type NOT LIKE '%audio%'")
	}
	text = strings.TrimSpace(text)
	if text != "" {
		l, up := strings.ToLower(text), strings.ToUpper(text)
		rs := []rune(l)
		capv := strings.ToUpper(string(rs[0])) + string(rs[1:])
		q = q.Where("(text LIKE ? OR text LIKE ? OR text LIKE ? OR text LIKE ?)",
			"%"+text+"%", "%"+l+"%", "%"+up+"%", "%"+capv+"%")
	}
	return q
}

const (
	curOlder = "(timestamp < (SELECT timestamp FROM messages WHERE id = ?) OR (timestamp = (SELECT timestamp FROM messages WHERE id = ?) AND id < ?))"
	curOlEq  = "(timestamp < (SELECT timestamp FROM messages WHERE id = ?) OR (timestamp = (SELECT timestamp FROM messages WHERE id = ?) AND id <= ?))"
	curNewer = "(timestamp > (SELECT timestamp FROM messages WHERE id = ?) OR (timestamp = (SELECT timestamp FROM messages WHERE id = ?) AND id > ?))"
)

func reverseMsgs(a []Message) {
	for i, j := 0, len(a)-1; i < j; i, j = i+1, j-1 {
		a[i], a[j] = a[j], a[i]
	}
}

// ── Экспорт: задания ─────────────────────────────────────────────────────────

type exportJob struct {
	mu          sync.Mutex
	ID          string
	State       string // running | ready | error | canceled
	Phase       string // scan | pack
	MsgsDone    int64
	MsgsTotal   int64
	FilesDone   int64
	FilesTotal  int64
	BytesDone   int64
	BytesTotal  int64
	Missing     int64
	Current     string
	Err         string
	Size        int64
	Path        string
	FileName    string
	Downloading bool
	lastPoll    time.Time
	cancel      context.CancelFunc
}

func (j *exportJob) update(f func(j *exportJob)) {
	j.mu.Lock()
	f(j)
	j.mu.Unlock()
}

func (j *exportJob) snapshot() map[string]interface{} {
	j.mu.Lock()
	defer j.mu.Unlock()
	pct := 0.0
	switch {
	case j.State == "ready":
		pct = 100
	case j.Phase == "scan":
		if j.MsgsTotal > 0 {
			pct = float64(j.MsgsDone) / float64(j.MsgsTotal) * 30
		}
	default:
		pct = 30
		if j.BytesTotal > 0 {
			pct += float64(j.BytesDone) / float64(j.BytesTotal) * 70
		} else {
			pct = 95
		}
	}
	if pct > 100 {
		pct = 100
	}
	return map[string]interface{}{
		"state": j.State, "phase": j.Phase, "pct": int(pct),
		"msgs_done": j.MsgsDone, "msgs_total": j.MsgsTotal,
		"files_done": j.FilesDone, "files_total": j.FilesTotal,
		"bytes_done": j.BytesDone, "bytes_total": j.BytesTotal,
		"missing": j.Missing, "current": j.Current, "error": j.Err, "size": j.Size,
	}
}

func removeExportJob(j *exportJob) {
	if j.cancel != nil {
		j.cancel()
	}
	exportMu.Lock()
	delete(exportJobs, j.ID)
	exportMu.Unlock()
	os.RemoveAll(filepath.Join(exportTmpDir, j.ID))
}

func exportJanitor() {
	os.RemoveAll(exportTmpDir)
	if es, err := os.ReadDir(BackupDir); err == nil {
		for _, e := range es {
			n := e.Name()
			if strings.HasPrefix(n, ".tmp_") || strings.HasPrefix(n, ".snap_") || strings.HasPrefix(n, ".import_") {
				os.RemoveAll(filepath.Join(BackupDir, n))
			}
		}
	}
	if es, err := os.ReadDir("."); err == nil {
		for _, e := range es {
			if strings.HasPrefix(e.Name(), ".restore_stage_") {
				os.RemoveAll(e.Name())
			}
		}
	}
	t := time.NewTicker(10 * time.Second)
	for range t.C {
		now := time.Now()
		var drop []*exportJob
		exportMu.Lock()
		for _, j := range exportJobs {
			j.mu.Lock()
			age := now.Sub(j.lastPoll)
			switch {
			case j.State == "running" && age > 120*time.Second:
				// клиент отвалился — отменяем, runExport сам почистит мусор
				if j.cancel != nil {
					j.cancel()
				}
				log.Printf("[Export] %s: клиент не отвечает, экспорт отменён", j.ID)
			case j.State == "ready" && !j.Downloading && age > 30*time.Minute:
				drop = append(drop, j)
			case (j.State == "error" || j.State == "canceled") && age > 10*time.Minute:
				drop = append(drop, j)
			}
			j.mu.Unlock()
		}
		exportMu.Unlock()
		for _, j := range drop {
			removeExportJob(j)
		}
	}
}

type pairRow struct {
	A string `json:"a"`
	B string `json:"b"`
	C int64  `json:"count"`
}

func queryPairs() []pairRow {
	var rows []pairRow
	db.Raw(`SELECT MIN(LOWER(sender), LOWER(receiver)) AS a, MAX(LOWER(sender), LOWER(receiver)) AS b, COUNT(*) AS c
		FROM messages WHERE is_deleted = ? GROUP BY 1, 2 ORDER BY c DESC`, false).Scan(&rows)
	return rows
}

func loadUserMap() map[string]string {
	var us []User
	db.Select("username").Find(&us)
	m := make(map[string]string, len(us))
	for _, u := range us {
		m[strings.ToLower(u.Username)] = u.Username
	}
	return m
}

func adminExportPairs(w http.ResponseWriter, r *http.Request) {
	if !isAdminReq(w, r) {
		return
	}
	users := loadUserMap()
	out := []pairRow{}
	for _, p := range queryPairs() {
		a, ok1 := users[p.A]
		b, ok2 := users[p.B]
		if ok1 && ok2 && a != b {
			out = append(out, pairRow{A: a, B: b, C: p.C})
		}
	}
	writeJSON(w, out)
}

func adminExportStart(w http.ResponseWriter, r *http.Request) {
	if !isAdminReq(w, r) {
		return
	}
	var req struct {
		Pairs [][]string `json:"pairs"`
		All   bool       `json:"all"`
		From  string     `json:"from"`
		To    string     `json:"to"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 4<<20)).Decode(&req); err != nil {
		http.Error(w, "Bad request", 400)
		return
	}
	from, hasFrom := parseTimeParam(req.From)
	to, hasTo := parseTimeParam(req.To)
	if hasFrom && hasTo && !to.After(from) {
		http.Error(w, "Неверный период", 400)
		return
	}
	users := loadUserMap()
	var pairs [][2]string
	seen := map[string]bool{}
	add := func(a, b string) {
		ca, ok1 := users[strings.ToLower(a)]
		cb, ok2 := users[strings.ToLower(b)]
		if !ok1 || !ok2 || ca == cb {
			return
		}
		k1 := strings.ToLower(ca) + "\x00" + strings.ToLower(cb)
		k2 := strings.ToLower(cb) + "\x00" + strings.ToLower(ca)
		if seen[k1] || seen[k2] {
			return
		}
		seen[k1] = true
		pairs = append(pairs, [2]string{ca, cb})
	}
	if req.All {
		for _, p := range queryPairs() {
			add(p.A, p.B)
		}
	} else {
		for _, p := range req.Pairs {
			if len(p) == 2 {
				add(p[0], p[1])
			}
		}
	}
	if len(pairs) == 0 {
		http.Error(w, "Не выбрано ни одной пары", 400)
		return
	}

	ctx, cancel := context.WithCancel(context.Background())
	j := &exportJob{ID: uuid.NewString(), State: "running", Phase: "scan", lastPoll: time.Now(), cancel: cancel}
	exportMu.Lock()
	running := 0
	for _, x := range exportJobs {
		x.mu.Lock()
		if x.State == "running" {
			running++
		}
		x.mu.Unlock()
	}
	if running >= 3 {
		exportMu.Unlock()
		cancel()
		http.Error(w, "Слишком много одновременных экспортов", 429)
		return
	}
	exportJobs[j.ID] = j
	exportMu.Unlock()

	if len(pairs) == 1 {
		d := time.Now().Format("2006-01-02")
		j.FileName = fmt.Sprintf("chat_%s_%s_%s.zip", safeFSName(pairs[0][0]), safeFSName(pairs[0][1]), d)
	} else {
		j.FileName = "export_" + time.Now().Format("2006-01-02_15-04") + ".zip"
	}
	go runExport(ctx, j, pairs, from, to, hasFrom, hasTo)
	writeJSON(w, map[string]interface{}{"id": j.ID, "pairs": len(pairs)})
}

func getExportJob(id string) *exportJob {
	exportMu.Lock()
	defer exportMu.Unlock()
	return exportJobs[id]
}

func adminExportStatus(w http.ResponseWriter, r *http.Request) {
	if !isAdminReq(w, r) {
		return
	}
	j := getExportJob(r.URL.Query().Get("id"))
	if j == nil {
		http.Error(w, "not found", 404)
		return
	}
	j.update(func(j *exportJob) { j.lastPoll = time.Now() })
	writeJSON(w, j.snapshot())
}

func adminExportCancel(w http.ResponseWriter, r *http.Request) {
	if !isAdminReq(w, r) {
		return
	}
	j := getExportJob(r.URL.Query().Get("id"))
	if j == nil {
		writeJSON(w, map[string]string{"status": "ok"})
		return
	}
	j.update(func(j *exportJob) {
		if j.State == "running" {
			j.State = "canceled"
		}
	})
	removeExportJob(j) // отменяет контекст и удаляет всё содержимое
	writeJSON(w, map[string]string{"status": "ok"})
}

func adminExportDownload(w http.ResponseWriter, r *http.Request) {
	if !isAdminReq(w, r) {
		return
	}
	j := getExportJob(r.URL.Query().Get("id"))
	if j == nil {
		http.Error(w, "Экспорт не найден или уже скачан", 404)
		return
	}
	j.mu.Lock()
	if j.State != "ready" || j.Downloading {
		j.mu.Unlock()
		http.Error(w, "Экспорт не готов", 409)
		return
	}
	j.Downloading = true
	path, size, name := j.Path, j.Size, j.FileName
	j.mu.Unlock()

	f, err := os.Open(path)
	if err != nil {
		j.update(func(j *exportJob) { j.Downloading = false })
		http.Error(w, "Файл не найден", 404)
		return
	}
	defer f.Close()
	w.Header().Set("Content-Type", "application/zip")
	w.Header().Set("Content-Length", strconv.FormatInt(size, 10))
	w.Header().Set("Content-Disposition", `attachment; filename="`+name+`"`)
	w.Header().Set("Cache-Control", "no-store")
	n, err := io.Copy(w, f)
	if err == nil && n == size {
		f.Close()
		removeExportJob(j) // скачано полностью — удаляем с сервера
		return
	}
	j.update(func(j *exportJob) { j.Downloading = false; j.lastPoll = time.Now() })
}

// ── Экспорт: сборка ──────────────────────────────────────────────────────────

const (
	exportSearchPart = 20000 // записей в одном файле поискового индекса
)

type mediaEnt struct {
	abs  string
	size int64
}

type pageInfo struct {
	N     int
	First int64
	Last  int64
}

type pairOut struct {
	bodies      []string
	pages       []pageInfo
	days        [][]interface{}
	search      []string
	count       int
	first, last time.Time
}

type exportMeta struct {
	A           string          `json:"a"`
	B           string          `json:"b"`
	Total       int             `json:"total"`
	Pages       int             `json:"pages"`
	First       int64           `json:"first"`
	Last        int64           `json:"last"`
	Pg          [][]int64       `json:"pg"`
	Days        [][]interface{} `json:"days"`
	SearchParts int             `json:"searchParts"`
	Off         int             `json:"off"`
	TZ          string          `json:"tz"`
	From        int64           `json:"from"`
	To          int64           `json:"to"`
	Exported    int64           `json:"exported"`
}

func pairQueries(a, b string, from, to time.Time, hasFrom, hasTo bool) (func() *gorm.DB, func() *gorm.DB) {
	mq := func() *gorm.DB {
		q := db.Model(&Message{}).Where("((LOWER(sender)=LOWER(?) AND LOWER(receiver)=LOWER(?)) OR (LOWER(sender)=LOWER(?) AND LOWER(receiver)=LOWER(?))) AND is_deleted = ?", a, b, b, a, false)
		if hasFrom {
			q = q.Where("timestamp >= ?", from)
		}
		if hasTo {
			q = q.Where("timestamp < ?", to)
		}
		return q
	}
	cq := func() *gorm.DB {
		q := db.Model(&CallLog{}).Where("((LOWER(caller)=LOWER(?) AND LOWER(target)=LOWER(?)) OR (LOWER(caller)=LOWER(?) AND LOWER(target)=LOWER(?)))", a, b, b, a)
		if hasFrom {
			q = q.Where("started_at >= ?", from)
		}
		if hasTo {
			q = q.Where("started_at < ?", to)
		}
		return q
	}
	return mq, cq
}

func exportRedirectHTML(target string, keepQuery bool) string {
	base, hash := target, ""
	if i := strings.Index(target, "#"); i >= 0 {
		base, hash = target[:i], target[i:]
	}
	js := "location.replace(" + strconv.Quote(target) + ")"
	if keepQuery {
		js = "location.replace(" + strconv.Quote(base) + "+location.search+" + strconv.Quote(hash) + ")"
	}
	return `<!DOCTYPE html><html><head><meta charset="UTF-8"><title>Переписка</title><meta http-equiv="refresh" content="1;url=` + target +
		`"><script>` + js + `</script></head><body style="background:#0f0c0a;color:#ccc;font-family:sans-serif;text-align:center;padding:40px"><a style="color:#f5a56f" href="` +
		target + `">Открыть переписку</a></body></html>`
}

func runExport(ctx context.Context, j *exportJob, pairs [][2]string, from, to time.Time, hasFrom, hasTo bool) {
	dir := filepath.Join(exportTmpDir, j.ID)
	fail := func(err error) {
		os.RemoveAll(dir)
		j.update(func(j *exportJob) {
			if ctx.Err() != nil {
				j.State = "canceled"
			} else {
				j.State = "error"
				j.Err = err.Error()
			}
		})
	}
	defer func() {
		if rec := recover(); rec != nil {
			log.Printf("[Export] panic: %v", rec)
			fail(fmt.Errorf("внутренняя ошибка сервера"))
		}
	}()
	if err := os.MkdirAll(dir, 0o755); err != nil {
		fail(err)
		return
	}
	multi := len(pairs) > 1
	rootRel := "../"
	if multi {
		rootRel = "../../../"
	}
	prefix := rootRel + "data/"

	var total int64
	for _, p := range pairs {
		mq, cq := pairQueries(p[0], p[1], from, to, hasFrom, hasTo)
		var c1, c2 int64
		mq().Count(&c1)
		cq().Count(&c2)
		total += c1 + c2
	}
	if total == 0 {
		fail(fmt.Errorf("в выбранном диапазоне нет сообщений и звонков"))
		return
	}
	j.update(func(j *exportJob) { j.MsgsTotal = total; j.Phase = "scan" })

	type docT struct {
		a, b string
		out  *pairOut
	}
	media := map[string]mediaEnt{}
	var docs []docT
	for i, p := range pairs {
		if ctx.Err() != nil {
			fail(ctx.Err())
			return
		}
		out, err := renderPairBody(ctx, j, p[0], p[1], from, to, hasFrom, hasTo, prefix, media, filepath.Join(dir, fmt.Sprintf("p%d", i)))
		if err != nil {
			fail(err)
			return
		}
		if out.count == 0 {
			continue
		}
		docs = append(docs, docT{p[0], p[1], out})
	}
	if len(docs) == 0 {
		fail(fmt.Errorf("нет данных для экспорта"))
		return
	}

	var bytesTotal int64
	names := make([]string, 0, len(media))
	for rel, e := range media {
		bytesTotal += e.size
		names = append(names, rel)
	}
	sort.Strings(names)
	j.update(func(j *exportJob) {
		j.Phase = "pack"
		j.FilesTotal = int64(len(names))
		j.BytesTotal = bytesTotal
		j.Current = ""
	})

	of, err := os.Create(filepath.Join(dir, "out.zip.part"))
	if err != nil {
		fail(err)
		return
	}
	bw := bufio.NewWriterSize(of, 1<<20)
	zw := zip.NewWriter(bw)
	onBytes := func(n int64) { j.update(func(j *exportJob) { j.BytesDone += n }) }
	abort := func(err error) { of.Close(); fail(err) }

	writeEntry := func(name string, fill func(w io.Writer) error) error {
		w, err := zw.CreateHeader(&zip.FileHeader{Name: name, Method: zip.Deflate, Modified: time.Now()})
		if err != nil {
			return err
		}
		return fill(w)
	}
	copyFile := func(w io.Writer, path string) error {
		f, err := os.Open(path)
		if err != nil {
			return err
		}
		defer f.Close()
		_, err = copyCtx(ctx, w, f, nil)
		return err
	}
	writeStr := func(name, s string) error {
		return writeEntry(name, func(w io.Writer) error { _, err := io.WriteString(w, s); return err })
	}

	if err := writeStr("assets/app.css", exportAppCSS+exportFixCSS); err != nil {
		abort(err)
		return
	}
	if err := writeStr("assets/app.js", exportAppJS); err != nil {
		abort(err)
		return
	}

	_, zoff := time.Now().Zone()
	zname, _ := time.Now().Zone()
	type mailChat struct {
		P string `json:"p"`
		F string `json:"f"`
		N int    `json:"n"`
		L int64  `json:"l"`
	}
	type mailUser struct {
		U     string     `json:"u"`
		Chats []mailChat `json:"chats"`
	}
	mailUsers := map[string]*mailUser{}
	var mailOrder []string
	folderOf := map[string]string{}
	usedFolders := map[string]bool{}
	folderFor := func(u string) string {
		k := strings.ToLower(u)
		if f, ok := folderOf[k]; ok {
			return f
		}
		base := safeFSName(u)
		f := base
		for i := 2; usedFolders[strings.ToLower(f)]; i++ {
			f = fmt.Sprintf("%s_%d", base, i)
		}
		usedFolders[strings.ToLower(f)] = true
		folderOf[k] = f
		return f
	}
	usedChatDirs := map[string]bool{}
	stubNames := map[string]bool{}

	for _, d := range docs {
		base := ""
		chatDir := ""
		if multi {
			chatDir = safeFSName(d.a) + "__" + safeFSName(d.b)
			for i := 2; usedChatDirs[strings.ToLower(chatDir)]; i++ {
				chatDir = fmt.Sprintf("%s__%s_%d", safeFSName(d.a), safeFSName(d.b), i)
			}
			usedChatDirs[strings.ToLower(chatDir)] = true
			base = "chats/" + chatDir + "/"
		}
		out := d.out
		nPages := len(out.bodies)
		for pi, body := range out.bodies {
			n := pi + 1
			body := body
			err := writeEntry(fmt.Sprintf("%spages/page_%04d.html", base, n), func(w io.Writer) error {
				if _, err := io.WriteString(w, exportPageHead(rootRel)); err != nil {
					return err
				}
				if err := copyFile(w, body); err != nil {
					return err
				}
				_, err := io.WriteString(w, exportPageFoot(n, rootRel))
				return err
			})
			if err != nil {
				abort(err)
				return
			}
		}
		meta := exportMeta{A: d.a, B: d.b, Total: out.count, Pages: nPages, First: out.first.Unix(), Last: out.last.Unix(),
			Days: out.days, SearchParts: len(out.search), Off: zoff, TZ: zname, Exported: time.Now().Unix()}
		for _, pg := range out.pages {
			meta.Pg = append(meta.Pg, []int64{pg.First, pg.Last, int64(pg.N)})
		}
		if hasFrom {
			meta.From = from.Unix()
		}
		if hasTo {
			meta.To = to.Unix()
		}
		mb, _ := json.Marshal(meta)
		if err := writeStr(base+"pages/meta.js", "window.__META="+string(mb)+";\n"); err != nil {
			abort(err)
			return
		}
		for k, sp := range out.search {
			sp := sp
			if err := writeEntry(fmt.Sprintf("%spages/search_%d.js", base, k), func(w io.Writer) error { return copyFile(w, sp) }); err != nil {
				abort(err)
				return
			}
		}
		if err := writeStr(base+"index.html", exportRedirectHTML(fmt.Sprintf("pages/page_%04d.html#end", nPages), true)); err != nil {
			abort(err)
			return
		}
		if !multi {
			continue
		}
		for _, viewerIsA := range []bool{true, false} {
			viewer, partner, v := d.a, d.b, 0
			if !viewerIsA {
				viewer, partner, v = d.b, d.a, 1
			}
			folder := folderFor(viewer)
			fname := safeFSName(partner) + ".html"
			for i := 2; stubNames[folder+"/"+fname]; i++ {
				fname = fmt.Sprintf("%s_%d.html", safeFSName(partner), i)
			}
			stubNames[folder+"/"+fname] = true
			link := "chats/" + url.PathEscape(chatDir) + "/index.html?v=" + strconv.Itoa(v)
			if err := writeStr(folder+"/"+fname, exportRedirectHTML("../"+link, false)); err != nil {
				abort(err)
				return
			}
			mu := mailUsers[strings.ToLower(viewer)]
			if mu == nil {
				mu = &mailUser{U: viewer}
				mailUsers[strings.ToLower(viewer)] = mu
				mailOrder = append(mailOrder, strings.ToLower(viewer))
			}
			mu.Chats = append(mu.Chats, mailChat{P: partner, F: link, N: out.count, L: out.last.Unix()})
		}
	}
	if multi {
		sort.Strings(mailOrder)
		list := make([]*mailUser, 0, len(mailOrder))
		for _, k := range mailOrder {
			list = append(list, mailUsers[k])
		}
		js, _ := json.Marshal(list)
		if err := writeStr("mail.html", strings.Replace(exportMailHTML, "/*DATA*/[]", string(js), 1)); err != nil {
			abort(err)
			return
		}
	}

	for _, rel := range names {
		if ctx.Err() != nil {
			abort(ctx.Err())
			return
		}
		e := media[rel]
		j.update(func(j *exportJob) { j.Current = filepath.Base(rel) })
		err := addZipFile(ctx, zw, e.abs, "data/"+rel, onBytes)
		if err == errSkipFile {
			j.update(func(j *exportJob) { j.Missing++; j.BytesDone += e.size; j.FilesDone++ })
			continue
		}
		if err != nil {
			abort(err)
			return
		}
		j.update(func(j *exportJob) { j.FilesDone++ })
	}
	if err := zw.Close(); err != nil {
		abort(err)
		return
	}
	if err := bw.Flush(); err != nil {
		abort(err)
		return
	}
	of.Sync()
	of.Close()
	final := filepath.Join(dir, "out.zip")
	if err := os.Rename(filepath.Join(dir, "out.zip.part"), final); err != nil {
		fail(err)
		return
	}
	for _, d := range docs {
		for _, p := range d.out.bodies {
			os.Remove(p)
		}
		for _, p := range d.out.search {
			os.Remove(p)
		}
	}
	st, err := os.Stat(final)
	if err != nil {
		fail(err)
		return
	}
	if ctx.Err() != nil {
		fail(ctx.Err())
		return
	}
	j.update(func(j *exportJob) {
		j.State = "ready"
		j.Path = final
		j.Size = st.Size()
		j.Current = ""
		j.lastPoll = time.Now()
	})
}

// ── Экспорт: рендер диалога в страницы ───────────────────────────────────────

type renderState struct {
	prefix    string
	media     map[string]mediaEnt
	a         string
	workBase  string
	out       *pairOut
	f         *os.File
	bw        *bufio.Writer
	pageN     int
	pageCount int
	pageFirst time.Time
	pageLast  time.Time
	lastDay   string
	daySeen   map[string]bool
	callSeq   int
	sf        *os.File
	sbw       *bufio.Writer
	sCount    int
	sParts    int
	err       error
}

type callView struct {
	Caller, Target           string
	At                       time.Time
	Dur                      int
	HasDur, Video            bool
	Status, ConnType         string
	CallerAudio, TargetAudio string
}

// begin открывает страницу (если нужно) и разделитель дня.
func (rc *renderState) begin(t time.Time) {
	if rc.bw == nil {
		rc.pageN++
		path := fmt.Sprintf("%s_%04d.body", rc.workBase, rc.pageN)
		f, err := os.Create(path)
		if err != nil {
			rc.err = err
			rc.bw = bufio.NewWriter(io.Discard)
		} else {
			rc.f = f
			rc.bw = bufio.NewWriterSize(f, 256*1024)
			rc.out.bodies = append(rc.out.bodies, path)
		}
		rc.pageCount = 0
		rc.lastDay = ""
		rc.pageFirst = t
	}
	day := t.In(time.Local).Format("2006-01-02")
	if day != rc.lastDay {
		rc.lastDay = day
		fmt.Fprintf(rc.bw, "<div class=\"ds\" data-d=\"%s\"><span>%s</span></div>\n", day, ruDate(t))
		if !rc.daySeen[day] {
			rc.daySeen[day] = true
			rc.out.days = append(rc.out.days, []interface{}{day, rc.pageN})
		}
	}
}

func (rc *renderState) closePage() {
	if rc.bw == nil {
		return
	}
	if err := rc.bw.Flush(); err != nil && rc.err == nil {
		rc.err = err
	}
	if rc.f != nil {
		rc.f.Close()
	}
	rc.out.pages = append(rc.out.pages, pageInfo{N: rc.pageCount, First: rc.pageFirst.Unix(), Last: rc.pageLast.Unix()})
	rc.bw, rc.f = nil, nil
}

func (rc *renderState) end(t time.Time) {
	rc.pageCount++
	rc.pageLast = t
	rc.out.count++
	if rc.pageCount >= exportPageSize {
		rc.closePage()
	}
}

func (rc *renderState) addSearch(id int64, t time.Time, side int, kind, text, att string) {
	if rc.sbw == nil {
		path := fmt.Sprintf("%s_s%d.js", rc.workBase, rc.sParts)
		f, err := os.Create(path)
		if err != nil {
			rc.err = err
			return
		}
		rc.sf = f
		rc.sbw = bufio.NewWriterSize(f, 128*1024)
		rc.out.search = append(rc.out.search, path)
		fmt.Fprintf(rc.sbw, "window.__SP=window.__SP||{};window.__SP[%d]=[\n", rc.sParts)
		rc.sCount = 0
	}
	if rs := []rune(text); len(rs) > 1500 {
		text = string(rs[:1500])
	}
	b, _ := json.Marshal([]interface{}{rc.pageN, id, t.Unix(), side, kind, text, att})
	if rc.sCount > 0 {
		rc.sbw.WriteString(",\n")
	}
	rc.sbw.Write(b)
	rc.sCount++
	if rc.sCount >= exportSearchPart {
		rc.closeSearch()
	}
}

func (rc *renderState) closeSearch() {
	if rc.sbw == nil {
		return
	}
	rc.sbw.WriteString("\n];\n")
	rc.sbw.Flush()
	rc.sf.Close()
	rc.sbw, rc.sf = nil, nil
	rc.sParts++
}

func extKind(lt, ext string) string {
	switch {
	case strings.Contains(lt, "image"):
		return "image"
	case strings.Contains(lt, "video"):
		return "video"
	case strings.Contains(lt, "audio"):
		return "audio"
	}
	switch ext {
	case ".jpg", ".jpeg", ".png", ".gif", ".webp", ".bmp", ".svg", ".heic":
		return "image"
	case ".mp4", ".webm", ".mov", ".mkv", ".avi":
		return "video"
	case ".mp3", ".ogg", ".opus", ".m4a", ".aac", ".wav", ".flac":
		return "audio"
	}
	return "file"
}

// mediaHTML возвращает (вид, html, относительный путь в data/ либо "").
func (rc *renderState) mediaHTML(u, t string) (string, string, string) {
	abs := getSafeUploadPath(u)
	if abs == "" {
		return "file", `<div class="miss">📎 файл недоступен</div>`, ""
	}
	name := filepath.Base(abs)
	st, err := os.Stat(abs)
	if err != nil || !st.Mode().IsRegular() {
		return "file", `<div class="miss">📎 ` + escHTML(name) + ` — файл удалён на сервере</div>`, ""
	}
	absUp, _ := filepath.Abs(UploadDir)
	rel, err := filepath.Rel(absUp, abs)
	if err != nil || strings.HasPrefix(rel, "..") {
		return "file", `<div class="miss">📎 файл недоступен</div>`, ""
	}
	rel = filepath.ToSlash(rel)
	rc.media[rel] = mediaEnt{abs: abs, size: st.Size()}
	src := rc.prefix + escURLPath(rel)
	kind := extKind(strings.ToLower(t), strings.ToLower(filepath.Ext(name)))
	switch kind {
	case "image":
		return kind, `<a class="lb" href="` + src + `"><img loading="lazy" src="` + src + `" alt=""></a>`, rel
	case "video":
		return kind, `<video controls preload="metadata" playsinline src="` + src + `"></video>`, rel
	case "audio":
		return kind, `<audio controls preload="none" src="` + src + `"></audio>`, rel
	}
	return kind, `<a class="fl" href="` + src + `" download="` + escHTML(name) + `"><span class="ic">📎</span><span class="fn">` +
		escHTML(name) + `</span><span class="sz">` + exportHumanSize(st.Size()) + `</span></a>`, rel
}

// audioSrc: путь к записи внутри архива (src для <audio>) и относительный путь в data/.
func (rc *renderState) audioSrc(u string) (string, string) {
	abs := getSafeUploadPath(u)
	if abs == "" {
		return "", ""
	}
	st, err := os.Stat(abs)
	if err != nil || !st.Mode().IsRegular() {
		return "", ""
	}
	absUp, _ := filepath.Abs(UploadDir)
	rel, err := filepath.Rel(absUp, abs)
	if err != nil || strings.HasPrefix(rel, "..") {
		return "", ""
	}
	rel = filepath.ToSlash(rel)
	rc.media[rel] = mediaEnt{abs: abs, size: st.Size()}
	return rc.prefix + escURLPath(rel), rel
}

func fmtDur(sec int) string {
	return fmt.Sprintf("%02d:%02d", sec/60, sec%60)
}

func callTitle(cv callView) (string, string) {
	title := "Звонок"
	if cv.Video {
		title = "Видеозвонок"
	}
	sub := ""
	switch {
	case cv.HasDur && cv.Dur > 0:
		sub = "Длительность " + fmtDur(cv.Dur)
	case cv.HasDur:
		sub = "Пропущенный / не состоялся"
	case cv.Status == "rejected" || cv.Status == "declined":
		sub = "Отклонён"
	case cv.Status == "missed":
		sub = "Пропущенный"
	case cv.Status == "active" || cv.Status == "answered":
		sub = "В процессе"
	default:
		sub = "Завершён"
	}
	return title, sub
}

func (rc *renderState) callHTML(cv callView, id int64) (string, []string) {
	var sb strings.Builder
	var rels []string
	title, sub := callTitle(cv)
	ic := "📞"
	if cv.Video {
		ic = "📹"
	}
	fmt.Fprintf(&sb, `<div class="m call" data-k="call" id="m%d"><div class="cb"><div class="ci">%s</div><div class="cx"><div class="ct">%s</div><div class="cs">%s → %s · %s · %s</div>`,
		id, ic, title, escHTML(cv.Caller), escHTML(cv.Target), sub, cv.At.In(time.Local).Format("15:04"))
	var tr strings.Builder
	tracks := 0
	for _, ar := range []struct{ who, u string }{{cv.Caller, cv.CallerAudio}, {cv.Target, cv.TargetAudio}} {
		if ar.u == "" {
			continue
		}
		src, rel := rc.audioSrc(ar.u)
		if rel == "" {
			fmt.Fprintf(&tr, `<div class="miss">Запись %s недоступна</div>`, escHTML(ar.who))
			continue
		}
		rels = append(rels, rel)
		tracks++
		fmt.Fprintf(&tr, `<div class="ctr"><button class="cpb mini" data-a="s" title="Воспроизвести только эту запись"></button><span class="cpn" title="%s">%s</span>`+
			`<input type="range" class="cps" min="0" max="1000" value="0"><a class="cdl" href="%s" download title="Скачать"></a>`+
			`<audio class="cpa" preload="none" src="%s"></audio></div>`, escHTML(ar.who), escHTML(ar.who), src, src)
	}
	if tracks > 0 {
		dtxt := "--:--"
		if cv.Dur > 0 {
			dtxt = fmtDur(cv.Dur)
		}
		fmt.Fprintf(&sb, `<div class="cpl" data-dur="%d"><div class="cm"><button class="cpb" data-a="m" title="Воспроизвести обе записи одновременно"></button>`+
			`<span class="cpt">00:00</span><input type="range" class="cps" min="0" max="1000" value="0"><span class="cpd">%s</span></div>%s</div>`, cv.Dur, dtxt, tr.String())
	} else {
		sb.WriteString(tr.String())
	}
	sb.WriteString(`</div></div></div>` + "\n")
	return sb.String(), rels
}

func (rc *renderState) writeCall(cv callView, id int64) {
	rc.begin(cv.At)
	if id == 0 {
		rc.callSeq++
		id = -int64(rc.callSeq)
	}
	h, rels := rc.callHTML(cv, id)
	rc.bw.WriteString(h)
	title, sub := callTitle(cv)
	side := 0
	if !strings.EqualFold(cv.Caller, rc.a) {
		side = 1
	}
	rc.addSearch(id, cv.At, side, "c", title+" · "+sub+" · "+cv.Caller+" → "+cv.Target, strings.Join(rels, "|"))
	rc.end(cv.At)
}

func callViewFromLog(c CallLog) callView {
	cv := callView{Caller: c.Caller, Target: c.Target, At: c.StartedAt, Video: c.IsVideo, Status: c.Status,
		CallerAudio: c.CallerAudio, TargetAudio: c.TargetAudio}
	if c.EndedAt != nil && c.EndedAt.After(c.StartedAt) {
		cv.Dur = int(c.EndedAt.Sub(c.StartedAt).Seconds()) // запасная длительность для плеера
	}
	return cv
}

func msgSnippet(x Message) string {
	if x.MediaType == "call" {
		return "<b>" + escHTML(x.Sender) + "</b>📞 Звонок"
	}
	t := strings.TrimSpace(x.Text)
	if t == "" && x.MediaURL != "" {
		t = "📎 Медиа"
	}
	rs := []rune(t)
	if len(rs) > 120 {
		t = string(rs[:120]) + "…"
	}
	return "<b>" + escHTML(x.Sender) + "</b>" + escHTML(t)
}

func linkify(s string) string {
	e := escHTML(s)
	e = exportURLRe.ReplaceAllStringFunc(e, func(u string) string {
		return `<a href="` + u + `" target="_blank" rel="noopener">` + u + `</a>`
	})
	return strings.ReplaceAll(e, "\n", "<br>")
}

func kindCode(k string) string {
	switch k {
	case "image":
		return "i"
	case "video":
		return "v"
	case "audio":
		return "a"
	case "file":
		return "f"
	}
	return "t"
}

func (rc *renderState) message(m Message, replies map[uint]string) {
	if m.MediaType == "call" {
		var st map[string]interface{}
		_ = json.Unmarshal([]byte(m.Text), &st)
		cv := callView{Caller: m.Sender, Target: m.Receiver, At: m.Timestamp, Status: "ended"}
		if id, _ := st["call_id"].(string); id != "" {
			var c CallLog
			if db.Where("call_id = ?", id).First(&c).Error == nil {
				cv = callViewFromLog(c)
				cv.At = m.Timestamp
			}
		}
		if d, ok := st["dur"].(float64); ok {
			cv.Dur, cv.HasDur = int(d), true
		} else if d, ok := st["duration"].(float64); ok {
			cv.Dur, cv.HasDur = int(d), true
		}
		if v, ok := st["video"].(bool); ok {
			cv.Video = v
		}
		rc.writeCall(cv, int64(m.ID))
		return
	}
	rc.begin(m.Timestamp)
	bw := rc.bw
	side := 0
	if !strings.EqualFold(m.Sender, rc.a) {
		side = 1
	}
	var mediaParts, rels []string
	kind := "text"
	if m.MediaURL != "" {
		urls := strings.Split(m.MediaURL, "|")
		types := strings.Split(m.MediaType, "|")
		for i, u := range urls {
			if strings.TrimSpace(u) == "" {
				continue
			}
			t := ""
			if i < len(types) {
				t = types[i]
			} else if len(types) > 0 {
				t = types[0]
			}
			k, h, rel := rc.mediaHTML(u, t)
			if len(mediaParts) == 0 {
				kind = k
			}
			if rel != "" {
				rels = append(rels, rel)
			}
			mediaParts = append(mediaParts, h)
		}
	}
	fmt.Fprintf(bw, `<div class="m u%d" data-k="%s" id="m%d"><div class="b"><div class="nm">%s</div>`, side, kind, m.ID, escHTML(m.Sender))
	if m.ReplyToID != nil {
		if s := replies[*m.ReplyToID]; s != "" {
			fmt.Fprintf(bw, `<div class="rp" data-r="%d">%s</div>`, *m.ReplyToID, s)
		}
	}
	if len(mediaParts) > 0 {
		bw.WriteString(`<div class="md">` + strings.Join(mediaParts, "") + `</div>`)
	}
	if strings.TrimSpace(m.Text) != "" {
		bw.WriteString(`<div class="tx">` + linkify(m.Text) + `</div>`)
	}
	tk := "✓"
	cls := ""
	if m.IsRead {
		tk, cls = "✓✓", " r"
	} else if m.IsDelivered {
		tk = "✓✓"
	}
	ed := ""
	if m.IsEdited {
		ed = `<span class="ed">изменено</span>`
	}
	fmt.Fprintf(bw, `<div class="ft">%s<span class="tm" title="%s">%s</span><span class="tk%s">%s</span></div></div></div>`+"\n",
		ed, m.Timestamp.In(time.Local).Format("02.01.2006 15:04:05"), m.Timestamp.In(time.Local).Format("15:04"), cls, tk)
	if strings.TrimSpace(m.Text) != "" || len(rels) > 0 {
		rc.addSearch(int64(m.ID), m.Timestamp, side, kindCode(kind), m.Text, strings.Join(rels, "|"))
	}
	rc.end(m.Timestamp)
}

func renderPairBody(ctx context.Context, j *exportJob, a, b string, from, to time.Time, hasFrom, hasTo bool,
	prefix string, media map[string]mediaEnt, workBase string) (*pairOut, error) {
	out := &pairOut{}
	rc := &renderState{prefix: prefix, media: media, a: a, workBase: workBase, out: out, daySeen: map[string]bool{}}
	defer func() {
		if rc.f != nil {
			rc.f.Close()
		}
		if rc.sf != nil {
			rc.sf.Close()
		}
	}()
	mq, cq := pairQueries(a, b, from, to, hasFrom, hasTo)

	var calls []CallLog
	cq().Order("started_at asc, id asc").Find(&calls)
	callMsgIDs := map[string]bool{}
	var cms []Message
	mq().Where("media_type = ?", "call").Select("id, text").Find(&cms)
	for _, cm := range cms {
		var st map[string]interface{}
		if json.Unmarshal([]byte(cm.Text), &st) == nil {
			if id, _ := st["call_id"].(string); id != "" {
				callMsgIDs[id] = true
			}
		}
	}
	var standalone []CallLog
	for _, c := range calls {
		if !callMsgIDs[c.CallID] {
			standalone = append(standalone, c)
		}
	}
	extra := int64(len(calls) - len(standalone))

	var first, last time.Time
	touch := func(t time.Time) {
		if first.IsZero() || t.Before(first) {
			first = t
		}
		if t.After(last) {
			last = t
		}
	}
	ci := 0
	flushCalls := func(until time.Time, all bool) {
		for ci < len(standalone) && (all || !standalone[ci].StartedAt.After(until)) {
			c := standalone[ci]
			ci++
			rc.writeCall(callViewFromLog(c), 0)
			touch(c.StartedAt)
			j.update(func(j *exportJob) { j.MsgsDone++ })
		}
	}

	replies := map[uint]string{}
	var lastID uint
	haveCur := false
	for {
		if err := ctx.Err(); err != nil {
			return out, err
		}
		q := mq()
		if haveCur {
			q = q.Where(curNewer, lastID, lastID, lastID)
		}
		var batch []Message
		if err := q.Order("timestamp asc, id asc").Limit(500).Find(&batch).Error; err != nil {
			return out, err
		}
		if len(batch) == 0 {
			break
		}
		var need []uint
		for _, m := range batch {
			if m.ReplyToID != nil {
				if _, ok := replies[*m.ReplyToID]; !ok {
					need = append(need, *m.ReplyToID)
				}
			}
		}
		if len(need) > 0 {
			var rm []Message
			db.Where("id IN ?", need).Find(&rm)
			for _, x := range rm {
				replies[x.ID] = msgSnippet(x)
			}
			for _, id := range need {
				if _, ok := replies[id]; !ok {
					replies[id] = ""
				}
			}
		}
		for _, m := range batch {
			flushCalls(m.Timestamp, false)
			rc.message(m, replies)
			touch(m.Timestamp)
			if rc.err != nil {
				return out, rc.err
			}
		}
		lastID = batch[len(batch)-1].ID
		haveCur = true
		n := int64(len(batch))
		j.update(func(j *exportJob) { j.MsgsDone += n })
	}
	flushCalls(time.Time{}, true)
	j.update(func(j *exportJob) { j.MsgsDone += extra })
	rc.closePage()
	rc.closeSearch()
	out.first, out.last = first, last
	return out, rc.err
}

// ── Экспорт: шаблоны страниц ─────────────────────────────────────────────────

func exportPageHead(rootRel string) string {
	return `<!DOCTYPE html><html lang="ru"><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">` +
		`<meta name="color-scheme" content="dark light"><title>Переписка</title><link rel="stylesheet" href="` + rootRel + `assets/app.css"></head><body>` +
		`<header id="top"></header><div id="res" hidden></div><div id="cal" hidden></div><div class="pn" id="pnT"></div><main id="msgs">` + "\n"
}

func exportPageFoot(n int, rootRel string) string {
	return `</main><div class="pn" id="pnB"></div><div class="foot" id="foot"></div>` +
		`<button id="fab" class="fab" hidden title="К последним сообщениям"></button>` +
		`<div id="lb" hidden><button class="lx" data-a="x"></button><button class="ln lp" data-a="p"></button><button class="ln lnx" data-a="n"></button>` +
		`<img alt=""><div class="lbar"><span class="cnt"></span><a class="dl" download></a></div></div>` +
		`<noscript><p style="padding:20px">Для работы навигации и поиска нужен JavaScript.</p></noscript>` +
		`<script src="meta.js"></script><script>window.__PAGE={n:` + strconv.Itoa(n) + `,root:` + strconv.Quote(rootRel) + `};</script>` +
		`<script src="` + rootRel + `assets/app.js"></script></body></html>`
}

const exportAppCSS = `:root{--bg:#0f0c0a;--bg2:#17120f;--panel:#1d1713;--panel2:#271f19;--brd:#33291f;--txt:#f6eee8;--txt2:#cfc4ba;--txt3:#9a9086;--acc:#d9622b;--acc2:#f5a56f;--out:#7d2f0f;--outb:#a8431a;--outt:#fff2ea;--hh:120px;--sh:0 8px 30px rgba(0,0,0,.45)}
html[data-theme=light]{--bg:#f5f0eb;--bg2:#fff;--panel:#fff;--panel2:#f1eae3;--brd:#e4dacf;--txt:#231911;--txt2:#54463a;--txt3:#8b7d70;--acc:#c4511a;--acc2:#b4491a;--out:#ffe2d0;--outb:#f2c3a5;--outt:#3a1b0b;--sh:0 8px 30px rgba(60,30,10,.18)}
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}html{scroll-behavior:auto}
body{margin:0;background:radial-gradient(1000px 500px at 10% -10%,rgba(217,98,43,.13),transparent 60%),var(--bg);color:var(--txt);font:15px/1.5 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;min-height:100vh}
a{color:var(--acc2)}button{font:inherit;color:inherit;cursor:pointer}
.ic{width:18px;height:18px;flex-shrink:0;vertical-align:-4px}
#top{position:sticky;top:0;z-index:30;background:color-mix(in srgb,var(--bg) 86%,transparent);backdrop-filter:blur(16px);-webkit-backdrop-filter:blur(16px);border-bottom:1px solid var(--brd);padding-top:env(safe-area-inset-top)}
#top .in{max-width:880px;margin:0 auto;padding:10px 14px 8px}
.r1{display:flex;align-items:center;gap:12px}.ttl{flex:1;min-width:0}
.ttl h1{margin:0;font-size:17px;line-height:1.2;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.sub{font-size:12px;color:var(--txt3);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.av{width:40px;height:40px;border-radius:50%;display:inline-flex;align-items:center;justify-content:center;font-weight:700;color:#fff;flex-shrink:0}
.acts{display:flex;gap:6px}
.ib{width:38px;height:38px;border-radius:12px;border:1px solid var(--brd);background:var(--panel);display:inline-flex;align-items:center;justify-content:center;color:var(--txt2)}
.ib:hover,.ib.on{border-color:var(--acc);color:var(--acc2)}
.r2{display:flex;gap:8px;margin-top:9px;align-items:center}
.sb{flex:1;min-width:0;display:flex;align-items:center;gap:8px;background:var(--panel);border:1px solid var(--brd);border-radius:12px;padding:0 10px;height:40px}
.sb:focus-within{border-color:var(--acc);box-shadow:0 0 0 3px color-mix(in srgb,var(--acc) 25%,transparent)}
.sb input{flex:1;min-width:0;background:transparent;border:0;outline:0;color:var(--txt);font:inherit;font-size:15px}
.sb .ic{color:var(--txt3)}.sb button{border:0;background:transparent;color:var(--txt3);padding:4px;display:flex}
.chips{display:flex;gap:6px;overflow-x:auto;scrollbar-width:none;max-width:52%}.chips::-webkit-scrollbar{display:none}
.chip{border:1px solid var(--brd);background:var(--panel);color:var(--txt2);border-radius:999px;padding:6px 12px;font-size:13px;white-space:nowrap}
.chip.on{background:var(--acc);border-color:var(--acc);color:#fff}
@media(max-width:640px){.r2{flex-wrap:wrap}.chips{max-width:100%;width:100%}}
#res{position:fixed;left:50%;transform:translateX(-50%);top:calc(var(--hh) + 6px);width:min(860px,calc(100vw - 16px));max-height:calc(100vh - var(--hh) - 24px);overflow:auto;background:var(--panel);border:1px solid var(--brd);border-radius:16px;box-shadow:var(--sh);z-index:40;overscroll-behavior:contain}
.rhd{position:sticky;top:0;background:var(--panel);display:flex;align-items:center;gap:10px;padding:10px 14px;border-bottom:1px solid var(--brd);font-size:13px;color:var(--txt2);z-index:1}
.rhd b{color:var(--txt)}.rhd .sp{flex:1}.rhd button{border:0;background:transparent;color:var(--txt3)}
.ri{display:flex;gap:11px;padding:10px 14px;text-decoration:none;color:var(--txt);border-bottom:1px solid var(--brd);align-items:flex-start}
.ri:last-of-type{border-bottom:0}.ri:hover,.ri.sel{background:var(--panel2)}
.ri .av{width:34px;height:34px;font-size:14px}.rb{flex:1;min-width:0}
.rh{display:flex;gap:8px;align-items:baseline;font-size:12px;color:var(--txt3)}.rh b{color:var(--acc2);font-size:13px}.rh .rk{margin-left:auto;background:var(--panel2);border-radius:6px;padding:1px 7px}
.rs{font-size:14px;color:var(--txt);word-break:break-word;display:-webkit-box;-webkit-line-clamp:3;-webkit-box-orient:vertical;overflow:hidden}
.ri img{width:54px;height:54px;object-fit:cover;border-radius:8px;flex-shrink:0}
mark{background:#ffd84a;color:#2a1c00;border-radius:3px;padding:0 1px}
.rmore{display:block;width:calc(100% - 28px);margin:10px 14px;padding:10px;border-radius:10px;border:1px solid var(--brd);background:var(--panel2);text-align:center}
.rempty{padding:34px 16px;text-align:center;color:var(--txt3)}
#cal{position:fixed;right:max(8px,calc((100vw - 880px)/2 + 8px));top:calc(var(--hh) + 6px);width:312px;max-width:calc(100vw - 16px);background:var(--panel);border:1px solid var(--brd);border-radius:16px;box-shadow:var(--sh);z-index:45;padding:12px}
.ch{display:flex;align-items:center;gap:6px;margin-bottom:8px}.ch select{flex:1;background:var(--panel2);border:1px solid var(--brd);color:var(--txt);border-radius:8px;padding:6px;font:inherit;font-size:13px}
.ch .ib{width:32px;height:32px;border-radius:9px}
.cg{display:grid;grid-template-columns:repeat(7,1fr);gap:3px;text-align:center}
.cw{font-size:11px;color:var(--txt3);padding:4px 0}
.cd{aspect-ratio:1;border:0;border-radius:9px;background:transparent;color:var(--txt3);font-size:13px;opacity:.35}
.cd.has{opacity:1;color:var(--txt);background:var(--panel2);font-weight:700}.cd.has:hover{background:var(--acc);color:#fff}.cd.cur{outline:2px solid var(--acc2)}
.cf{display:flex;gap:6px;margin-top:10px}.cf button{flex:1;padding:8px;border-radius:9px;border:1px solid var(--brd);background:var(--panel2);font-size:12px}
.pn{max-width:880px;margin:10px auto;padding:0 14px;display:flex;gap:6px;align-items:center;justify-content:center;flex-wrap:wrap}
.nb{border:1px solid var(--brd);background:var(--panel);border-radius:10px;padding:7px 12px;font-size:13px;color:var(--txt2);display:inline-flex;align-items:center;gap:4px}
.nb:hover:not(:disabled){border-color:var(--acc);color:var(--acc2)}.nb:disabled{opacity:.35;cursor:default}
.pl{font-size:13px;color:var(--txt2)}.ps{background:var(--panel);color:var(--txt);border:1px solid var(--brd);border-radius:10px;padding:6px 8px;font:inherit;font-size:13px;max-width:210px}
main{max-width:880px;margin:0 auto;padding:4px 14px 20px}
.ds{text-align:center;margin:16px 0 8px;position:sticky;top:calc(var(--hh) + 6px);z-index:5;pointer-events:none}
.ds span{display:inline-block;background:color-mix(in srgb,var(--panel) 92%,transparent);border:1px solid var(--brd);color:var(--txt2);font-size:12px;padding:3px 13px;border-radius:999px;box-shadow:0 2px 8px rgba(0,0,0,.15)}
.m{display:flex;margin:3px 0;scroll-margin-top:calc(var(--hh) + 50px)}
.me-0 .m.u0,.me-1 .m.u1{justify-content:flex-end}
.b{max-width:min(80%,580px);background:var(--panel);border:1px solid var(--brd);border-radius:18px 18px 18px 5px;padding:7px 12px 5px;min-width:92px;overflow-wrap:anywhere;box-shadow:0 1px 2px rgba(0,0,0,.12)}
.me-0 .u0 .b,.me-1 .u1 .b{background:var(--out);border-color:var(--outb);color:var(--outt);border-radius:18px 18px 5px 18px}
.nm{font-size:12px;font-weight:700;color:var(--acc2);margin-bottom:1px}.me-0 .u0 .nm,.me-1 .u1 .nm{display:none}
.rp{border-left:3px solid var(--acc);background:rgba(127,127,127,.14);border-radius:7px;padding:3px 9px;margin:2px 0 5px;font-size:13px;opacity:.92;max-height:3.5em;overflow:hidden;cursor:pointer}.rp b{display:block;color:var(--acc2);font-size:12px}
.md{margin:3px 0 4px;display:flex;flex-direction:column;gap:6px}
.md img{max-width:100%;max-height:440px;border-radius:12px;display:block;background:var(--panel2);min-height:60px}
.md video{max-width:100%;max-height:440px;border-radius:12px;background:#000}.md audio{width:min(310px,100%)}
.fl{display:flex;gap:9px;align-items:center;background:rgba(127,127,127,.16);border-radius:11px;padding:8px 11px;text-decoration:none;color:inherit}.fl .fn{flex:1;font-size:14px;word-break:break-all}.fl .sz{font-size:12px;opacity:.7}
.miss{font-size:13px;opacity:.65;font-style:italic}
.ft{display:flex;gap:6px;justify-content:flex-end;align-items:center;font-size:11px;opacity:.65;margin-top:1px}.ed{font-style:italic}
.tk{display:none;letter-spacing:-2px}.me-0 .u0 .tk,.me-1 .u1 .tk{display:inline}.tk.r{color:#59c3ff;opacity:1}
.call{justify-content:center!important}
.cb{display:flex;gap:12px;align-items:flex-start;background:linear-gradient(135deg,var(--panel2),var(--panel));border:1px solid var(--brd);border-radius:16px;padding:10px 14px;max-width:min(94%,540px);width:100%}
.ci{font-size:26px}.cx{flex:1;min-width:0}.ct{font-weight:700}.cs{font-size:13px;color:var(--txt2)}.cpl{margin-top:9px;padding:10px 9px;border-radius:13px;background:rgba(0,0,0,.2);border:1px solid var(--brd);max-width:400px}
.cm,.ctr{display:flex;align-items:center;gap:8px}.cm{margin-bottom:9px;padding-bottom:9px;border-bottom:1px solid var(--brd)}.ctr{margin-bottom:6px}.ctr:last-child{margin-bottom:0}
.cpb{width:36px;height:36px;border-radius:50%;border:0;background:var(--acc);color:#fff;display:inline-flex;align-items:center;justify-content:center;flex-shrink:0;box-shadow:0 3px 10px rgba(0,0,0,.3);padding:0}
.cpb.mini{width:28px;height:28px;background:rgba(217,98,43,.2);color:var(--acc2);box-shadow:none}
.cpb .ic{width:16px;height:16px}.cpb.mini .ic{width:13px;height:13px}
.cpb.spin .ic{animation:cspin .8s linear infinite}@keyframes cspin{to{transform:rotate(360deg)}}
.cps{flex:1;min-width:0;height:4px;accent-color:var(--acc);cursor:pointer}
.cpt,.cpd{font:600 11px/1 "Space Mono",ui-monospace,monospace;color:var(--txt2);flex-shrink:0}
.cpn{font-size:12px;font-weight:800;color:var(--acc2);max-width:80px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;flex-shrink:0}
.cdl{display:flex;padding:5px;border-radius:7px;background:rgba(0,0,0,.2);color:var(--txt2);flex-shrink:0}.cdl .ic{width:15px;height:15px}
.flash>.b,.flash>.cb{animation:fl 2.6s ease}@keyframes fl{0%,60%{box-shadow:0 0 0 3px var(--acc2),0 0 24px var(--acc)}100%{box-shadow:none}}
.fab{position:fixed;right:max(14px,env(safe-area-inset-right));bottom:max(18px,env(safe-area-inset-bottom));width:48px;height:48px;border-radius:50%;border:0;background:var(--acc);color:#fff;box-shadow:var(--sh);z-index:35;display:flex;align-items:center;justify-content:center}
.foot{text-align:center;color:var(--txt3);font-size:12px;padding:6px 14px 40px}
#lb{position:fixed;inset:0;background:rgba(0,0,0,.94);z-index:100;display:flex;align-items:center;justify-content:center}#lb[hidden]{display:none}
#lb img{max-width:96vw;max-height:88vh;border-radius:6px;object-fit:contain}
.lx,.ln{position:absolute;border:0;background:rgba(255,255,255,.14);color:#fff;width:44px;height:44px;border-radius:50%;display:flex;align-items:center;justify-content:center}
.lx{top:14px;right:14px}.ln{top:50%;transform:translateY(-50%)}.lp{left:14px}.lnx{right:14px}
.lbar{position:absolute;bottom:14px;left:0;right:0;display:flex;gap:16px;justify-content:center;color:#ddd;font-size:13px;align-items:center}.lbar a{color:#fff;display:flex}
[hidden]{display:none!important}`

// поверх основных стилей экспорта: ничего не вылезает за пузырь, альбомы сеткой
const exportFixCSS = `.b{border-radius:20px;padding:9px 14px 7px;line-height:1.45;box-shadow:0 4px 14px rgba(0,0,0,.16)}.md{margin:3px 0}.md img,.md video{border-radius:14px}.ri{border-radius:12px}button,input{border-radius:12px}a{text-underline-offset:3px}.b>*,.md>*{min-width:0;max-width:100%}.md:has(>:nth-child(2)){display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:4px}.md>audio,.md>:last-child:nth-child(odd){grid-column:1/-1}@media(max-width:640px){.b{max-width:90%}}`

const exportAppJS = `(function(){'use strict';
var M=window.__META||{a:'?',b:'?',total:0,pages:1,pg:[],days:[],searchParts:0,off:0},P=window.__PAGE||{n:1,root:'../'};
var N=M.pages||1,qs=new URLSearchParams(location.search),V=qs.get('v')==='1'?1:0,NM=[M.a,M.b],ME=NM[V],OT=NM[1-V],root=document.documentElement;
try{var th=localStorage.getItem('exp_theme');if(th)root.setAttribute('data-theme',th)}catch(e){}
document.body.classList.add('me-'+V);document.title=OT+' — переписка';
var MON=['января','февраля','марта','апреля','мая','июня','июля','августа','сентября','октября','ноября','декабря'];
var MONN=['Январь','Февраль','Март','Апрель','Май','Июнь','Июль','Август','Сентябрь','Октябрь','Ноябрь','Декабрь'];
var KN={t:'текст',i:'фото',v:'видео',a:'аудио',f:'файл',c:'звонок'};
var IC={search:'<circle cx="11" cy="11" r="7"/><path d="m21 21-4.3-4.3"/>',cal:'<rect x="3" y="4" width="18" height="18" rx="2"/><path d="M16 2v4M8 2v4M3 10h18"/>',moon:'<path d="M21 12.8A9 9 0 1 1 11.2 3a7 7 0 0 0 9.8 9.8z"/>',l:'<path d="m15 18-6-6 6-6"/>',r:'<path d="m9 18 6-6-6-6"/>',first:'<path d="m11 17-5-5 5-5M18 17l-5-5 5-5"/>',last:'<path d="m13 17 5-5-5-5M6 17l5-5-5-5"/>',down:'<path d="M12 5v14M19 12l-7 7-7-7"/>',x:'<path d="M18 6 6 18M6 6l12 12"/>',dl:'<path d="M12 3v12M7 10l5 5 5-5M5 21h14"/>'};
function svg(n){return '<svg class="ic" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">'+IC[n]+'</svg>'}
function $(s,r){return (r||document).querySelector(s)}
function esc(s){return String(s).replace(/[&<>"]/g,function(c){return{'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]})}
function pad(n,l){n=String(n);while(n.length<(l||2))n='0'+n;return n}
function hue(n){var h=0;for(var i=0;i<n.length;i++)h=(h*31+n.charCodeAt(i))%360;return h}
function av(name,sz){return '<span class="av" style="background:hsl('+hue(name)+' 55% 38%)'+(sz?';width:'+sz+'px;height:'+sz+'px;font-size:'+Math.round(sz*.42)+'px':'')+'">'+esc((name||'?').charAt(0).toUpperCase())+'</span>'}
function dd(ts){return new Date((ts+(M.off||0))*1000)}
function fmtDay(ts){var d=dd(ts);return d.getUTCDate()+' '+MON[d.getUTCMonth()]+' '+d.getUTCFullYear()}
function fmtDT(ts){var d=dd(ts);return pad(d.getUTCDate())+'.'+pad(d.getUTCMonth()+1)+'.'+d.getUTCFullYear()+' '+pad(d.getUTCHours())+':'+pad(d.getUTCMinutes())}
function pageUrl(n,hash,extra){return 'page_'+pad(n,4)+'.html?v='+V+(extra||'')+(hash||'')}
function norm(s){return String(s).toLowerCase().replace(/ё/g,'е')}
function reEsc(s){return s.replace(/[.*+?^$()|[\]{}\\\/-]/g,'\\$&')}
function tokRe(toks){return new RegExp(toks.map(function(t){return reEsc(t).replace(/е/g,'[её]')}).join('|'),'gi')}
var top=$('#top'),res=$('#res'),cal=$('#cal');
var per=M.total?fmtDay(M.first)+(fmtDay(M.first)!==fmtDay(M.last)?' — '+fmtDay(M.last):''):'';
top.innerHTML='<div class="in"><div class="r1">'+av(OT,42)+'<div class="ttl"><h1>'+esc(OT)+'</h1><div class="sub">'+esc(ME)+' ↔ '+esc(OT)+' · '+M.total+' записей · '+per+'</div></div><div class="acts"><button class="ib" id="bCal" title="Календарь — переход к дате">'+svg('cal')+'</button><button class="ib" id="bThm" title="Тема">'+svg('moon')+'</button></div></div>'+
'<div class="r2"><div class="sb">'+svg('search')+'<input id="q" type="search" autocomplete="off" placeholder="Поиск по всей переписке   ( / )"><button id="qx" hidden title="Очистить">'+svg('x')+'</button></div>'+
'<div class="chips" id="chips"><button class="chip on" data-k="">Все</button><button class="chip" data-k="i">Фото</button><button class="chip" data-k="v">Видео</button><button class="chip" data-k="a">Аудио</button><button class="chip" data-k="f">Файлы</button><button class="chip" data-k="c">Звонки</button><button class="chip" data-k="t">Текст</button></div></div></div>';
function setHH(){root.style.setProperty('--hh',top.offsetHeight+'px')}
setHH();addEventListener('resize',setHH);setTimeout(setHH,300);
function navHTML(){var n=P.n,o='';
for(var i=1;i<=N;i++){var g=M.pg&&M.pg[i-1];o+='<option value="'+i+'"'+(i===n?' selected':'')+'>'+i+(g?' · '+fmtDay(g[0])+(fmtDay(g[0])!==fmtDay(g[1])?' — '+fmtDay(g[1]):''):'')+'</option>'}
return '<button class="nb" data-go="1" data-h="#top"'+(n<=1?' disabled':'')+'>'+svg('first')+'</button><button class="nb" data-go="'+(n-1)+'" data-h="#end"'+(n<=1?' disabled':'')+'>'+svg('l')+' Ранее</button><span class="pl">Стр. <select class="ps">'+o+'</select> из '+N+'</span><button class="nb" data-go="'+(n+1)+'" data-h="#top"'+(n>=N?' disabled':'')+'>Позднее '+svg('r')+'</button><button class="nb" data-go="'+N+'" data-h="#end"'+(n>=N?' disabled':'')+'>'+svg('last')+'</button>'}
$('#pnT').innerHTML=navHTML();$('#pnB').innerHTML=navHTML();
$('#foot').textContent='Экспорт · часовой пояс: '+(M.tz||'')+' · файлы лежат локально в папке data';
document.addEventListener('click',function(e){var b=e.target.closest&&e.target.closest('[data-go]');if(b&&!b.disabled){location.href=pageUrl(+b.getAttribute('data-go'),b.getAttribute('data-h'))}});
document.addEventListener('change',function(e){if(e.target.classList.contains('ps'))location.href=pageUrl(+e.target.value,'#top')});
$('#bThm').onclick=function(){var t=root.getAttribute('data-theme')==='light'?'dark':'light';root.setAttribute('data-theme',t);try{localStorage.setItem('exp_theme',t)}catch(e){}};
// ── прокрутка ──
var stick=false;function toBottom(){window.scrollTo(0,document.documentElement.scrollHeight)}
['wheel','touchstart','keydown','mousedown'].forEach(function(ev){addEventListener(ev,function(){stick=false},{passive:true})});
function pin(){if(stick)toBottom()}document.addEventListener('load',pin,true);document.addEventListener('loadedmetadata',pin,true);
function flash(e){e.classList.remove('flash');void e.offsetWidth;e.classList.add('flash');setTimeout(function(){e.classList.remove('flash')},2700)}
function highlight(rootEl,q){var toks=norm(q).split(/\s+/).filter(Boolean);if(!toks.length)return;var re=tokRe(toks),w=document.createTreeWalker(rootEl,NodeFilter.SHOW_TEXT,null),ns=[];while(w.nextNode())ns.push(w.currentNode);
ns.forEach(function(n){if(!n.parentNode.closest('.tx,.rp'))return;var t=n.nodeValue,fr=document.createDocumentFragment(),last=0,m,hit=false;re.lastIndex=0;
while((m=re.exec(t))){if(!m[0].length){re.lastIndex++;continue}hit=true;fr.appendChild(document.createTextNode(t.slice(last,m.index)));var mk=document.createElement('mark');mk.textContent=m[0];fr.appendChild(mk);last=m.index+m[0].length}
if(hit){fr.appendChild(document.createTextNode(t.slice(last)));n.parentNode.replaceChild(fr,n)}})}
function focusMsg(id,q){var e=document.getElementById(id);if(!e)return false;stick=false;e.scrollIntoView({block:'center'});flash(e);if(q)highlight(e,q);return true}
function scrollDay(d){var e=$('.ds[data-d="'+d+'"]');if(!e)return;stick=false;e.style.position='static';e.scrollIntoView();e.style.position='';var n=e.nextElementSibling;if(n)flash(n);window.scrollBy(0,-(top.offsetHeight+10))}
// ── поиск ──
var S=null,SL=null,loading=false,waiters=[],kind='',results=[],shown=50,curQ='',selI=-1,statusMsg='';
function names(a){return a?a.split('|').map(function(r){return r.split('/').pop()}).join(' '):''}
function loadIndex(cb){if(S){cb();return}waiters.push(cb);if(loading)return;loading=true;var parts=M.searchParts||0,i=0;window.__SP=window.__SP||{};
(function next(){if(i>=parts){var all=[];for(var k=0;k<parts;k++)all=all.concat(window.__SP[k]||[]);S=all;SL=new Array(all.length);for(var j=0;j<all.length;j++)SL[j]=norm(all[j][5]+' '+names(all[j][6]));loading=false;statusMsg='';var w=waiters;waiters=[];w.forEach(function(f){f()});return}
statusMsg='Индексация… '+(i+1)+' / '+parts;if(!res.hidden)renderRes();var s=document.createElement('script');s.src='search_'+i+'.js';s.onload=function(){i++;next()};s.onerror=function(){i++;next()};document.head.appendChild(s)})()}
function hideRes(){res.hidden=true;selI=-1}
function runSearch(){var q=$('#q').value.trim();curQ=q;$('#qx').hidden=!q;if(!q&&!kind){hideRes();return}cal.hidden=true;res.hidden=false;res.innerHTML='<div class="rempty">Загрузка индекса…</div>';
loadIndex(function(){var toks=norm(q).split(/\s+/).filter(Boolean);results=[];for(var i=S.length-1;i>=0;i--){var e=S[i];if(kind&&e[4]!==kind)continue;var ok=true;for(var t=0;t<toks.length;t++){if(SL[i].indexOf(toks[t])<0){ok=false;break}}if(ok)results.push(i)}shown=50;selI=-1;renderRes()})}
function snippet(e,toks,re){var t=e[5]||'';if(!t){var nm=names(e[6]);return esc(nm||('['+KN[e[4]]+']'))}
var pos=0;if(toks.length){var nt=norm(t),f=-1;for(var i=0;i<toks.length;i++){var p=nt.indexOf(toks[i]);if(p>=0&&(f<0||p<f))f=p}if(f>0)pos=Math.max(0,f-50)}
var s=t.slice(pos,pos+220);var h=esc(s);if(re){h=h.replace(re,function(m){return '<mark>'+m+'</mark>'})}return (pos>0?'… ':'')+h+(t.length>pos+220?' …':'')}
function renderRes(){if(res.hidden)return;var toks=norm(curQ).split(/\s+/).filter(Boolean),re=toks.length?tokRe(toks.map(function(t){return esc(t)})):null;
var h='<div class="rhd"><span>'+(statusMsg?esc(statusMsg):'Найдено: <b>'+results.length+'</b>'+(kind?' · '+KN[kind]:''))+'</span><span class="sp"></span><button id="rcl" title="Закрыть (Esc)">'+svg('x')+'</button></div>';
if(!results.length&&!statusMsg)h+='<div class="rempty">Ничего не найдено</div>';
var lim=Math.min(shown,results.length);
for(var k=0;k<lim;k++){var i=results[k],e=S[i],side=e[3],nm=NM[side];var qx=curQ?'&q='+encodeURIComponent(curQ):'';
var th='';if(e[4]==='i'&&e[6]){var r0=e[6].split('|')[0];th='<img loading="lazy" src="'+P.root+'data/'+r0.split('/').map(encodeURIComponent).join('/')+'" alt="">'}
h+='<a class="ri" data-p="'+e[0]+'" data-id="m'+e[1]+'" href="'+pageUrl(e[0],'#m'+e[1],qx)+'">'+av(nm,34)+'<div class="rb"><div class="rh"><b>'+esc(nm)+'</b><span>'+fmtDT(e[2])+'</span><span class="rk">'+KN[e[4]]+'</span></div><div class="rs">'+snippet(e,toks,re)+'</div></div>'+th+'</a>'}
if(lim<results.length)h+='<button class="rmore" id="rmore">Показать ещё ('+(results.length-lim)+')</button>';
res.innerHTML=h}
var qEl=$('#q'),tm=null;
qEl.addEventListener('input',function(){clearTimeout(tm);tm=setTimeout(runSearch,160);$('#qx').hidden=!qEl.value});
qEl.addEventListener('focus',function(){loadIndex(function(){});if(qEl.value.trim()||kind)runSearch()});
$('#qx').onclick=function(){qEl.value='';qEl.focus();runSearch()};
$('#chips').addEventListener('click',function(e){var b=e.target.closest('.chip');if(!b)return;document.querySelectorAll('.chip').forEach(function(c){c.classList.remove('on')});b.classList.add('on');kind=b.getAttribute('data-k');runSearch()});
res.addEventListener('click',function(e){if(e.target.closest('#rcl')){hideRes();return}if(e.target.closest('#rmore')){shown+=50;renderRes();return}
var a=e.target.closest('.ri');if(a&&+a.getAttribute('data-p')===P.n){e.preventDefault();hideRes();focusMsg(a.getAttribute('data-id'),curQ)}});
qEl.addEventListener('keydown',function(e){var items=res.querySelectorAll('.ri');if(e.key==='ArrowDown'||e.key==='ArrowUp'){if(!items.length)return;e.preventDefault();selI=(selI+(e.key==='ArrowDown'?1:-1)+items.length)%items.length;items.forEach(function(x){x.classList.remove('sel')});items[selI].classList.add('sel');items[selI].scrollIntoView({block:'nearest'})}else if(e.key==='Enter'){var t=items[selI>=0?selI:0];if(t)t.click()}});
document.addEventListener('mousedown',function(e){if(!res.hidden&&!e.target.closest('#res,#top'))hideRes();if(!cal.hidden&&!e.target.closest('#cal,#bCal'))cal.hidden=true});
// ── календарь ──
var dayMap={},dayList=M.days||[];dayList.forEach(function(d){dayMap[d[0]]=d[1]});
var cy,cm;function setCal(day){var p=day.split('-');cy=+p[0];cm=+p[1]-1}
function renderCal(){var years={};dayList.forEach(function(d){years[d[0].slice(0,4)]=1});var ys=Object.keys(years).sort();
var h='<div class="ch"><button class="ib" data-c="-1">'+svg('l')+'</button><select id="cmS">'+MONN.map(function(m,i){return '<option value="'+i+'"'+(i===cm?' selected':'')+'>'+m+'</option>'}).join('')+'</select><select id="cyS">'+ys.map(function(y){return '<option'+(+y===cy?' selected':'')+'>'+y+'</option>'}).join('')+'</select><button class="ib" data-c="1">'+svg('r')+'</button></div><div class="cg">';
['Пн','Вт','Ср','Чт','Пт','Сб','Вс'].forEach(function(w){h+='<div class="cw">'+w+'</div>'});
var f=(new Date(Date.UTC(cy,cm,1)).getUTCDay()+6)%7,dim=new Date(Date.UTC(cy,cm+1,0)).getUTCDate();
for(var i=0;i<f;i++)h+='<div></div>';
var curDay=(M.pg&&M.pg[P.n-1])?new Date((M.pg[P.n-1][0]+(M.off||0))*1000).toISOString().slice(0,10):'';
for(var d=1;d<=dim;d++){var k=cy+'-'+pad(cm+1)+'-'+pad(d),has=dayMap[k]!=null;h+='<button class="cd'+(has?' has':'')+(k===curDay?' cur':'')+'" '+(has?'data-d="'+k+'"':'disabled')+'>'+d+'</button>'}
h+='</div><div class="cf"><button data-d="'+(dayList.length?dayList[0][0]:'')+'">К началу</button><button data-d="'+(dayList.length?dayList[dayList.length-1][0]:'')+'">К последнему дню</button></div>';cal.innerHTML=h}
function goDay(k){if(!k||dayMap[k]==null)return;cal.hidden=true;if(dayMap[k]===P.n)scrollDay(k);else location.href=pageUrl(dayMap[k],'#d='+k)}
$('#bCal').onclick=function(){if(!cal.hidden){cal.hidden=true;return}hideRes();var s=dayList.length?dayList[dayList.length-1][0]:'1970-01-01';if(M.pg&&M.pg[P.n-1]){var t=new Date((M.pg[P.n-1][1]+(M.off||0))*1000).toISOString().slice(0,10);if(dayMap[t]!=null)s=t}setCal(s);renderCal();cal.hidden=false};
cal.addEventListener('click',function(e){var c=e.target.closest('[data-c]');if(c){cm+=+c.getAttribute('data-c');if(cm<0){cm=11;cy--}if(cm>11){cm=0;cy++}renderCal();return}var d=e.target.closest('[data-d]');if(d&&!d.disabled)goDay(d.getAttribute('data-d'))});
cal.addEventListener('change',function(e){if(e.target.id==='cmS')cm=+e.target.value;if(e.target.id==='cyS')cy=+e.target.value;renderCal()});
// ── ответы ──
document.addEventListener('click',function(e){var r=e.target.closest&&e.target.closest('.rp[data-r]');if(!r)return;var id='m'+r.getAttribute('data-r');if(focusMsg(id))return;
loadIndex(function(){for(var i=0;i<S.length;i++){if('m'+S[i][1]===id){location.href=pageUrl(S[i][0],'#'+id);return}}})});
// ── лайтбокс ──
var lb=$('#lb'),imgs=[],li=0;lb.querySelector('.lx').innerHTML=svg('x');lb.querySelector('.lp').innerHTML=svg('l');lb.querySelector('.lnx').innerHTML=svg('r');lb.querySelector('.dl').innerHTML=svg('dl');
function showLb(){var a=imgs[li];lb.hidden=false;lb.querySelector('img').src=a.getAttribute('href');lb.querySelector('.cnt').textContent=(li+1)+' / '+imgs.length;lb.querySelector('.dl').href=a.getAttribute('href')}
document.addEventListener('click',function(e){var a=e.target.closest&&e.target.closest('a.lb');if(a){e.preventDefault();imgs=[].slice.call(document.querySelectorAll('a.lb'));li=imgs.indexOf(a);showLb();return}
var b=e.target.closest&&e.target.closest('#lb [data-a]');if(b){var k=b.getAttribute('data-a');if(k==='x')lb.hidden=true;else{li=(li+(k==='n'?1:-1)+imgs.length)%imgs.length;showLb()}return}if(e.target===lb||e.target.tagName==='IMG'&&e.target.parentNode===lb)lb.hidden=true});
// ── кнопка «вниз», клавиши ──
var fab=$('#fab');fab.innerHTML=svg('down');
fab.onclick=function(){if(P.n<N)location.href=pageUrl(N,'#end');else{stick=false;window.scrollTo({top:document.documentElement.scrollHeight,behavior:'smooth'})}};
function fabState(){var far=document.documentElement.scrollHeight-scrollY-innerHeight>500;fab.hidden=!(P.n<N||far)}
addEventListener('scroll',fabState,{passive:true});fabState();
/* листаем страницы прокруткой за край, без стрелок */
var armed=Date.now()+800,ty=0;
function over(d){if(Date.now()<armed||!lb.hidden||!cal.hidden||!res.hidden)return;var n=P.n+(d<0?-1:1),edge=d<0?scrollY<=0:innerHeight+scrollY>=document.documentElement.scrollHeight-2;if(edge&&n>=1&&n<=N){armed=Infinity;location.href=pageUrl(n,d<0?'#end':'')}}
addEventListener('wheel',function(e){if(Math.abs(e.deltaY)>20)over(e.deltaY)},{passive:true});
addEventListener('touchstart',function(e){ty=e.touches[0].clientY},{passive:true});
addEventListener('touchend',function(e){var d=ty-e.changedTouches[0].clientY;if(Math.abs(d)>80)over(d)},{passive:true});
document.addEventListener('keydown',function(e){var typing=/INPUT|SELECT|TEXTAREA/.test((document.activeElement||{}).tagName||'');
if(e.key==='Escape'){if(!lb.hidden)lb.hidden=true;else if(!cal.hidden)cal.hidden=true;else if(!res.hidden){hideRes();qEl.blur()}return}
if(!lb.hidden){if(e.key==='ArrowRight'){li=(li+1)%imgs.length;showLb()}if(e.key==='ArrowLeft'){li=(li-1+imgs.length)%imgs.length;showLb()}return}
if((e.key==='/'&&!typing)||((e.ctrlKey||e.metaKey)&&e.key.toLowerCase()==='k')){e.preventDefault();qEl.focus();qEl.select()}});
// ── плеер звонков: обе записи одновременно ──
IC.play='<polygon points="7 4 20 12 7 20 7 4" fill="currentColor"/>';IC.pause='<rect x="6" y="4" width="4" height="16" rx="1" fill="currentColor"/><rect x="14" y="4" width="4" height="16" rx="1" fill="currentColor"/>';IC.load='<path d="M12 3a9 9 0 1 0 9 9"/>';
var CP={raf:0};
function cpAud(p){return [].slice.call(p.querySelectorAll('audio.cpa'))}
function cpDur(p){var d=+p.getAttribute('data-dur')||0;if(d>0)return d;var m=0;cpAud(p).forEach(function(a){if(isFinite(a.duration)&&a.duration>m)m=a.duration});return m}
function cpFmt(s){s=Math.max(0,Math.floor(s||0));return pad(Math.floor(s/60))+':'+pad(s%60)}
function cpBtn(b,mode){b.innerHTML=svg(mode==='buf'?'load':mode==='play'?'pause':'play');b.classList.toggle('spin',mode==='buf')}
function cpPlaying(p){return cpAud(p).some(function(a){return !a.paused&&!a.ended})}
function cpUI(p){var st=p._st||(p._st={});cpBtn(p.querySelector('[data-a=m]'),st.buf?'buf':(cpPlaying(p)&&st.mode==='m'?'play':'idle'));
p.querySelectorAll('.ctr').forEach(function(r){var a=r.querySelector('audio');cpBtn(r.querySelector('[data-a=s]'),(!a.paused&&!a.ended)?'play':'idle')})}
function cpLoop(p){cancelAnimationFrame(CP.raf);(function tick(){var as=cpAud(p),d=cpDur(p),pos=0;as.forEach(function(a){if(a.currentTime>pos)pos=a.currentTime});if(d<pos)d=pos;
p.querySelector('.cpt').textContent=cpFmt(pos);p.querySelector('.cpd').textContent=d?cpFmt(d):'--:--';
var ms=p.querySelector('.cm .cps');if(!ms._d)ms.value=d?Math.min(1000,pos/d*1000):0;
p.querySelectorAll('.ctr').forEach(function(r){var s=r.querySelector('.cps'),a=r.querySelector('audio');if(!s._d)s.value=d?Math.min(1000,a.currentTime/d*1000):0});
if(cpPlaying(p)||(p._st&&p._st.buf))CP.raf=requestAnimationFrame(tick);else cpUI(p)})()}
function cpPauseOthers(except){document.querySelectorAll('.cpl').forEach(function(p){if(p!==except){cpAud(p).forEach(function(a){a.pause()});if(p._st)p._st.buf=false;cpUI(p)}})}
function cpMaster(p){var as=cpAud(p),st=p._st||(p._st={});
if(cpPlaying(p)||st.buf){as.forEach(function(a){a.pause()});st.buf=false;cpUI(p);return}
cpPauseOthers(p);st.mode='m';st.buf=true;cpUI(p);cpLoop(p);
var t=0;as.forEach(function(a){if(a.currentTime>t)t=a.currentTime});
as.forEach(function(a){if(a.readyState===0)a.load();try{a.currentTime=t}catch(e){}});
var n=0;(function go(){if(!st.buf)return;var ready=as.every(function(a){return a.readyState>=3||a.error||n>80});
if(ready){st.buf=false;as.forEach(function(a){var pr=a.play();if(pr&&pr.catch)pr.catch(function(){})});cpUI(p);cpLoop(p)}else{n++;setTimeout(go,100)}})()}
function cpSingle(p,r){var a=r.querySelector('audio'),st=p._st||(p._st={});
if(!a.paused){a.pause();st.buf=false;cpUI(p);return}
cpPauseOthers(p);cpAud(p).forEach(function(x){if(x!==a)x.pause()});st.mode='s';st.buf=false;
var pr=a.play();if(pr&&pr.catch)pr.catch(function(){});cpUI(p);cpLoop(p)}
document.querySelectorAll('.cpl').forEach(function(p){p._st={};cpUI(p);p.querySelectorAll('.cdl').forEach(function(a){a.innerHTML=svg('dl')})});
document.addEventListener('click',function(e){var b=e.target.closest&&e.target.closest('.cpb');if(!b)return;var p=b.closest('.cpl');if(!p)return;if(b.getAttribute('data-a')==='m')cpMaster(p);else cpSingle(p,b.closest('.ctr'))});
document.addEventListener('input',function(e){var s=e.target;if(!s.classList||!s.classList.contains('cps'))return;var p=s.closest('.cpl');if(!p)return;var d=cpDur(p);if(!d)return;var t=s.value/1000*d;
if(s.parentNode.classList.contains('cm'))cpAud(p).forEach(function(a){try{a.currentTime=t}catch(x){}});else{try{s.parentNode.querySelector('audio').currentTime=t}catch(x){}}
p.querySelector('.cpt').textContent=cpFmt(t)});
document.addEventListener('pointerdown',function(e){if(e.target.classList&&e.target.classList.contains('cps'))e.target._d=true});
document.addEventListener('pointerup',function(){document.querySelectorAll('.cps').forEach(function(s){s._d=false})});
document.addEventListener('ended',function(e){var a=e.target;if(!a.classList||!a.classList.contains('cpa'))return;var p=a.closest('.cpl');if(!p)return;
if(cpAud(p).every(function(x){return x.paused||x.ended})){cpAud(p).forEach(function(x){try{x.currentTime=0}catch(z){}});if(p._st)p._st.buf=false;cpUI(p);p.querySelectorAll('.cps').forEach(function(s){s.value=0});p.querySelector('.cpt').textContent='00:00'}},true);
// ── стартовая позиция: последнее сообщение ──
var h=location.hash,qh=qs.get('q');
if(/^#m-?\d+$/.test(h)){setTimeout(function(){focusMsg(h.slice(1),qh)},60)}
else if(h.indexOf('#d=')===0){setTimeout(function(){scrollDay(h.slice(3))},60)}
else if(h==='#top'){window.scrollTo(0,0)}
else if(h==='#end'||P.n===N){stick=true;toBottom();setTimeout(function(){stick=false},5000)}
})();`

const exportMailHTML = `<!DOCTYPE html><html lang="ru"><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Экспорт переписок</title><style>
:root{--bg:#0f0c0a;--panel:#17120f;--panel2:#241c16;--brd:#33291f;--txt:#f6eee8;--txt3:#9a9086;--acc:#d9622b;--acc2:#f5a56f}
*{box-sizing:border-box}html,body{height:100%;margin:0}
body{background:var(--bg);color:var(--txt);font:15px/1.4 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;display:flex}
#side{width:330px;background:var(--panel);border-right:1px solid var(--brd);display:flex;flex-direction:column;flex-shrink:0}
#side h2{margin:0;padding:18px 18px 6px;font-size:17px}.hint{padding:0 18px 8px;font-size:12px;color:var(--txt3)}
#s{margin:4px 14px 10px;background:var(--panel2);border:1px solid var(--brd);color:var(--txt);border-radius:12px;padding:10px 14px;font:inherit;font-size:14px;outline:none}#s:focus{border-color:var(--acc)}
#list{overflow:auto;flex:1;padding:0 10px 16px}
.u>.uh{display:flex;align-items:center;gap:11px;padding:10px;border-radius:12px;cursor:pointer;font-weight:600}.u>.uh:hover{background:var(--panel2)}
.av{width:36px;height:36px;border-radius:50%;display:flex;align-items:center;justify-content:center;font-weight:700;color:#fff;flex-shrink:0}
.u .cnt{margin-left:auto;font-size:12px;color:var(--txt3);font-weight:400}
.chats{display:none;margin:0 0 8px 24px;border-left:2px solid var(--brd);padding-left:8px}.u.open .chats{display:block}
.c{padding:8px 10px;border-radius:10px;cursor:pointer;font-size:14px;display:flex;gap:8px;align-items:center}.c:hover{background:var(--panel2)}.c.on{background:var(--acc);color:#fff}
.c small{margin-left:auto;font-size:11px;opacity:.7;text-align:right}
#main{flex:1;min-width:0;display:flex;flex-direction:column}
#bar{display:none;padding:10px 12px;border-bottom:1px solid var(--brd);background:var(--panel)}
#bar button{background:var(--acc);color:#fff;border:0;border-radius:10px;padding:8px 14px;font:inherit;cursor:pointer}
iframe{flex:1;border:0;width:100%;background:var(--bg)}
#empty{flex:1;display:flex;align-items:center;justify-content:center;color:var(--txt3);text-align:center;padding:30px}
@media(max-width:760px){#side{position:fixed;inset:0;z-index:10;width:100%;transform:translateX(-100%);transition:.2s}body.sh #side{transform:none}#bar{display:block}}
.u>.uh,.c{min-width:0;border-radius:14px}.u>.uh{margin:2px 0}.c{overflow-wrap:anywhere}.c small{flex-shrink:0}.c.on{box-shadow:0 6px 18px rgba(217,98,43,.35)}
@media(max-width:700px){body{flex-direction:column}#side{width:100%;max-height:42dvh;border-right:0;border-bottom:1px solid var(--brd)}#main{min-height:0}}
</style></head><body><div id="side"><h2>📁 Переписки</h2><div class="hint">Выберите пользователя, затем диалог</div><input id="s" placeholder="Поиск пользователя…"><div id="list"></div></div>
<div id="main"><div id="bar"><button onclick="document.body.classList.add('sh')">☰ Список</button></div><div id="empty">Выберите пользователя и диалог слева</div><iframe id="f" style="display:none"></iframe></div>
<script>var D=/*DATA*/[];var L=document.getElementById('list'),F=document.getElementById('f'),E=document.getElementById('empty');
function hue(n){var h=0;for(var i=0;i<n.length;i++)h=(h*31+n.charCodeAt(i))%360;return h}
function esc(s){return s.replace(/[&<>"]/g,function(c){return{'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]})}
function dt(ts){var d=new Date(ts*1000);return ('0'+d.getDate()).slice(-2)+'.'+('0'+(d.getMonth()+1)).slice(-2)+'.'+d.getFullYear()}
function render(f){L.innerHTML='';D.forEach(function(u){if(f&&u.u.toLowerCase().indexOf(f)<0&&!u.chats.some(function(c){return c.p.toLowerCase().indexOf(f)>-1}))return;
var d=document.createElement('div');d.className='u'+(f?' open':'');
d.innerHTML='<div class="uh"><div class="av" style="background:hsl('+hue(u.u)+' 55% 38%)">'+esc(u.u.charAt(0).toUpperCase())+'</div>'+esc(u.u)+'<span class="cnt">'+u.chats.length+'</span></div><div class="chats"></div>';
d.firstChild.onclick=function(){d.classList.toggle('open')};var ch=d.lastChild;
u.chats.forEach(function(c){var e=document.createElement('div');e.className='c';e.innerHTML='💬 '+esc(c.p)+'<small>'+c.n+' · '+dt(c.l)+'</small>';
e.onclick=function(){document.querySelectorAll('.c.on').forEach(function(x){x.classList.remove('on')});e.classList.add('on');E.style.display='none';F.style.display='block';F.src=c.f;document.body.classList.remove('sh')};ch.appendChild(e)});L.appendChild(d)})}
document.getElementById('s').oninput=function(){render(this.value.trim().toLowerCase())};render('');</script></body></html>`

// ── Бекапы ───────────────────────────────────────────────────────────────────

type backupJob struct {
	mu         sync.Mutex
	ID         string
	Phase      string
	BytesDone  int64
	BytesTotal int64
	FilesDone  int64
	FilesTotal int64
	Current    string
	Started    time.Time
	cancel     context.CancelFunc
}

var (
	backupMu     sync.Mutex
	backupCur    *backupJob
	backupLast   = map[string]string{} // state, msg, name — результат последнего завершённого бекапа
	restoreMu    sync.Mutex
	restoreState = map[string]string{"state": "idle", "msg": ""}
	backupNameRe = regexp.MustCompile(`^backup_[0-9]{8}_[0-9]{6}\.zip$`)
)

func setRestore(state, msg string) {
	restoreMu.Lock()
	restoreState["state"], restoreState["msg"] = state, msg
	restoreMu.Unlock()
}

func getRestore() (string, string) {
	restoreMu.Lock()
	defer restoreMu.Unlock()
	return restoreState["state"], restoreState["msg"]
}

type bkEntry struct {
	abs, name string
	size      int64
}

func isUnder(child, parent string) bool {
	rel, err := filepath.Rel(parent, child)
	return err == nil && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
}

func collectBackupEntries(snapshot string) []bkEntry {
	var out []bkEntry
	add := func(abs, name string, size int64) { out = append(out, bkEntry{abs, name, size}) }
	if st, err := os.Stat(snapshot); err == nil {
		add(snapshot, "db/"+dbFileName, st.Size())
	}
	absUp, _ := filepath.Abs(UploadDir)
	filepath.WalkDir(absUp, func(p string, d os.DirEntry, err error) error {
		if err != nil || !d.Type().IsRegular() {
			return nil
		}
		if rel, e := filepath.Rel(absUp, p); e == nil {
			if st, e2 := d.Info(); e2 == nil {
				add(p, "uploads/"+filepath.ToSlash(rel), st.Size())
			}
		}
		return nil
	})
	absBk, _ := filepath.Abs(BackupDir)
	absExp, _ := filepath.Abs(exportTmpDir)
	root, _ := filepath.Abs(".")
	filepath.WalkDir(root, func(p string, d os.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() {
			if p == absBk || p == absExp || p == absUp || d.Name() == ".git" || strings.HasPrefix(d.Name(), ".restore_stage_") {
				return filepath.SkipDir
			}
			return nil
		}
		if !d.Type().IsRegular() {
			return nil
		}
		n := d.Name()
		if strings.HasPrefix(n, dbFileName) || strings.HasSuffix(n, ".part") {
			return nil
		}
		if rel, e := filepath.Rel(root, p); e == nil {
			if st, e2 := d.Info(); e2 == nil {
				add(p, "project/"+filepath.ToSlash(rel), st.Size())
			}
		}
		return nil
	})
	return out
}

func startBackup() (*backupJob, error) {
	backupMu.Lock()
	defer backupMu.Unlock()
	if backupCur != nil {
		return nil, fmt.Errorf("бекап уже выполняется")
	}
	if st, _ := getRestore(); st == "restoring" {
		return nil, fmt.Errorf("идёт восстановление")
	}
	ctx, cancel := context.WithCancel(context.Background())
	j := &backupJob{ID: uuid.NewString()[:8], Phase: "snapshot", Started: time.Now(), cancel: cancel}
	backupCur = j
	backupLast = map[string]string{}
	go runBackup(ctx, j)
	return j, nil
}

func runBackup(ctx context.Context, j *backupJob) {
	name := "backup_" + j.Started.Format("20060102_150405") + ".zip"
	tmp := filepath.Join(BackupDir, ".tmp_"+name+".part")
	final := filepath.Join(BackupDir, name)
	snap := filepath.Join(BackupDir, ".snap_"+j.ID+".db")
	finish := func(state, msg string) {
		os.Remove(tmp)
		os.Remove(snap)
		backupMu.Lock()
		backupCur = nil
		backupLast = map[string]string{"state": state, "msg": msg, "name": name}
		backupMu.Unlock()
		if state != "done" {
			log.Printf("[Backup] %s: %s", state, msg)
		}
	}
	defer func() {
		if rec := recover(); rec != nil {
			finish("error", fmt.Sprint("внутренняя ошибка: ", rec))
		}
	}()
	if err := os.MkdirAll(BackupDir, 0o755); err != nil {
		finish("error", err.Error())
		return
	}
	// 1. Консистентный снимок БД (WAL-safe)
	os.Remove(snap)
	if err := db.Exec("VACUUM INTO ?", snap).Error; err != nil {
		finish("error", "снимок БД: "+err.Error())
		return
	}
	if ctx.Err() != nil {
		finish("canceled", "отменено")
		return
	}
	entries := collectBackupEntries(snap)
	var total int64
	for _, e := range entries {
		total += e.size
	}
	j.mu.Lock()
	j.Phase, j.BytesTotal, j.FilesTotal = "pack", total, int64(len(entries))
	j.mu.Unlock()

	of, err := os.Create(tmp)
	if err != nil {
		finish("error", err.Error())
		return
	}
	bw := bufio.NewWriterSize(of, 1<<20)
	zw := zip.NewWriter(bw)
	manifest, _ := json.Marshal(map[string]interface{}{
		"version": 1, "created": time.Now().Format(time.RFC3339), "db": dbFileName, "files": len(entries),
	})
	if w, err := zw.CreateHeader(&zip.FileHeader{Name: "manifest.json", Method: zip.Deflate, Modified: time.Now()}); err == nil {
		w.Write(manifest)
	}
	onN := func(n int64) { j.mu.Lock(); j.BytesDone += n; j.mu.Unlock() }
	for _, e := range entries {
		if ctx.Err() != nil {
			of.Close()
			finish("canceled", "отменено")
			return
		}
		j.mu.Lock()
		j.Current = e.name
		j.mu.Unlock()
		err := addZipFile(ctx, zw, e.abs, e.name, onN)
		if err != nil && err != errSkipFile {
			of.Close()
			if ctx.Err() != nil {
				finish("canceled", "отменено")
			} else {
				finish("error", err.Error())
			}
			return
		}
		j.mu.Lock()
		j.FilesDone++
		if err == errSkipFile {
			j.BytesDone += e.size
		}
		j.mu.Unlock()
	}
	if err := zw.Close(); err != nil {
		of.Close()
		finish("error", err.Error())
		return
	}
	bw.Flush()
	of.Sync()
	of.Close()
	if err := os.Rename(tmp, final); err != nil {
		finish("error", err.Error())
		return
	}
	finish("done", "готово")
}

func adminBackupsList(w http.ResponseWriter, r *http.Request) {
	if !isAdminReq(w, r) {
		return
	}
	type item struct {
		Name    string `json:"name"`
		Size    int64  `json:"size"`
		Created string `json:"created"`
	}
	items := []item{}
	if es, err := os.ReadDir(BackupDir); err == nil {
		for _, e := range es {
			if !backupNameRe.MatchString(e.Name()) {
				continue
			}
			if st, err := e.Info(); err == nil {
				t, perr := time.ParseInLocation("20060102_150405", strings.TrimSuffix(strings.TrimPrefix(e.Name(), "backup_"), ".zip"), time.Local)
				if perr != nil {
					t = st.ModTime()
				}
				items = append(items, item{e.Name(), st.Size(), t.Format(time.RFC3339)})
			}
		}
	}
	sort.Slice(items, func(i, j int) bool { return items[i].Name > items[j].Name })
	var running interface{}
	backupMu.Lock()
	if j := backupCur; j != nil {
		j.mu.Lock()
		pct := 0
		if j.Phase == "pack" && j.BytesTotal > 0 {
			pct = int(float64(j.BytesDone) / float64(j.BytesTotal) * 100)
		}
		running = map[string]interface{}{"phase": j.Phase, "pct": pct, "files_done": j.FilesDone, "files_total": j.FilesTotal,
			"bytes_done": j.BytesDone, "bytes_total": j.BytesTotal, "current": j.Current, "started": j.Started.Format(time.RFC3339)}
		j.mu.Unlock()
	}
	last := backupLast
	backupMu.Unlock()
	rs, rm := getRestore()
	writeJSON(w, map[string]interface{}{"items": items, "running": running, "last": last, "restore": map[string]string{"state": rs, "msg": rm}})
}

func adminBackupStart(w http.ResponseWriter, r *http.Request) {
	if !isAdminReq(w, r) {
		return
	}
	if _, err := startBackup(); err != nil {
		http.Error(w, err.Error(), 409)
		return
	}
	writeJSON(w, map[string]string{"status": "started"})
}

func adminBackupCancel(w http.ResponseWriter, r *http.Request) {
	if !isAdminReq(w, r) {
		return
	}
	backupMu.Lock()
	if backupCur != nil {
		backupCur.cancel()
	}
	backupMu.Unlock()
	writeJSON(w, map[string]string{"status": "ok"})
}

func adminBackupDownload(w http.ResponseWriter, r *http.Request) {
	if !isAdminReq(w, r) {
		return
	}
	name := r.URL.Query().Get("name")
	if !backupNameRe.MatchString(name) {
		http.Error(w, "Bad name", 400)
		return
	}
	p := filepath.Join(BackupDir, name)
	if _, err := os.Stat(p); err != nil {
		http.Error(w, "Not found", 404)
		return
	}
	w.Header().Set("Content-Type", "application/zip")
	w.Header().Set("Content-Disposition", `attachment; filename="`+name+`"`)
	http.ServeFile(w, r, p)
}

func adminBackupDelete(w http.ResponseWriter, r *http.Request) {
	if !isAdminReq(w, r) {
		return
	}
	name := r.URL.Query().Get("name")
	if !backupNameRe.MatchString(name) {
		http.Error(w, "Bad name", 400)
		return
	}
	os.Remove(filepath.Join(BackupDir, name))
	writeJSON(w, map[string]string{"status": "ok"})
}

func canStartRestore() error {
	backupMu.Lock()
	busy := backupCur != nil
	backupMu.Unlock()
	if busy {
		return fmt.Errorf("сначала дождитесь или отмените текущий бекап")
	}
	if st, _ := getRestore(); st == "restoring" {
		return fmt.Errorf("восстановление уже идёт")
	}
	return nil
}

func adminBackupRestoreByName(w http.ResponseWriter, r *http.Request) {
	if !isAdminReq(w, r) {
		return
	}
	name := r.URL.Query().Get("name")
	if !backupNameRe.MatchString(name) {
		http.Error(w, "Bad name", 400)
		return
	}
	p := filepath.Join(BackupDir, name)
	if _, err := os.Stat(p); err != nil {
		http.Error(w, "Not found", 404)
		return
	}
	if err := canStartRestore(); err != nil {
		http.Error(w, err.Error(), 409)
		return
	}
	setRestore("restoring", "Проверка архива")
	go runRestore(p, false)
	w.WriteHeader(http.StatusAccepted)
	writeJSON(w, map[string]string{"status": "restoring"})
}

func adminBackupImport(w http.ResponseWriter, r *http.Request) {
	if !isAdminReq(w, r) {
		return
	}
	if err := canStartRestore(); err != nil {
		http.Error(w, err.Error(), 409)
		return
	}
	mr, err := r.MultipartReader()
	if err != nil {
		http.Error(w, "Bad request", 400)
		return
	}
	os.MkdirAll(BackupDir, 0o755)
	dst := filepath.Join(BackupDir, ".import_"+uuid.NewString()[:8]+".zip.part")
	ok := false
	for {
		part, err := mr.NextPart()
		if err != nil {
			break
		}
		if part.FormName() != "file" {
			continue
		}
		f, err := os.Create(dst)
		if err != nil {
			http.Error(w, err.Error(), 500)
			return
		}
		_, err = io.Copy(f, part)
		f.Close()
		if err != nil {
			os.Remove(dst)
			http.Error(w, "Ошибка загрузки", 400)
			return
		}
		ok = true
		break
	}
	if !ok {
		os.Remove(dst)
		http.Error(w, "Файл не передан", 400)
		return
	}
	setRestore("restoring", "Проверка архива")
	go runRestore(dst, true)
	w.WriteHeader(http.StatusAccepted)
	writeJSON(w, map[string]string{"status": "restoring"})
}

func apiMaintenance(w http.ResponseWriter, r *http.Request) {
	st, msg := getRestore()
	writeJSON(w, map[string]interface{}{"maintenance": atomic.LoadInt32(&maintenance) == 1, "state": st, "msg": msg})
}

func extractZipTo(zr *zip.ReadCloser, prefix, dst string) error {
	absDst, _ := filepath.Abs(dst)
	for _, f := range zr.File {
		if !strings.HasPrefix(f.Name, prefix) || f.FileInfo().IsDir() {
			continue
		}
		rel := strings.TrimPrefix(f.Name, prefix)
		target := filepath.Join(absDst, filepath.FromSlash(rel))
		if !isUnder(target, absDst) {
			return fmt.Errorf("небезопасный путь в архиве: %s", f.Name)
		}
		if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
			return err
		}
		rc, err := f.Open()
		if err != nil {
			return err
		}
		out, err := os.Create(target)
		if err != nil {
			rc.Close()
			return err
		}
		_, err = io.Copy(out, rc)
		out.Close()
		rc.Close()
		if err != nil {
			return err
		}
		os.Chtimes(target, f.Modified, f.Modified)
	}
	return nil
}

func moveFile(src, dst string) error {
	os.MkdirAll(filepath.Dir(dst), 0o755)
	if err := os.Rename(src, dst); err == nil {
		return nil
	}
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.Create(dst)
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, in); err != nil {
		out.Close()
		return err
	}
	out.Close()
	if st, err := os.Stat(src); err == nil {
		os.Chtimes(dst, st.ModTime(), st.ModTime())
	}
	return os.Remove(src)
}

func moveTree(srcRoot, dstRoot string, skip func(dst string) bool) error {
	return filepath.WalkDir(srcRoot, func(p string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return nil
		}
		rel, _ := filepath.Rel(srcRoot, p)
		dst := filepath.Join(dstRoot, rel)
		if skip != nil && skip(dst) {
			return nil
		}
		return moveFile(p, dst)
	})
}

func runRestore(zipPath string, deleteAfter bool) {
	err := doRestore(zipPath)
	if deleteAfter {
		os.Remove(zipPath)
	}
	if err != nil {
		log.Printf("[Restore] ошибка: %v", err)
		setRestore("error", err.Error())
		return
	}
	setRestore("done", "Восстановление завершено. Войдите заново.")
}

func doRestore(zipPath string) error {
	zr, err := zip.OpenReader(zipPath)
	if err != nil {
		return fmt.Errorf("не удалось открыть архив: %v", err)
	}
	defer zr.Close()
	hasManifest, hasDB := false, false
	for _, f := range zr.File {
		if f.Name == "manifest.json" {
			hasManifest = true
		}
		if f.Name == "db/"+dbFileName {
			hasDB = true
			rc, err := f.Open()
			if err != nil {
				return fmt.Errorf("повреждённый файл БД в архиве")
			}
			head := make([]byte, 16)
			_, _ = io.ReadFull(rc, head)
			rc.Close()
			if !strings.HasPrefix(string(head), "SQLite format 3") {
				return fmt.Errorf("файл БД в архиве не является SQLite")
			}
		}
	}
	if !hasManifest || !hasDB {
		return fmt.Errorf("это не бекап мессенджера (нет manifest.json или db/%s)", dbFileName)
	}

	// 1. Распаковка в staging — пока ничего не тронуто
	setRestore("restoring", "Распаковка архива")
	stage := ".restore_stage_" + uuid.NewString()[:8]
	defer os.RemoveAll(stage)
	for _, p := range []string{"db/", "uploads/", "project/"} {
		if err := extractZipTo(zr, p, filepath.Join(stage, strings.TrimSuffix(p, "/"))); err != nil {
			return err
		}
	}

	// 2. Режим обслуживания и подмена
	setRestore("restoring", "Подмена данных")
	atomic.StoreInt32(&maintenance, 1)
	defer atomic.StoreInt32(&maintenance, 0)
	clientsMu.RLock()
	for c := range clients {
		go c.close()
	}
	clientsMu.RUnlock()
	time.Sleep(1500 * time.Millisecond)

	if sqlDB, err := db.DB(); err == nil {
		sqlDB.Close()
	}
	var swapErr error
	func() {
		for _, suf := range []string{"", "-wal", "-shm"} {
			os.Remove(dbFileName + suf)
		}
		if err := moveFile(filepath.Join(stage, "db", dbFileName), dbFileName); err != nil {
			swapErr = fmt.Errorf("замена БД: %v", err)
			return
		}
		if entries, err := os.ReadDir(UploadDir); err == nil {
			for _, e := range entries {
				os.RemoveAll(filepath.Join(UploadDir, e.Name()))
			}
		}
		os.MkdirAll(UploadDir, 0o755)
		if err := moveTree(filepath.Join(stage, "uploads"), UploadDir, nil); err != nil {
			swapErr = fmt.Errorf("замена файлов: %v", err)
			return
		}
		exe, _ := os.Executable()
		exe, _ = filepath.Abs(exe)
		absBk, _ := filepath.Abs(BackupDir)
		absExp, _ := filepath.Abs(exportTmpDir)
		moveTree(filepath.Join(stage, "project"), ".", func(dst string) bool {
			a, _ := filepath.Abs(dst)
			return a == exe || isUnder(a, absBk) || isUnder(a, absExp)
		})
	}()
	initDB() // переоткрываем БД (из восстановленного файла)
	avatarCache.Range(func(k, v interface{}) bool { avatarCache.Delete(k); return true })
	return swapErr
}

func main() {
	flag.Parse()

	if err := os.MkdirAll(UploadDir, os.ModePerm); err != nil {
		log.Fatalf("[Main] MkdirAll error: %v", err)
	}
	initDB()
	go exportJanitor()
	initFCMv1()

	pushWorkerCount := 8
	for i := 0; i < pushWorkerCount; i++ {
		go pushWorker()
	}
	go sessionExpiryWorker()
	go mediaGarbageCollector()
	go avatarCacheCleaner()
	go initLoginLimiterCleaner()
	go callGarbageCollector()

	certFile, keyFile := *flagCert, *flagKey
	if certFile == "" || keyFile == "" {
		exe, err := os.Executable()
		base := "."
		if err == nil {
			base = filepath.Dir(exe)
		}
		if certFile == "" {
			certFile = filepath.Join(base, "full.pem")
		}
		if keyFile == "" {
			keyFile = filepath.Join(base, "key.pem")
		}
	}

	mux := http.NewServeMux()

	corsHandler := func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			origin := r.Header.Get("Origin")
			if originListed(origin) ||
				origin == "http://localhost" ||
				origin == "https://localhost" ||
				ncAllowed(origin) ||
				strings.HasPrefix(origin, "capacitor://") ||
				strings.HasPrefix(origin, "ionic://") {
				w.Header().Set("Access-Control-Allow-Origin", origin)
			} else if origin == "" {
				w.Header().Set("Access-Control-Allow-Origin", "*")
			}
			w.Header().Add("Vary", "Origin")
			w.Header().Set("Access-Control-Allow-Methods", "GET, POST, PUT, DELETE, OPTIONS")
			w.Header().Set("Access-Control-Allow-Headers", "Authorization, Content-Type")
			w.Header().Set("Access-Control-Allow-Credentials", "true")

			if r.Method == "OPTIONS" {
				w.WriteHeader(http.StatusNoContent)
				return
			}
			next.ServeHTTP(w, r)
		})
	}

	mux.HandleFunc("POST /api/login", apiLogin)
	mux.HandleFunc("POST /api/logout", authMW(apiLogout))
	mux.HandleFunc("GET /api/sessions", authMW(apiSessions))
	mux.HandleFunc("DELETE /api/sessions", authMW(apiSessions))
	mux.HandleFunc("PUT /api/sessions", authMW(apiSessions))

	mux.HandleFunc("GET /api/me", authMW(apiMe))
	mux.HandleFunc("GET /api/search", authMW(apiSearch))
	mux.HandleFunc("GET /api/canhtml", authMW(apiCanHTML))
	mux.HandleFunc("GET /api/avatar", handleAvatar)
	mux.HandleFunc("PUT /api/profile", authMW(apiUpdateProfile))
	mux.HandleFunc("PUT /api/nickname", authMW(apiUpdateNickname))
	mux.HandleFunc("GET /api/nickname", authMW(apiGetNicknames))

	mux.HandleFunc("GET /api/server_settings", authMW(apiServerSettings))
	mux.HandleFunc("PUT /api/server_settings", authMW(apiServerSettings))

	mux.HandleFunc("POST /api/fcm/register", authMW(apiFCMRegister))

	mux.HandleFunc("GET /api/chats", authMW(apiChats))
	mux.HandleFunc("GET /api/messages/", authMW(apiMessages))
	mux.HandleFunc("GET /api/chats_media/", authMW(apiChatMedia))
	mux.HandleFunc("GET /api/search_messages", authMW(apiSearchMessages))

	mux.HandleFunc("POST /api/upload", authMW(apiUpload))

	mux.HandleFunc("POST /api/share", authMW(apiShareCreate))
	mux.HandleFunc("GET /share/", publicShareView)

	mux.HandleFunc("GET /api/push/vapid_public_key", func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte(strings.TrimSpace(VapidPublicKey)))
	})
	mux.HandleFunc("POST /api/push/subscribe", authMW(apiPushSubscribe))
	mux.HandleFunc("GET /api/push/check", authMW(apiPushCheck))
	mux.HandleFunc("GET /api/push/latest", apiPushLatest)
	mux.HandleFunc("POST /api/push/delivered", apiMarkDelivered)

	mux.HandleFunc("GET /api/ext/messages", authMW(apiExtMessages))
	mux.HandleFunc("POST /api/ext/send", authMW(apiExtSend))
	mux.HandleFunc("POST /api/ext/upload", authMW(apiUpload))
	mux.HandleFunc("GET /api/ext/users", authMW(apiExtUsers))
	mux.HandleFunc("DELETE /api/ext/messages/", authMW(apiExtDeleteMessage))

	mux.HandleFunc("GET /admin/users", authMW(adminUsers))
	mux.HandleFunc("POST /admin/users", authMW(adminUsers))
	mux.HandleFunc("PUT /admin/users/update", authMW(adminUpdateUser))
	mux.HandleFunc("PUT /admin/user_display_name", authMW(adminUpdateUserDisplayName))
	mux.HandleFunc("DELETE /admin/users/sessions", authMW(adminKillSessions))
	mux.HandleFunc("DELETE /admin/users", authMW(adminDeleteUser))
	mux.HandleFunc("GET /admin/user_sessions", authMW(adminGetUserSessions))
	mux.HandleFunc("DELETE /admin/user_session", authMW(adminKillOneSession))

	mux.HandleFunc("PUT /admin/user_session/push", authMW(adminSetSessionPush))
	mux.HandleFunc("GET /admin/push_logs", authMW(adminPushLogs))

	mux.HandleFunc("GET /admin/spy/", authMW(adminSpy))
	mux.HandleFunc("GET /admin/media", authMW(adminListMedia))
	mux.HandleFunc("POST /admin/media/delete", authMW(adminDeleteMedia))
	mux.HandleFunc("GET /admin/calls", authMW(adminCalls))
	mux.HandleFunc("GET /admin/env", authMW(adminEnv))
	mux.HandleFunc("PUT /admin/env", authMW(adminEnv))
	mux.HandleFunc("GET /api/maintenance", apiMaintenance)
	mux.HandleFunc("GET /admin/export/pairs", authMW(adminExportPairs))
	mux.HandleFunc("POST /admin/export/start", authMW(adminExportStart))
	mux.HandleFunc("GET /admin/export/status", authMW(adminExportStatus))
	mux.HandleFunc("POST /admin/export/cancel", authMW(adminExportCancel))
	mux.HandleFunc("GET /admin/export/download", authMW(adminExportDownload))
	mux.HandleFunc("GET /admin/backups", authMW(adminBackupsList))
	mux.HandleFunc("POST /admin/backups/start", authMW(adminBackupStart))
	mux.HandleFunc("POST /admin/backups/cancel", authMW(adminBackupCancel))
	mux.HandleFunc("GET /admin/backups/download", authMW(adminBackupDownload))
	mux.HandleFunc("DELETE /admin/backups", authMW(adminBackupDelete))
	mux.HandleFunc("POST /admin/backups/restore", authMW(adminBackupRestoreByName))
	mux.HandleFunc("POST /admin/backups/import", authMW(adminBackupImport))
	mux.HandleFunc("POST /admin/calls/end", authMW(adminEndCall))
	mux.HandleFunc("POST /admin/calls/delete_audio", authMW(adminDeleteCallAudio))
	mux.HandleFunc("POST /api/calls/link_audio", authMW(apiCallLinkAudio))

	mux.HandleFunc("POST /admin/api_token", authMW(adminCreateToken))
	mux.HandleFunc("GET /admin/api_tokens", authMW(adminListTokens))
	mux.HandleFunc("DELETE /admin/api_token", authMW(adminDeleteToken))

	mux.HandleFunc("POST /admin/invite", authMW(adminCreateInvite))
	mux.HandleFunc("GET /admin/invites", authMW(adminListInvites))
	mux.HandleFunc("DELETE /admin/invite", authMW(adminDeleteInvite))
	mux.HandleFunc("GET /api/invite/info", apiInviteInfo)
	mux.HandleFunc("POST /api/invite/use", apiInviteUse)

	mux.HandleFunc("GET /ws", handleWS)

	registerNet(mux)
	mux.HandleFunc("GET /api/rtc_config", authMW(func(w http.ResponseWriter, r *http.Request) {
		settingsMu.RLock()
		defer settingsMu.RUnlock()

		var servers []map[string]interface{}
		nc := ncLoad().Turn
		stun, turn, secret, ttl := nc.Stun, nc.URL, nc.Secret, nc.TTLHours
		if stun == "" {
			stun = globalStunURL
		}
		if turn == "" {
			turn = globalTurnURL
		}
		if secret == "" {
			secret = turnSecret
		}
		if ttl <= 0 {
			ttl = 24 * 365
		}
		split := func(s string) []string { return strings.Fields(strings.ReplaceAll(s, ",", " ")) }
		for _, s := range split(stun) {
			servers = append(servers, map[string]interface{}{"urls": s})
		}
		if turn != "" && secret != "" {
			user := r.Context().Value("user").(*User)
			turnName := fmt.Sprintf("%d:%s", time.Now().Add(time.Duration(ttl)*time.Hour).Unix(), user.Username)
			mac := hmac.New(sha1.New, []byte(secret))
			mac.Write([]byte(turnName))
			turnCred := base64.StdEncoding.EncodeToString(mac.Sum(nil))
			for _, tu := range split(turn) {
				urls := []string{tu + "?transport=udp", tu + "?transport=tcp"}
				if strings.Contains(tu, "?") {
					urls = []string{tu}
				}
				for _, u := range urls {
					servers = append(servers, map[string]interface{}{"urls": u, "username": turnName, "credential": turnCred})
				}
			}
		}

		// внешние STUN/TURN добавляются к своему coturn как резерв
		for _, s := range ncLoad().ICE {
			servers = append(servers, map[string]interface{}{"urls": s.URLs, "username": s.Username, "credential": s.Credential})
		}

		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(servers)
	}))

	mux.HandleFunc("GET /media/", func(w http.ResponseWriter, r *http.Request) {
		safePath := getSafeUploadPath(r.URL.Path)
		if safePath == "" {
			http.Error(w, "Forbidden", 403)
			return
		}

		fileName := filepath.Base(safePath)
		encodedName := url.PathEscape(fileName)

		disposition := "attachment"

		ext := strings.ToLower(filepath.Ext(fileName))
		switch ext {
		case ".jpg", ".jpeg", ".png", ".gif", ".webp", ".mp4", ".webm", ".mov", ".mp3", ".ogg", ".wav", ".m4a", ".aac":
			disposition = "inline"
		}

		w.Header().Set("Cache-Control", "public, max-age=31536000, immutable")
		w.Header().Set("Content-Disposition", fmt.Sprintf(`%s; filename="%s"; filename*=UTF-8''%s`, disposition, fileName, encodedName))

		// БЛОКИРУЕМ САМОДЕЯТЕЛЬНОСТЬ ANDROID И FLUTTER CACHE MANAGER
		if disposition == "attachment" {
			w.Header().Set("Content-Type", "application/octet-stream")
		} else {
			// Принудительно задаем правильные MIME-типы для медиа,
			// чтобы Flutter сохранял файлы с правильным расширением
			switch ext {
			case ".webm":
				w.Header().Set("Content-Type", "audio/webm")
			case ".m4a":
				w.Header().Set("Content-Type", "audio/mp4")
			case ".mp4":
				w.Header().Set("Content-Type", "video/mp4")
			case ".mp3":
				w.Header().Set("Content-Type", "audio/mpeg")
			case ".ogg":
				w.Header().Set("Content-Type", "audio/ogg")
			case ".wav":
				w.Header().Set("Content-Type", "audio/wav")
			}
		}

		http.ServeFile(w, r, safePath)
	})

	mux.HandleFunc("GET /icon.svg", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "image/svg+xml")
		w.Header().Set("Cache-Control", "public, max-age=31536000")
		w.Write([]byte(iconSVG))
	})
	mux.HandleFunc("GET /manifest.json", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Write([]byte(`{"name":"__APP__","short_name":"__APP__","start_url":"/","display":"standalone","background_color":"#0d0d0d","theme_color":"#0d0d0d","icons":[{"src":"/external/icon.png","sizes":"192x192","type":"image/png","purpose":"any"},{"src":"/external/icon.png","sizes":"512x512","type":"image/png","purpose":"maskable"}]}`))
	})

	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-cache, no-store, must-revalidate")
		path := r.URL.Path
		if path == "/" {
			path = "/index.html"
		}

		// Защита пути и чтение из папки web
		cleanPath := filepath.Clean(path)
		fullPath := filepath.Join("web", cleanPath)

		data, err := os.ReadFile(fullPath)
		if err != nil {
			// Фолбэк на index.html для Vue роутера
			index, err := os.ReadFile(filepath.Join("web", "index.html"))
			if err != nil {
				http.Error(w, "PWA files not found in 'web' folder", http.StatusNotFound)
				return
			}
			w.Write(index)
			return
		}

		// Задаем правильные MIME-типы
		switch {
		case strings.HasSuffix(cleanPath, ".css"):
			w.Header().Set("Content-Type", "text/css")
		case strings.HasSuffix(cleanPath, ".js"):
			w.Header().Set("Content-Type", "application/javascript")
		case strings.HasSuffix(cleanPath, ".svg"):
			w.Header().Set("Content-Type", "image/svg+xml")
		case strings.HasSuffix(cleanPath, ".png"):
			w.Header().Set("Content-Type", "image/png")
		case strings.HasSuffix(cleanPath, ".json"):
			w.Header().Set("Content-Type", "application/json")
		case strings.HasSuffix(cleanPath, ".html"):
			w.Header().Set("Content-Type", "text/html")
		}
		w.Write(data)
	})

	port := *flagPort
	useTLS := false
	if _, err := os.Stat(certFile); err == nil {
		if _, err := os.Stat(keyFile); err == nil {
			useTLS = true
		}
	}

	if useTLS {
		if port == "" {
			port = "443"
		}
		fmt.Printf("[*] HTTPS на порту %s\n", port)
		log.Fatal(http.ListenAndServeTLS("0.0.0.0:"+port, certFile, keyFile, brandMW(corsHandler(mux))))
	} else {
		if port == "" {
			port = "8000"
		}
		fmt.Printf("[!] HTTP на порту %s\n", port)
		log.Fatal(http.ListenAndServe("0.0.0.0:"+port, brandMW(corsHandler(mux))))
	}
}

// настройки server.env из веб-админки; применяются после перезапуска
var envKeys = []string{"STUN_URL", "MAX_UPLOAD_MB", "SESSION_MAX_DAYS", "MEDIA_PAGE_SIZE", "EXPORT_PAGE_SIZE", "APP_NAME", "BRAND", "CORS_ORIGINS", "PORT", "TLS_CERT", "TLS_KEY", "UPLOAD_DIR", "BACKUP_DIR", "SECRET_KEY", "VAPID_PUBLIC_KEY", "VAPID_PRIVATE_KEY", "VAPID_SUBJECT", "FCM_SERVICE_ACCOUNT_FILE", "FCM_PROJECT_ID", "TURN_URL", "TURN_SECRET"}

func adminEnv(w http.ResponseWriter, r *http.Request) {
	u, _ := ctxUser(r)
	if !u.IsAdmin {
		http.Error(w, "Forbidden", 403)
		return
	}
	vals := map[string]string{}
	b, _ := os.ReadFile("server.env")
	for _, l := range strings.Split(string(b), "\n") {
		if k, v, ok := strings.Cut(strings.TrimSpace(l), "="); ok {
			vals[k] = v
		}
	}
	secret := func(k string) bool { return k == "SECRET_KEY" || k == "VAPID_PRIVATE_KEY" || k == "TURN_SECRET" }
	if r.Method == http.MethodPut {
		var in map[string]string
		if json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<16)).Decode(&in) != nil {
			http.Error(w, "Bad JSON", 400)
			return
		}
		for _, k := range envKeys {
			v, ok := in[k]
			// пустое секретное поле означает «не менять»
			if !ok || strings.ContainsAny(v, "\r\n") || (v == "" && secret(k)) {
				continue
			}
			vals[k] = strings.TrimSpace(v)
		}
		out := ""
		for k, v := range vals {
			if v != "" {
				out += k + "=" + v + "\n"
			}
		}
		if os.WriteFile("server.env.tmp", []byte(out), 0600) != nil || os.Rename("server.env.tmp", "server.env") != nil {
			http.Error(w, "Write failed", 500)
			return
		}
		w.WriteHeader(204)
		return
	}
	// чего нет в server.env, берём из работающего сервера
	settingsMu.RLock()
	cur := map[string]string{
		"APP_NAME": appName(), "BRAND": brandName(), "CORS_ORIGINS": getEnv("CORS_ORIGINS", ""),
		"PORT": *flagPort, "TLS_CERT": *flagCert, "TLS_KEY": *flagKey,
		"UPLOAD_DIR": UploadDir, "BACKUP_DIR": BackupDir, "SECRET_KEY": SecretKey,
		"VAPID_PUBLIC_KEY": VapidPublicKey, "VAPID_PRIVATE_KEY": VapidPrivateKey, "VAPID_SUBJECT": VapidSubject,
		"FCM_SERVICE_ACCOUNT_FILE": FCMServiceAccountFile, "FCM_PROJECT_ID": FCMProjectID,
		"TURN_URL": globalTurnURL, "TURN_SECRET": turnSecret, "STUN_URL": globalStunURL,
		"MAX_UPLOAD_MB": fmt.Sprint(globalMaxUploadMB), "SESSION_MAX_DAYS": fmt.Sprint(globalSessionMaxDays),
		"MEDIA_PAGE_SIZE": fmt.Sprint(adminMediaPageSize), "EXPORT_PAGE_SIZE": fmt.Sprint(exportPageSize),
	}
	settingsMu.RUnlock()
	res, hints := map[string]string{}, map[string]string{}
	for _, k := range envKeys {
		res[k] = vals[k]
		if res[k] == "" {
			res[k] = cur[k]
		}
		if secret(k) {
			if res[k] != "" {
				hints[k] = "задан (скрыт)"
			} else {
				hints[k] = "не задан"
			}
			res[k] = ""
		} else if res[k] == "" {
			hints[k] = "не задано"
		}
	}
	if res["PORT"] == "" {
		hints["PORT"] = "авто: 443 с TLS, 8000 без него"
	}
	for _, k := range []string{"TLS_CERT", "TLS_KEY"} {
		if res[k] == "" {
			hints[k] = "авто"
		}
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]any{"values": res, "hints": hints})
}