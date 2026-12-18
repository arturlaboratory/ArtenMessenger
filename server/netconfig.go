package main

import (
	"encoding/json"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"strings"
	"sync"
)

type ncICE struct {
	URLs       string `json:"urls"`
	Username   string `json:"username,omitempty"`
	Credential string `json:"credential,omitempty"`
}

type ncTurn struct {
	Stun     string `json:"stun"`
	URL      string `json:"url"`
	Secret   string `json:"secret"`
	TTLHours int    `json:"ttl_hours"`
}

type ncConfig struct {
	Primary string   `json:"primary"`
	Turn    ncTurn   `json:"turn"`
	Domains []string `json:"domains"`
	ICE     []ncICE  `json:"ice"`
}

const ncFile = "netconfig.json"

var (
	ncMu   sync.RWMutex
	ncHost = regexp.MustCompile(`^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:\d{1,5})?$`)
)

func ncLoad() (c ncConfig) {
	ncMu.RLock()
	defer ncMu.RUnlock()
	if b, err := os.ReadFile(ncFile); err == nil {
		json.Unmarshal(b, &c)
	}
	return
}

// ncNorm приводит "https://host:443/path" к "host:443"
func ncNorm(s string) string {
	s = strings.TrimSpace(s)
	s = strings.TrimPrefix(strings.TrimPrefix(s, "https://"), "http://")
	return strings.TrimSpace(strings.SplitN(s, "/", 2)[0])
}

// checkIsAdmin проверяет права администратора по Cookie, Authorization Header или Query параметру
func checkIsAdmin(r *http.Request) bool {
	tok := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	if tok == "" || tok == "null" {
		tok = r.URL.Query().Get("token")
		if tok == "" {
			tok = r.URL.Query().Get("api_token")
		}
	}
	if tok == "" {
		if c, err := r.Cookie("an_tok"); err == nil && c.Value != "" {
			tok = c.Value
		}
	}
	if tok == "" {
		return false
	}
	username, ok := validateToken(tok)
	if !ok {
		return false
	}
	var u User
	if err := db.Where("LOWER(username) = LOWER(?)", username).First(&u).Error; err != nil {
		return false
	}
	return u.IsAdmin && !u.IsFrozen
}

func registerNet(mux *http.ServeMux) {
	// Доступ к админке: если не авторизован или не админ — мгновенный редирект на главную страницу "/"
	mux.HandleFunc("GET /admin", func(w http.ResponseWriter, r *http.Request) {
		if !checkIsAdmin(r) {
			http.Redirect(w, r, "/", http.StatusFound)
			return
		}
		w.Header().Set("Cache-Control", "no-store, no-cache, must-revalidate")
		if _, err := os.Stat("admin.html"); err == nil {
			http.ServeFile(w, r, "admin.html")
		} else if _, err := os.Stat("admin/admin.html"); err == nil {
			http.ServeFile(w, r, "admin/admin.html")
		} else {
			http.ServeFile(w, r, "web/admin.html")
		}
	})

	mux.HandleFunc("GET /admin/network", func(w http.ResponseWriter, r *http.Request) {
		if !checkIsAdmin(r) {
			http.Redirect(w, r, "/", http.StatusFound)
			return
		}
		w.Header().Set("Cache-Control", "no-store, no-cache, must-revalidate")
		if _, err := os.Stat("network.html"); err == nil {
			http.ServeFile(w, r, "network.html")
		} else {
			http.ServeFile(w, r, "admin/network.html")
		}
	})

	// Публично только домены: пароли TURN без авторизации не отдаются
	mux.HandleFunc("GET /api/netconfig", func(w http.ResponseWriter, r *http.Request) {
		c := ncLoad()
		if c.Domains == nil {
			c.Domains = []string{}
		}
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(map[string]any{"primary": c.Primary, "domains": c.Domains})
	})

	mux.HandleFunc("GET /admin/netconfig", authMW(func(w http.ResponseWriter, r *http.Request) {
		if !isAdminReq(w, r) {
			return
		}
		c := ncLoad()
		if c.Primary == "" {
			c.Primary = r.Host
		}
		settingsMu.RLock()
		if c.Turn.Stun == "" {
			c.Turn.Stun = globalStunURL
		}
		if c.Turn.URL == "" {
			c.Turn.URL = globalTurnURL
		}
		if c.Turn.Secret == "" {
			c.Turn.Secret = turnSecret
		}
		settingsMu.RUnlock()
		if c.Turn.TTLHours <= 0 {
			c.Turn.TTLHours = 24 * 365
		}
		if c.Domains == nil {
			c.Domains = []string{}
		}
		if c.ICE == nil {
			c.ICE = []ncICE{}
		}
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(c)
	}))

	mux.HandleFunc("PUT /admin/netconfig", authMW(func(w http.ResponseWriter, r *http.Request) {
		if !isAdminReq(w, r) {
			return
		}
		var c ncConfig
		if json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<16)).Decode(&c) != nil {
			http.Error(w, "Bad JSON", http.StatusBadRequest)
			return
		}
		// При смене основного адреса прежний автоматически становится резервным
		prev := ncLoad().Primary
		if prev == "" {
			prev = r.Host
		}
		if c.Primary = ncNorm(c.Primary); c.Primary == "" {
			c.Primary = prev
		}
		if !ncHost.MatchString(c.Primary) {
			http.Error(w, "Некорректный основной адрес", http.StatusBadRequest)
			return
		}
		seen := map[string]bool{c.Primary: true}
		list := []string{}
		for _, d := range append([]string{prev}, c.Domains...) {
			if d = ncNorm(d); d != "" && ncHost.MatchString(d) && !seen[d] {
				seen[d] = true
				list = append(list, d)
			}
		}
		c.Domains = list
		ice := []ncICE{}
		for _, e := range c.ICE {
			if e.URLs = strings.TrimSpace(e.URLs); e.URLs != "" {
				ice = append(ice, e)
			}
		}
		c.ICE = ice
		if c.Turn.TTLHours <= 0 {
			c.Turn.TTLHours = 24 * 365
		}
		b, _ := json.MarshalIndent(c, "", " ")
		ncMu.Lock()
		defer ncMu.Unlock()
		// Атомарная запись: сначала временный файл, затем замена
		if os.WriteFile(ncFile+".tmp", b, 0600) != nil || os.Rename(ncFile+".tmp", ncFile) != nil {
			http.Error(w, "Write failed", http.StatusInternalServerError)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(c)
	}))
}

// ncAllowed проверяет, разрешён ли CORS-запрос с указанного origin
func ncAllowed(origin string) bool {
	u, err := url.Parse(origin)
	if err != nil || u.Scheme != "https" {
		return false
	}
	c := ncLoad()
	if c.Primary == u.Host {
		return true
	}
	for _, d := range c.Domains {
		if d == u.Host {
			return true
		}
	}
	return false
}