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
	"compress/gzip"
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

// ── 初始化状态兜底 ──
//
// 现象：8124 工作台「状态监控」永远停在「正在初始化系统，预计需要 20 分钟...」，
// 但底部 supervisor/cli/dns/audio/observer/multicast/core 七个服务全绿，系统早就跑完了。
//
// 根因：wacd 把初始化进度写在 /var/run/store/setup.store（tmpfs），由它自己的
// 「默认预装」流程（definst）创建。我们的镜像走官方 HAOS 底座，不带冬瓜的预装流程
// （wgmate.state 里 integrate/addons 都是 false），所以这个文件从来没被创建过，于是：
//
//	GET /v1/os/stagedetail → {"data":null,"err":"open /var/run/store/setup.store: ..."}
//	GET /v1/status/setup   → {"skip":"","value":""}     ← 连 process 字段都没有
//	GET /v1/os/init        → false
//
// 前端（工作台 chunk index-8a2e6c71.js）只认 status.process 判断阶段：
// 值是 app / ha_finish 才算完成，否则横幅常驻并每 2 秒轮询。
//
// 修法：只在 stagedetail 明确报 setup.store 不存在时，才把 init 补成 true、
// 把 status/setup 补成完成态（数值照抄冬瓜原厂同版本的响应）。真初始化时
// 文件存在，这里一律不介入，不影响正常流程。

// doneSetup 是冬瓜原厂「初始化已完成」时 /v1/status/setup 的真实字段值。
// 注意 load_addons 是 off：我们本来就没装冬瓜的默认加载项。
func doneSetup(skip string) map[string]any {
	return map[string]any{
		"addons":      "",
		"app":         "",
		"integration": "",
		"process":     "ha_finish",
		"setup":       "",
		"ready":       "on",
		"check":       "on",
		"load_addons": "off",
		"ha_start":    "on",
		"ha_finish":   "on",
		"skip":        skip,
	}
}

var upstreamClient = &http.Client{Timeout: 5 * time.Second}

func upstreamGet(path string) ([]byte, error) {
	req, err := http.NewRequest(http.MethodGet, strings.TrimRight(*upstream, "/")+path, nil)
	if err != nil {
		return nil, err
	}
	resp, err := upstreamClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	return io.ReadAll(io.LimitReader(resp.Body, 1<<20))
}

var (
	missMu     sync.Mutex
	missValue  bool
	missExpire time.Time
	compatOnce sync.Once
)

// setupStoreMissing 报告 wacd 是否压根没生成 setup.store（= 我们 overlay 的场景）。
// 结果缓存 30 秒：前端会每 2 秒轮询，不能每次都多打一次上游。
func setupStoreMissing() bool {
	missMu.Lock()
	defer missMu.Unlock()
	if time.Now().Before(missExpire) {
		return missValue
	}
	body, err := upstreamGet("/v1/os/stagedetail")
	missValue = err == nil && strings.Contains(string(body), "setup.store")
	missExpire = time.Now().Add(30 * time.Second)
	return missValue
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

// ── 面板前端 chunk 补丁 ──
//
// 冬瓜面板把「启动状态」那排服务灯的名字写死在懒加载 chunk 里：
//
//	["supervisor","cli","dns","audio","observer","multicast","core"]
//
// multicast 插件官方 2026.12 起新装系统不再安装，这个槽位永远查不到、前端永远转圈。
// 这里把数组里的 multicast 去掉。chunk 文件名随面板版本变，所以按内容命中，不按路径。

const (
	panelSlotOld = `["supervisor","cli","dns","audio","observer","multicast","core"]`
	panelSlotNew = `["supervisor","cli","dns","audio","observer","core"]`
)

var patchLogOnce sync.Map // path -> struct{}，同一个 chunk 只记一次日志

// patchPanelJS 取上游的 .js 资源并打补丁。
// ok=false 表示没命中或上游异常，调用方原样反代。
func patchPanelJS(path, rawQuery string) ([]byte, bool) {
	target := path
	if rawQuery != "" {
		target += "?" + rawQuery
	}
	req, err := http.NewRequest(http.MethodGet, strings.TrimRight(*upstream, "/")+target, nil)
	if err != nil {
		return nil, false
	}
	// 要明文，方便直接做字符串替换
	req.Header.Set("Accept-Encoding", "identity")

	c := &http.Client{Timeout: 30 * time.Second}
	resp, err := c.Do(req)
	if err != nil {
		return nil, false
	}
	defer resp.Body.Close()

	var reader io.Reader = io.LimitReader(resp.Body, 32<<20)
	if strings.EqualFold(resp.Header.Get("Content-Encoding"), "gzip") {
		zr, gerr := gzip.NewReader(reader)
		if gerr != nil {
			return nil, false
		}
		defer zr.Close()
		reader = io.LimitReader(zr, 32<<20)
	}
	body, err := io.ReadAll(reader)
	if err != nil {
		return nil, false
	}
	if !bytes.Contains(body, []byte(panelSlotOld)) {
		return nil, false
	}
	out := bytes.ReplaceAll(body, []byte(panelSlotOld), []byte(panelSlotNew))
	if _, seen := patchLogOnce.LoadOrStore(path, struct{}{}); !seen {
		say("面板 chunk 补丁生效 %s（%d → %d 字节，已去掉 multicast 槽位）", path, len(body), len(out))
	}
	return out, true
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

	// 初始化状态兜底：setup.store 从未生成时（我们 overlay 的固有情况），
	// 前端会误判「正在初始化」，横幅常驻。只在上游确实缺文件时才补。
	mux.HandleFunc("/v1/status/setup", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || !setupStoreMissing() {
			rp.ServeHTTP(w, r)
			return
		}
		skip := ""
		if body, err := upstreamGet("/v1/status/setup"); err == nil {
			var m struct {
				Data struct {
					Data map[string]any `json:"data"`
				} `json:"data"`
			}
			if json.Unmarshal(body, &m) == nil && m.Data.Data != nil {
				if _, has := m.Data.Data["process"]; has {
					rp.ServeHTTP(w, r) // 上游已给出真实阶段，不干预
					return
				}
				if s, ok := m.Data.Data["skip"].(string); ok {
					skip = s
				}
			}
		}
		compatOnce.Do(func() { say("setup.store 不存在（无预装流程）→ 补成完成态，停止「正在初始化」横幅") })
		writeOK(w, doneSetup(skip))
	})

	// 进度详情弹窗的数据源，同样补成「安装流程结束」。
	mux.HandleFunc("/v1/os/stagedetail", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || !setupStoreMissing() {
			rp.ServeHTTP(w, r)
			return
		}
		writeOK(w, map[string]any{
			"status": map[string]any{
				"process": "app", "setup": "off", "ready": "on", "check": "on",
				"load_addons": "off", "ha_start": "on", "ha_finish": "on",
				"skip": "", "addons": "off", "app": "on", "integration": "off",
			},
			"upgrade": map[string]any{
				"version":  map[string]any{"time": "", "from": "", "to": ""},
				"begin":    "", "end": "", "run_time": 0, "error": "", "status": "none",
			},
			"integrations": map[string]any{"items": map[string]any{}, "status": map[string]any{"info": "end"}},
			"addons":       map[string]any{"items": map[string]any{}, "status": map[string]any{"info": "end"}},
		})
	})

	// init=false 会让前端切到「预装中」那套 4 步视图（我们根本不跑预装）。
	// 只有在 setup.store 缺失这个畸形态下才补 true。
	mux.HandleFunc("/v1/os/init", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || !setupStoreMissing() {
			rp.ServeHTTP(w, r)
			return
		}
		writeOK(w, true)
	})

	// 去掉 multicast 槽位。
	//
	// 官方 2026-11-17 公告弃用 multicast 插件：Supervisor 2026.10 加了 enabled 开关，
	// 2026.12 起新安装不再装它，后续版本直接移除。我们镜像的 Supervisor 就是 2026.12，
	// 干净盘首启属于「新安装」，所以这个容器压根不存在。
	//
	// 但 wacd 仍然固定返回 supervisor/cli/dns/audio/observer/multicast/core 七个槽位，
	// 查不到时给空值；前端对「查不到」没有分支，只会一直转圈。
	//
	// 注意：前端「启动状态」那一排灯读的是 /v1/status/image（固定 7 类，含 core），
	// 不是 /v1/status/container（那是实际容器名，新版叫 homeassistant 而不是 core）。
	// 两个接口都过滤掉 multicast 这个 key。
	//
	// 只动 GET；上游失败、JSON 结构不对、key 本来就不存在 —— 一律原样反代，
	// 绝不把面板搞坏。
	stripMulticast := func(path string) ([]byte, bool) {
		// /v1/status/image 要遍历 docker 镜像，实测冷启动时能跑几十秒，
		// upstreamGet 的 5 秒超时会把它打回「原样反代」，等于没过滤。
		// 这里单独给 60 秒。
		c := &http.Client{Timeout: 60 * time.Second}
		req, err := http.NewRequest(http.MethodGet, strings.TrimRight(*upstream, "/")+path, nil)
		if err != nil {
			return nil, false
		}
		resp, err := c.Do(req)
		if err != nil {
			return nil, false
		}
		defer resp.Body.Close()
		body, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
		if err != nil {
			return nil, false
		}
		var m map[string]any
		if json.Unmarshal(body, &m) != nil {
			return nil, false
		}
		outer, _ := m["data"].(map[string]any)
		inner, _ := outer["data"].(map[string]any)
		if inner == nil {
			return nil, false
		}
		if _, has := inner["multicast"]; !has {
			return nil, false
		}
		delete(inner, "multicast")
		out, err := json.Marshal(m)
		if err != nil {
			return nil, false
		}
		return out, true
	}

	handleStrip := func(base string) http.HandlerFunc {
		return func(w http.ResponseWriter, r *http.Request) {
			if r.Method != http.MethodGet {
				rp.ServeHTTP(w, r)
				return
			}
			path := base
			if r.URL.RawQuery != "" {
				path += "?" + r.URL.RawQuery
			}
			out, ok := stripMulticast(path)
			if !ok {
				rp.ServeHTTP(w, r)
				return
			}
			w.Header().Set("Content-Type", "application/json; charset=utf-8")
			_, _ = w.Write(out)
		}
	}

	mux.HandleFunc("/v1/status/container", handleStrip("/v1/status/container"))
	mux.HandleFunc("/v1/status/image", handleStrip("/v1/status/image"))

	// 前端「启动状态」那一排服务灯是写死的数组，在懒加载 chunk 里（主 JS 搜不到
	// multicast 字样）：
	//
	//	["supervisor","cli","dns","audio","observer","multicast","core"]
	//
	// 每个名字再去 /v1/status/image 查一次。所以只过滤接口不够——名字还在数组里，
	// 灯就还在（查不到就一直转圈）。这里把数组里的 multicast 去掉。
	//
	// chunk 文件名会随面板版本变，所以不按路径匹配，而是对任何 .js 资源做
	// 「内容命中才改」的替换；没命中就原样反代，绝不影响其它脚本。
	mux.Handle("/", http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, ".js") {
			if out, ok := patchPanelJS(r.URL.Path, r.URL.RawQuery); ok {
				w.Header().Set("Content-Type", "application/javascript; charset=utf-8")
				// 改了内容就不能让浏览器拿旧缓存
				w.Header().Set("Cache-Control", "no-store, must-revalidate")
				_, _ = w.Write(out)
				return
			}
		}
		rp.ServeHTTP(w, r)
	}))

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
