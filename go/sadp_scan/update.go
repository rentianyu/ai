package main

// 检查更新与自我更新。
//
// 设计要点：
//   - 先做 2 秒 TCP 探测，连不上外网就**静默跳过**，不拖慢现场内网使用；
//   - 版本清单是一个小 JSON（默认 https://f.xbta.cc/dl/sadp/latest.json），
//     可用环境变量 SADP_UPDATE_URL 覆盖（自建镜像/离线测试）；
//   - 下载后校验 SHA256 再替换，Linux 用原子 rename，Windows 用批处理延迟替换；
//   - 通过多架构自解压脚本运行时（SADP_SELF 有值），更新整个脚本而不是解压出的临时二进制。

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"
)

const defaultLatestURL = "https://f.xbta.cc/dl/sadp/latest.json"

type updateFile struct {
	URL    string `json:"url"`
	SHA256 string `json:"sha256"`
	Size   int64  `json:"size"`
}

type latestInfo struct {
	Version string                `json:"version"`
	Updated string                `json:"updated"`
	Notes   string                `json:"notes"`
	Files   map[string]updateFile `json:"files"`
}

func latestURL() string {
	if v := os.Getenv("SADP_UPDATE_URL"); v != "" {
		return v
	}
	return defaultLatestURL
}

// probeOnline 快速判断能否连外网：对清单域名做 2 秒 TCP 探测。
// 失败即认为离线，调用方静默跳过检查（现场内网机器不会因此卡住）。
func probeOnline() bool {
	u, err := url.Parse(latestURL())
	if err != nil || u.Hostname() == "" {
		return false
	}
	port := u.Port()
	if port == "" {
		if u.Scheme == "https" {
			port = "443"
		} else {
			port = "80"
		}
	}
	c, err := net.DialTimeout("tcp", net.JoinHostPort(u.Hostname(), port), 2*time.Second)
	if err != nil {
		return false
	}
	c.Close()
	return true
}

func fetchLatest() (*latestInfo, error) {
	client := &http.Client{Timeout: 6 * time.Second}
	url := latestURL()
	if strings.Contains(url, "?") {
		url += "&t=" + strconv.FormatInt(time.Now().Unix(), 10)
	} else {
		url += "?t=" + strconv.FormatInt(time.Now().Unix(), 10)
	}
	req, err := http.NewRequest("GET", url, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "sadp_scan/"+version)
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	var li latestInfo
	if err := json.NewDecoder(io.LimitReader(resp.Body, 64*1024)).Decode(&li); err != nil {
		return nil, err
	}
	if strings.TrimSpace(li.Version) == "" {
		return nil, fmt.Errorf("版本清单缺少 version 字段")
	}
	return &li, nil
}

// verLess 语义化比较：2.10.0 > 2.9.9；非数字段按 0 处理
func verNums(v string) []int {
	v = strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(v), "v"))
	parts := strings.FieldsFunc(v, func(r rune) bool {
		return r == '.' || r == '-' || r == '+' || r == '_'
	})
	out := make([]int, 0, len(parts))
	for _, p := range parts {
		n, err := strconv.Atoi(p)
		if err != nil {
			out = append(out, 0)
			continue
		}
		out = append(out, n)
	}
	return out
}

func verLess(cur, remote string) bool {
	a, b := verNums(cur), verNums(remote)
	n := len(a)
	if len(b) > n {
		n = len(b)
	}
	for i := 0; i < n; i++ {
		x, y := 0, 0
		if i < len(a) {
			x = a[i]
		}
		if i < len(b) {
			y = b[i]
		}
		if x != y {
			return x < y
		}
	}
	return false
}

// updateKey 本机对应的更新包键名
func updateKey() string {
	if sp := scriptSelf(); sp != "" {
		return "multiarch" // 多架构自解压脚本：整包替换
	}
	if runtime.GOOS == "windows" {
		return "windows_amd64"
	}
	if runtime.GOARCH == "arm64" {
		return "linux_arm64"
	}
	return "linux_amd64"
}

// scriptSelf 由多架构自解压脚本导出的自身路径；直接运行单二进制时为空
func scriptSelf() string {
	p := strings.TrimSpace(os.Getenv("SADP_SELF"))
	if p == "" {
		return ""
	}
	if !filepath.IsAbs(p) {
		if abs, err := filepath.Abs(p); err == nil {
			p = abs
		}
	}
	return p
}

// checkUpdate 检查更新。auto=true 表示启动时自动检查（无更新/离线时完全静默）。
// 返回 true 表示用户选择并完成了更新（调用方应提示重启）。
func checkUpdate(auto bool) bool {
	if !probeOnline() {
		if !auto {
			fmt.Println("  [i] 当前无法连接外网，跳过版本检查。")
		}
		return false
	}
	li, err := fetchLatest()
	if err != nil {
		if !auto {
			fmt.Printf("  [!] 检查更新失败：%v\n", err)
		}
		return false
	}
	if !verLess(version, li.Version) {
		if !auto {
			fmt.Printf("  [i] 已是最新版本（v%s）。\n", version)
		}
		return false
	}

	fmt.Printf("\n  发现新版本：v%s → v%s", version, li.Version)
	if li.Updated != "" {
		fmt.Printf("（%s 发布）", li.Updated)
	}
	fmt.Println()
	if li.Notes != "" {
		for _, line := range strings.Split(strings.TrimSpace(li.Notes), "\n") {
			fmt.Printf("      %s\n", line)
		}
	}

	key := updateKey()
	f, ok := li.Files[key]
	if !ok || f.URL == "" {
		fmt.Printf("  [!] 该版本没有适用于本机的更新包（%s），请手动下载。\n", key)
		return false
	}

	ans := ""
	if stdinIsTTY() {
		ans = readLineA("  是否现在更新？[Y/n]（回车=更新）: ")
	}
	if strings.EqualFold(ans, "n") || strings.EqualFold(ans, "no") || ans == "否" {
		fmt.Println("  已跳过更新。")
		return false
	}

	if err := downloadAndReplace(f, li.Version); err != nil {
		fmt.Printf("  [!] 更新失败：%v\n", err)
		fmt.Println("      可手动下载：https://f.xbta.cc/dl/sadp/")
		return false
	}
	return true
}

// readLineA 读一行（共用全局 stdinReader，避免与菜单争抢缓冲）
func readLineA(prompt string) string {
	fmt.Print(prompt)
	line, _ := stdinReader.ReadString('\n')
	return strings.TrimSpace(line)
}

// downloadAndReplace 下载 → 校验 → 替换自身
func downloadAndReplace(f updateFile, newVer string) error {
	// 多架构脚本更新到脚本自身路径，否则更新当前可执行文件
	target := scriptSelf()
	if target == "" {
		exe, err := os.Executable()
		if err != nil {
			return fmt.Errorf("定位自身可执行文件失败: %w", err)
		}
		if p, err := filepath.EvalSymlinks(exe); err == nil {
			exe = p
		}
		target = exe
	}

	fmt.Printf("  正在下载 v%s … ", newVer)
	newPath := target + ".new"
	if err := downloadFile(f.URL, newPath); err != nil {
		return err
	}
	defer func() {
		// 成功替换后（rename 已移走）这里删不到东西，失败时清掉半成品
		_ = os.Remove(newPath)
	}()

	if f.SHA256 != "" {
		got, err := fileSHA256(newPath)
		if err != nil {
			return err
		}
		if !strings.EqualFold(got, f.SHA256) {
			return fmt.Errorf("校验失败（期望 %s…，实际 %s…）", f.SHA256[:8], got[:8])
		}
	}
	if f.Size > 0 {
		if st, err := os.Stat(newPath); err == nil && st.Size() != f.Size {
			return fmt.Errorf("文件大小不符（期望 %d，实际 %d）", f.Size, st.Size())
		}
	}
	_ = os.Chmod(newPath, 0755)
	fmt.Println("完成")

	if err := replaceSelf(target, newPath); err != nil {
		return err
	}
	fmt.Printf("  [+] 已更新到 v%s：%s\n", newVer, target)
	if runtime.GOOS == "windows" {
		fmt.Println("      程序即将退出并自动重启，请稍候…")
	} else {
		fmt.Println("      重新运行即可使用新版本。")
	}
	return nil
}

func downloadFile(url, dst string) error {
	client := &http.Client{Timeout: 10 * time.Minute}
	req, err := http.NewRequest("GET", url, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", "sadp_scan/"+version)
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return fmt.Errorf("下载失败 HTTP %d", resp.StatusCode)
	}
	out, err := os.Create(dst)
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, resp.Body); err != nil {
		out.Close()
		return err
	}
	return out.Close()
}

func fileSHA256(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// replaceSelf Linux 用原子 rename；Windows 交给批处理在进程退出后替换
func replaceSelf(target, newPath string) error {
	if runtime.GOOS != "windows" {
		return os.Rename(newPath, target)
	}
	// Windows：正在运行的 exe 无法覆盖，用批处理等本进程退出后再 move 并重启
	bat := "@echo off\r\n" +
		"ping 127.0.0.1 -n 3 >nul\r\n" +
		"move /y \"" + newPath + "\" \"" + target + "\" >nul\r\n" +
		"start \"\" \"" + target + "\"\r\n"
	batPath := filepath.Join(os.TempDir(), "sadp_update.bat")
	if err := os.WriteFile(batPath, []byte(bat), 0644); err != nil {
		return err
	}
	cmd := exec.Command("cmd", "/c", "start", "/min", batPath)
	if err := cmd.Start(); err != nil {
		return err
	}
	return nil
}
