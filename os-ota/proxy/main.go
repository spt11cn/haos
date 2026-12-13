// wg-panel-proxy —— 8124 面板前置代理
//
// 冬瓜面板（waxgourd-assistant，wacd）的「系统升级」按钮是在 wacd 内部拼下载地址的，
// 依赖冬瓜自家固件标识（OS_SUBID），在我们的自建镜像上永远报「未找到OS_SUBID」，
// 而且它下载的是冬瓜固件——所以按钮本身没法通过换 wgsys 救回来。
//
// 这里把 wacd 挪到 8125，自己占 8124：
//   - 所有普通请求（含 WebSocket 终端）原样反代到 wacd
//   - POST /v1/os/upgrade/set  → 触发 /usr/libexec/wg-ota（拉 spt11cn/haos 的 Release）
//   - *    /v1/os/upgrade/downfile → 直接返回我们 Release 的下载地址（面板「手动升级」会显示它）
//   - POST /v1/permission/set-all  → 空 body / {} / null 一律 400（否则 42 条权限被清零）
//
// 编译：CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags "-s -w"
package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"io"
	"log"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"
)

const (
	repoSlug = "spt11cn/haos"
	assetFmt = "haos_generic-aarch64-%s.raucb"
)

var (
	listenAddr = flag.String("listen", "0.0.0.0:8124", "监听地址（面板端口）")
	upstream   = flag.String("upstream", "http://127.0.0.1:8125", "wacd 真实地址")
	otaScript  = flag.String("ota", "/usr/libexec/wg-ota", "OTA 脚本")
	logFile    = flag.String("log", "/mnt/data/wg-panel-proxy.log", "日志文件")
)

var (
	verMu     sync.Mutex
	verCache  string
	verExpire time.Time
)

func say(format string, a ...any) {
	log.Printf(format, a...)
}

// latestVersion 从 GitHub Release API 取最新 tag，缓存 5 分钟（只在 downfile 用到）
func latestVersion() string {
	verMu.Lock()
	defer verMu.Unlock()
	if verCache != "" && time.Now().Before(verExpire) {
		return verCache
	}
	c := &http.Client{Timeout: 8 * time.Second}
	resp, err := c.Get("https://api.github.com/repos/" + repoSlug + "/releases/latest")
	if err != nil {
		return verCache
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	var d struct {
		TagName string `json:"tag_name"`
	}
	if json.Unmarshal(body, &d) == nil && d.TagName != "" {
		verCache, verExpire = d.TagName, time.Now().Add(5*time.Minute)
	}
	return verCache
}

func downloadURL(ver string) string {
	if ver == "" {
		ver = latestVersion()
	}
	if ver == "" {
		return ""
	}
	return "https://github.com/" + repoSlug + "/releases/download/" + ver + "/" + strings.Replace(assetFmt, "%s", ver, 1)
}

// pickVersion 从请求体里挑版本号（面板不同版本用的大小写不同）
func pickVersion(body []byte) string {
	var m map[string]any
	if json.Unmarshal(body, &m) != nil {
		return ""
	}
	for _, k := range []string{"target_version", "targetVersion", "TargetVersion", "version", "Version", "target", "Target"} {
		if v, ok := m[k]; ok {
			if s, ok := v.(string); ok && s != "" {
				return strings.TrimSpace(s)
			}
		}
	}
	return ""
}

func writeOK(w http.ResponseWriter, data any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	json.NewEncoder(w).Encode(map[string]any{
		"status":  0,
		"message": "ok",
		"data":    map[string]any{"data": data, "err": ""},
	})
}

func writeErr(w http.ResponseWriter, code int, msg string) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(code)
	json.NewEncoder(w).Encode(map[string]any{"status": code, "message": msg, "data": map[string]any{}})
}

// guardSetAll 拦住 /v1/permission/set-all 的空请求体。
//
// wacd 的这个接口不校验缺失字段：body 为 `{}` / 空 / null 时，它把 42 条菜单权限
// 的 display_permission、execute_permission 全部写成 0，还返回 200 ok。
// 前端随后按权限过滤路由 → 路由表为空 → 登录成功后全站落 #/404。
// 恢复要用 POST /v1/permission/reset，所以这里直接把危险请求拒掉。
//
// 返回 false 表示已写响应、不要再反代。
func guardSetAll(w http.ResponseWriter, r *http.Request) bool {
	body, err := io.ReadAll(io.LimitReader(r.Body, 64<<10))
	if err != nil {
		writeErr(w, http.StatusBadRequest, "读取请求体失败")
		return false
	}
	trimmed := strings.TrimSpace(string(body))
	empty := trimmed == "" || trimmed == "null"
	if !empty {
		var m map[string]any
		if json.Unmarshal(body, &m) == nil && len(m) == 0 {
			empty = true
		}
	}
	r.Body = io.NopCloser(bytes.NewReader(body))
	if !empty {
		return true
	}
	say("拒绝 set-all 空请求体（会把 42 条权限清零）from=%s body=%q", r.RemoteAddr, trimmed)
	writeErr(w, http.StatusBadRequest,
		"refused: empty body resets all permissions to 0; use POST /v1/permission/reset")
	return false
}

func main() {
	flag.Parse()
	if f, err := os.OpenFile(*logFile, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644); err == nil {
		log.SetOutput(f)
	}
	u, err := url.Parse(*upstream)
	if err != nil {
		say("upstream 解析失败: %v", err)
		os.Exit(1)
	}
	rp := httputil.NewSingleHostReverseProxy(u)
	rp.ErrorHandler = func(w http.ResponseWriter, r *http.Request, err error) {
		say("反代失败 %s %s: %v", r.Method, r.URL.Path, err)
		http.Error(w, "wacd unavailable", http.StatusBadGateway)
	}

	mux := http.NewServeMux()

	mux.HandleFunc("/v1/os/upgrade/set", func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(io.LimitReader(r.Body, 8<<10))
		ver := pickVersion(body)
		say("升级请求 ver=%q body=%s", ver, string(body))
		cmd := exec.Command(*otaScript)
		if ver != "" {
			cmd = exec.Command(*otaScript, ver)
		}
		cmd.SysProcAttr = detach()
		if err := cmd.Start(); err != nil {
			say("wg-ota 启动失败: %v", err)
			writeOK(w, "")
			return
		}
		go func() { _ = cmd.Wait() }()
		writeOK(w, "")
	})

	mux.HandleFunc("/v1/os/upgrade/downfile", func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(io.LimitReader(r.Body, 8<<10))
		ver := pickVersion(body)
		url := downloadURL(ver)
		say("下载地址请求 ver=%q -> %q", ver, url)
		writeOK(w, map[string]string{"downUrl": url})
	})

	// 权限接口护栏：空 body 会把 42 条菜单权限全部清零（wacd 不校验）
	mux.HandleFunc("/v1/permission/set-all", func(w http.ResponseWriter, r *http.Request) {
		if !guardSetAll(w, r) {
			return
		}
		rp.ServeHTTP(w, r)
	})

	mux.Handle("/", rp)

	srv := &http.Server{
		Addr:              *listenAddr,
		Handler:           mux,
		ReadHeaderTimeout: 15 * time.Second,
	}
	say("wg-panel-proxy 启动 listen=%s upstream=%s", *listenAddr, *upstream)
	if err := srv.ListenAndServe(); err != nil {
		say("退出: %v", err)
		os.Exit(1)
	}
}
