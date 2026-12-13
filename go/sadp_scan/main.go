// sadp_scan —— 海康设备序列号探测（SADP 协议，无需设备密码）
//
// v2.2.0
//
//   - 解析全部有用字段：通道数、服务端口、网关/掩码、IPv6、DSP 版本、
//     开机时间、OEM、平台类型、萤石绑定、设备锁、加密状态
//
//   - 按序列号聚合：双网口/多 IP 的同一台设备合并为一行（endpoints 保留全部）
//
//   - 新增 -detail：表格后输出每台设备完整信息
//
//   - MAC/版本/端口等兼容 DeviceXxx 与裸 Xxx 两种标签命名
//
//     编译：CGO_ENABLED=0 GOOS=linux GOARCH=amd64 GOAMD64=v1 \
//     go build -trimpath -ldflags "-s -w"
package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/csv"
	"encoding/json"
	"encoding/xml"
	"flag"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"syscall"
	"time"
)

const (
	version   = "2.2.0"
	mcastAddr = "239.255.255.250"
	sadpPort  = 37020
	maxCell   = 46
)

// cstTZ 固定北京时间：不依赖系统 TZ（Linux 容器默认 UTC 会让时间戳差 8 小时）
var cstTZ = time.FixedZone("CST", 8*3600)

func nowCST() time.Time { return time.Now().In(cstTZ) }

var (
	reMAC     = regexp.MustCompile(`^(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$`)
	reMACAny  = regexp.MustCompile(`(?i)(?:[0-9a-f]{2}[-:]){5}[0-9a-f]{2}`)
	reVersion = regexp.MustCompile(`(?i)V\d+\.\d+(?:\.\d+)?(?:\s*build\s*\d+)?`)
	reTail    = regexp.MustCompile(`([0-9][0-9A-Z]{15,})$`)
	reNum     = regexp.MustCompile(`^[0-9]+$`)
)

// ============ 网卡发现 ============

type nicInfo struct {
	Name    string
	IPv4    string
	CIDR    string
	RawCIDR string
	rawNet  *net.IPNet
	Speed   string
	Kind    string
	Oper    string
	Mac     string
	Hosts   int
}

func containsStr(ss []string, s string) bool {
	for _, v := range ss {
		if v == s {
			return true
		}
	}
	return false
}

func countHosts(n *net.IPNet) int {
	ones, bits := n.Mask.Size()
	if bits != 32 || ones >= 31 {
		return 0
	}
	return (1 << (32 - ones)) - 2
}

func detectNICs(filter []string) []nicInfo {
	ifaces, err := net.Interfaces()
	if err != nil {
		return nil
	}
	var out []nicInfo
	for _, itf := range ifaces {
		if itf.Flags&net.FlagUp == 0 || itf.Flags&net.FlagLoopback != 0 {
			continue
		}
		if len(filter) > 0 && !containsStr(filter, itf.Name) {
			continue
		}
		oper := readSysFile(itf.Name, "operstate")
		if oper == "down" {
			continue
		}
		addrs, err := itf.Addrs()
		if err != nil {
			continue
		}
		for _, a := range addrs {
			ipn, ok := a.(*net.IPNet)
			if !ok {
				continue
			}
			ip4 := ipn.IP.To4()
			if ip4 == nil || ip4.IsLoopback() {
				continue
			}
			raw := &net.IPNet{IP: ip4.Mask(ipn.Mask), Mask: ipn.Mask}
			show := raw
			if ones, bits := ipn.Mask.Size(); bits == 32 && ones < 24 {
				m := net.CIDRMask(24, 32)
				show = &net.IPNet{IP: ip4.Mask(m), Mask: m}
			}
			speed, kind, operTxt := nicAttrs(itf, oper)
			if operTxt == "down" {
				continue // 网卡已断开（Windows 上靠 GetIfEntry 判断）
			}
			out = append(out, nicInfo{
				Name: itf.Name, IPv4: ip4.String(),
				CIDR: show.String(), RawCIDR: raw.String(), rawNet: raw,
				Speed: speed, Kind: kind,
				Oper:  firstNonEmpty(operTxt, oper, "unknown"),
				Mac:   itf.HardwareAddr.String(),
				Hosts: countHosts(show),
			})
		}
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

func hostsOf(n *net.IPNet) []net.IP {
	base := n.IP.Mask(n.Mask).To4()
	if base == nil {
		return nil
	}
	ip := make(net.IP, 4)
	copy(ip, base)
	var out []net.IP
	for n.Contains(ip) {
		out = append(out, append(net.IP(nil), ip...))
		inc(ip)
	}
	if len(out) > 2 {
		out = out[1 : len(out)-1]
	}
	return out
}

func broadcastAddr(n *net.IPNet) net.IP {
	ip := n.IP.To4()
	if ip == nil {
		return nil
	}
	b := make(net.IP, 4)
	for i := 0; i < 4; i++ {
		b[i] = ip[i] | ^n.Mask[i]
	}
	return b
}

func targetsFromNICs(nics []nicInfo, unicast bool) []*net.UDPAddr {
	var out []*net.UDPAddr
	seen := map[string]bool{}
	add := func(ip net.IP) {
		if ip == nil {
			return
		}
		k := ip.String()
		if seen[k] {
			return
		}
		seen[k] = true
		out = append(out, &net.UDPAddr{IP: ip, Port: sadpPort})
	}
	for _, n := range nics {
		_, showNet, err := net.ParseCIDR(n.CIDR)
		if err != nil {
			continue
		}
		if unicast {
			for _, h := range hostsOf(showNet) {
				add(h)
			}
		}
		add(broadcastAddr(showNet))
	}
	return out
}

func matchNIC(from string, nics []nicInfo) string {
	ip := net.ParseIP(from)
	if ip == nil {
		return ""
	}
	ip4 := ip.To4()
	for _, n := range nics {
		if n.rawNet != nil && n.rawNet.Contains(ip4) {
			return n.Name
		}
	}
	return ""
}

// ============ 设备模型 ============

type multiFlag []string

func (m *multiFlag) String() string { return strings.Join(*m, ",") }
func (m *multiFlag) Set(v string) error {
	// 支持 -ip "10.0.0.1,10.0.0.2" / -ip "a;b" 一次给多个
	for _, part := range strings.FieldsFunc(v, func(r rune) bool {
		return r == ',' || r == '，' || r == ';' || r == '；'
	}) {
		if part = strings.TrimSpace(part); part != "" {
			*m = append(*m, part)
		}
	}
	return nil
}

// absorbRest 把没加 -ip 的裸参数当作扫描目标
// （`sadp_scan -ip a b c` 里 b c 会被 flag 当成位置参数，这里收回来并提示）
func absorbRest(c *cli, fs *flag.FlagSet) {
	rest := fs.Args()
	if len(rest) == 0 {
		return
	}
	c.o.ips = append(c.o.ips, rest...)
	fmt.Fprintf(os.Stderr, "[*] 以下参数未加 -ip，已按扫描目标处理：%s\n", strings.Join(rest, " "))
	fmt.Fprintln(os.Stderr, "    提示：flag 只解析第一个非选项参数之前的开关，-timeout 等开关请写在目标前面。")
}

// endpoint 一台设备的一个网络端点（多网口设备会有多个）
type endpoint struct {
	From  string `json:"from"`
	IP    string `json:"ip"`
	MAC   string `json:"mac"`
	Iface string `json:"iface,omitempty"`
	Mask  string `json:"mask,omitempty"`
	GW    string `json:"gateway,omitempty"`
}

type device struct {
	Index     int        `json:"index"`
	Model     string     `json:"model"`
	TypeCode  string     `json:"device_type,omitempty"`
	SN        string     `json:"sn"`
	Firmware  string     `json:"firmware"`
	DSPVer    string     `json:"dsp_version,omitempty"`
	ChDigital string     `json:"channels_digital,omitempty"`
	ChAnalog  string     `json:"channels_analog,omitempty"`
	HttpPort  string     `json:"http_port,omitempty"`
	CmdPort   string     `json:"command_port,omitempty"`
	TLSPort   string     `json:"sdk_tls_port,omitempty"`
	IPv6      string     `json:"ipv6,omitempty"`
	BootTime  string     `json:"boot_time,omitempty"`
	OEM       string     `json:"oem,omitempty"`
	Platform  string     `json:"platform,omitempty"`
	EZVIZ     string     `json:"ezviz_status,omitempty"`
	Activated string     `json:"activated"`
	Lock      string     `json:"device_lock,omitempty"`
	Encrypt   string     `json:"encrypt,omitempty"`
	Endpoints []endpoint `json:"endpoints"`
	Format    string     `json:"format"`
	Raw       string     `json:"raw,omitempty"`

	devDescSN string
}

func (d *device) primary() endpoint {
	if len(d.Endpoints) > 0 {
		return d.Endpoints[0]
	}
	return endpoint{}
}

func (d *device) ipStr() string  { return d.primary().IP }
func (d *device) macStr() string { return d.primary().MAC }
func (d *device) ifaceStr() string {
	var ss []string
	for _, e := range d.Endpoints {
		if e.Iface != "" {
			ss = append(ss, e.Iface)
		}
	}
	return strings.Join(ss, ",")
}

func (d *device) allIPs() []string {
	var ss []string
	for _, e := range d.Endpoints {
		if e.IP != "" {
			ss = append(ss, e.IP)
		}
	}
	return ss
}

func (d *device) allMACs() []string {
	var ss []string
	for _, e := range d.Endpoints {
		if e.MAC != "" {
			ss = append(ss, e.MAC)
		}
	}
	return ss
}

func (d *device) allMasks() []string {
	var ss []string
	for _, e := range d.Endpoints {
		if e.Mask != "" {
			ss = append(ss, e.Mask)
		}
	}
	return ss
}

func (d *device) allGWs() []string {
	var ss []string
	for _, e := range d.Endpoints {
		if e.GW != "" {
			ss = append(ss, e.GW)
		}
	}
	return ss
}

func (d *device) channels() string {
	if d.ChDigital == "" && d.ChAnalog == "" {
		return ""
	}
	return fmt.Sprintf("%s/%s", orDash(d.ChDigital), orDash(d.ChAnalog))
}

// ============ SADP 协议 ============

type rawPacket struct {
	From string
	Data []byte
}

func uuidLike() string {
	b := make([]byte, 16)
	rand.Read(b)
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return strings.ToUpper(fmt.Sprintf("%x-%x-%x-%x-%x",
		b[0:4], b[4:6], b[6:8], b[8:10], b[10:16]))
}

func buildProbe() []byte {
	return []byte("<?xml version=\"1.0\" encoding=\"utf-8\"?>\r\n" +
		"<Probe>\r\n<Uuid>" + uuidLike() + "</Uuid>\r\n" +
		"<Types>inquiry</Types>\r\n</Probe>\r\n")
}

func isIPv4(s string) bool {
	ip := net.ParseIP(s)
	return ip != nil && ip.To4() != nil
}

func normMAC(s string) string {
	return strings.ToLower(strings.ReplaceAll(strings.TrimSpace(s), ":", "-"))
}

func parseResponse(raw []byte) (d *device) {
	// 畸形回包（截断 XML / 超长乱码 / 异常编码）不能让整次扫描崩掉：
	// 任何 panic 都退化为"这个包解析不出来"，继续收其他设备的回包。
	defer func() {
		if r := recover(); r != nil {
			d = nil
		}
	}()
	txt := strings.TrimSpace(string(raw))
	if txt == "" || !strings.Contains(txt, "inquiry") || strings.Contains(txt, "<Probe>") {
		return nil
	}
	d = &device{Raw: txt, Format: "xml"}

	var desc, model, dtype string
	var ip, mac, mask, gw string
	sawTag := false

	setMAC := func(v string) {
		if mac == "" && reMAC.MatchString(v) {
			mac = normMAC(v)
		}
	}
	setVer := func(v string) {
		if d.Firmware == "" {
			if m := reVersion.FindString(v); m != "" {
				d.Firmware = strings.TrimSpace(m)
			}
		}
	}
	setSN := func(v string) {
		if d.SN == "" && len(v) >= 8 {
			d.SN = v
		}
	}
	setIP := func(v string) {
		if ip == "" && isIPv4(v) {
			ip = v
		}
	}

	dec := xml.NewDecoder(strings.NewReader(txt))
	var stack []string
	var buf strings.Builder
	for {
		tok, err := dec.Token()
		if err != nil {
			break
		}
		switch t := tok.(type) {
		case xml.StartElement:
			stack = append(stack, strings.ToLower(t.Name.Local))
			buf.Reset()
		case xml.CharData:
			buf.Write(t)
		case xml.EndElement:
			val := strings.TrimSpace(buf.String())
			buf.Reset()
			name := ""
			if len(stack) > 0 {
				name = stack[len(stack)-1]
				stack = stack[:len(stack)-1]
			}
			if name == "" || val == "" || len(stack) == 0 {
				continue
			}
			sawTag = true
			switch name {
			// —— 身份 ——
			case "devicesn":
				setSN(val)
			case "devicemac", "mac":
				setMAC(val)
			case "devicedescription", "description":
				if desc == "" {
					desc = val
				}
			case "devicemodel", "model":
				if model == "" {
					model = val
				}
			case "devicetype":
				if dtype == "" {
					dtype = val
				}
			case "specificdevicetype":
				d.Platform = val
			case "oeminfo":
				d.OEM = val
			// —— 版本 ——
			case "devicesoftwareversion", "softwareversion", "devicefirmwareversion", "firmwareversion":
				setVer(val)
			case "dspversion":
				if d.DSPVer == "" {
					d.DSPVer = val
				}
			// —— 网络 ——
			case "deviceipv4address", "ipv4address":
				setIP(val)
			case "deviceipv4subnetmask", "ipv4subnetmask":
				if mask == "" && isIPv4(val) {
					mask = val
				}
			case "deviceipv4gateway", "ipv4gateway":
				if gw == "" && isIPv4(val) {
					gw = val
				}
			case "deviceipv6address", "ipv6address":
				if d.IPv6 == "" {
					d.IPv6 = val
				}
			case "httpport":
				if d.HttpPort == "" {
					d.HttpPort = val
				}
			case "commandport":
				if d.CmdPort == "" {
					d.CmdPort = val
				}
			case "sdkovertylport":
				if d.TLSPort == "" {
					d.TLSPort = val
				}
			// —— 通道 ——
			case "digitalchannelnum":
				if d.ChDigital == "" {
					d.ChDigital = val
				}
			case "analogchannelnum":
				if d.ChAnalog == "" {
					d.ChAnalog = val
				}
			// —— 其他 ——
			case "activated":
				d.Activated = val
			case "boottime":
				if d.BootTime == "" {
					d.BootTime = val
				}
			case "devicelock":
				d.Lock = val
			case "encrypt":
				d.Encrypt = val
			case "ezvizbindstatus":
				d.EZVIZ = val
			default:
				// 模糊匹配：兼容各固件的标签命名差异
				if mac == "" && strings.Contains(name, "mac") {
					setMAC(val)
				}
				if d.SN == "" && (strings.Contains(name, "serial") || strings.HasSuffix(name, "sn")) {
					setSN(val)
				}
				if d.Firmware == "" && strings.Contains(name, "version") && !strings.Contains(name, "dsp") {
					setVer(val)
				}
				if ip == "" && (strings.Contains(name, "ipv4") || strings.Contains(name, "ipaddress")) {
					setIP(val)
				}
				if d.TLSPort == "" && strings.Contains(name, "tls") && reNum.MatchString(val) {
					d.TLSPort = val
				}
				if desc == "" && (strings.Contains(name, "desc") || strings.Contains(name, "model")) {
					desc = val
				}
			}
		}
	}

	if !sawTag {
		d.Format = "tokens"
		parseTokens(d, txt)
		if ip == "" && len(d.Endpoints) > 0 {
			ip = d.Endpoints[0].IP
		}
		if mac == "" && len(d.Endpoints) > 0 {
			mac = d.Endpoints[0].MAC
		}
	} else {
		d.TypeCode = dtype
		d.Model = firstNonEmpty(model, desc)
		if d.Model == "" && dtype != "" && !reNum.MatchString(dtype) {
			d.Model = dtype
		}
	}

	// 正则兜底
	if mac == "" {
		if m := reMACAny.FindString(txt); m != "" {
			mac = normMAC(m)
		}
	}
	if d.Firmware == "" {
		if m := reVersion.FindString(txt); m != "" {
			d.Firmware = strings.TrimSpace(m)
		}
	}

	d.Endpoints = []endpoint{{IP: ip, MAC: mac, Mask: mask, GW: gw}}
	return d
}

// parseTokens 老固件裸文本
func parseTokens(d *device, txt string) {
	body := stripTags(txt)
	toks := strings.Fields(body)
	var ip, mac string
	for i, tk := range toks {
		if !reMAC.MatchString(tk) {
			continue
		}
		mac = normMAC(tk)
		if i >= 3 {
			d.devDescSN = toks[i-3]
			model := ""
			if i >= 4 {
				model = toks[i-4]
			}
			if model != "" && !reNum.MatchString(model) &&
				strings.HasPrefix(d.devDescSN, model) &&
				len(d.devDescSN)-len(model) >= 12 {
				d.SN = d.devDescSN[len(model):]
				d.Model = model
			} else if m := reTail.FindStringSubmatch(d.devDescSN); m != nil {
				d.SN = m[1]
				if model != "" && !reNum.MatchString(model) {
					d.Model = model
				}
			}
		}
		for _, t2 := range toks[i+1:] {
			if isIPv4(t2) {
				ip = t2
				break
			}
		}
		break
	}
	d.Endpoints = []endpoint{{IP: ip, MAC: mac}}
	if d.Firmware == "" {
		if m := reVersion.FindString(txt); m != "" {
			d.Firmware = strings.TrimSpace(m)
		}
	}
}

func stripTags(s string) string {
	var b strings.Builder
	in := false
	for _, r := range s {
		switch {
		case r == '<':
			in = true
		case r == '>':
			in = false
		case !in:
			b.WriteRune(r)
		}
	}
	return b.String()
}

func firstNonEmpty(vs ...string) string {
	for _, v := range vs {
		if v != "" {
			return v
		}
	}
	return ""
}

// ---------- 二层以太网广播（复刻 SADP 跨网段能力） ----------

// buildEthIPUDP 手工构造 Ethernet + IPv4 + UDP 帧（目的 MAC 全 F、IP 255.255.255.255）

// sendL2 在每个网卡上发送二层以太网广播帧（需要 root / CAP_NET_RAW）

func buildTargetsFromIPs(ips []string) []*net.UDPAddr {
	var out []*net.UDPAddr
	for _, spec := range ips {
		if strings.Contains(spec, "/") {
			ip, ipnet, err := net.ParseCIDR(spec)
			if err != nil {
				fmt.Fprintf(os.Stderr, "[!] 网段解析失败: %s\n", spec)
				continue
			}
			for cur := ip.Mask(ipnet.Mask); ipnet.Contains(cur); inc(cur) {
				out = append(out, &net.UDPAddr{IP: append(net.IP(nil), cur...), Port: sadpPort})
			}
			continue
		}
		ip := net.ParseIP(spec)
		if ip == nil {
			fmt.Fprintf(os.Stderr, "[!] IP 格式错误: %s\n", spec)
			continue
		}
		out = append(out, &net.UDPAddr{IP: ip, Port: sadpPort})
	}
	return out
}

func inc(ip net.IP) {
	for j := len(ip) - 1; j >= 0; j-- {
		ip[j]++
		if ip[j] > 0 {
			break
		}
	}
}

// scanStat 收包统计：真正来自设备的响应 / 本机探测包回环 / 其他杂包
type scanStat struct {
	Resp  int // 成功解析出设备的响应
	Self  int // 本机自己发出的探测包被自己收到（组播/广播回环）
	Bad   int // 含 ProbeMatch 但解析不出设备（畸形/非海康设备）
	Other int // 收到但不含 ProbeMatch 的包
}

func scan(targets []*net.UDPAddr, nics []nicInfo, timeout float64, rawMode bool, l2 bool) ([]*device, []rawPacket, scanStat) {
	probe := buildProbe()

	lc := net.ListenConfig{Control: func(network, address string, c syscall.RawConn) error {
		c.Control(func(fd uintptr) { setSockOpts(fd) })
		return nil
	}}
	pc, err := lc.ListenPacket(context.Background(), "udp4", fmt.Sprintf(":%d", sadpPort))
	if err != nil {
		fmt.Fprintf(os.Stderr, "[!] 绑定 UDP %d 失败: %v\n", sadpPort, err)
		fmt.Fprintf(os.Stderr, "    常见原因：SADP 桌面工具正在运行占用了端口。\n")
		return nil, nil, scanStat{}
	}
	defer pc.Close()

	uc, _ := pc.(*net.UDPConn)
	if uc != nil {
		if rc, err := uc.SyscallConn(); err == nil {
			rc.Control(func(fd uintptr) { joinGroups(fd) })
		}
	}

	mcastDst := &net.UDPAddr{IP: net.ParseIP(mcastAddr), Port: sadpPort}
	bcastDst := &net.UDPAddr{IP: net.IPv4bcast, Port: sadpPort}
	fmt.Fprintf(os.Stderr, "[*] 广播/组播目标 %d 个，超时 %.0fs，发送探测...\n", len(targets), timeout)
	l2Warned := false
	for round := 0; round < 3; round++ {
		for _, t := range targets {
			pc.WriteTo(probe, t)
		}
		if uc != nil {
			// limited broadcast 255.255.255.255（最可能跨 IP 网段）
			uc.WriteTo(probe, bcastDst)
			if len(nics) > 0 {
				for _, n := range nics {
					sendMcastVia(uc, net.ParseIP(n.IPv4), probe, mcastDst)
				}
			} else {
				uc.WriteTo(probe, mcastDst)
			}
		}
		// 二层以太网广播（可跨同 VLAN 的不同 IP 网段，需要 root）
		// 只在第 1 轮发：广播帧在局域网内几乎不丢，无需重发，尽量减少广播量
		if l2 && len(nics) > 0 && round == 0 {
			n, err := sendL2(nics, probe)
			if !l2Warned && n == 0 && err != nil {
				fmt.Fprintf(os.Stderr, "[!] 二层广播发送失败（需要 root 或 CAP_NET_RAW）: %v\n", err)
				l2Warned = true
			}
		}
		time.Sleep(300 * time.Millisecond)
	}

	deadline := time.Now().Add(time.Duration(timeout * float64(time.Second)))
	seen := map[string]*device{}
	rawSeen := map[string][]byte{}
	var rawOrder []string
	buf := make([]byte, 65535)
	var st scanStat
	// 只在真终端里刷进度，避免污染重定向/管道输出
	progress := isTTY(os.Stdout.Fd())
	var lastDraw time.Time
	for {
		remain := time.Until(deadline)
		if remain <= 0 {
			break
		}
		step := remain
		if step > 500*time.Millisecond {
			step = 500 * time.Millisecond
		}
		pc.SetReadDeadline(time.Now().Add(step))
		nr, addr, err := pc.ReadFrom(buf)
		if err != nil {
			if ne, ok := err.(net.Error); ok && ne.Timeout() && time.Now().Before(deadline) {
				if progress && time.Since(lastDraw) > 900*time.Millisecond {
					lastDraw = time.Now()
					left := int(time.Until(deadline).Seconds() + 0.99)
					fmt.Fprintf(os.Stderr, "\r[*] 监听中… 剩余 %ds，已收设备响应 %d 个   ", left, st.Resp)
				}
				continue
			}
			break
		}
		from := ""
		if ua, ok := addr.(*net.UDPAddr); ok {
			from = ua.IP.String()
		}
		pkt := buf[:nr]
		isMatch := bytes.Contains(pkt, []byte("ProbeMatch"))
		// 自己发出的 <Probe> 被自己收到（组播/广播回环）——不是设备响应
		if !isMatch && bytes.Contains(pkt, []byte("<Probe>")) {
			st.Self++
			continue
		}
		if rawMode {
			if isMatch {
				st.Resp++
			} else {
				st.Other++
			}
			if _, dup := rawSeen[from]; !dup {
				cp := make([]byte, nr)
				copy(cp, pkt)
				rawSeen[from] = cp
				rawOrder = append(rawOrder, from)
			}
			continue
		}
		d := parseResponse(pkt)
		if d == nil {
			if isMatch {
				st.Bad++ // 回了 ProbeMatch 但解析不出设备
			} else {
				st.Other++
			}
			continue
		}
		st.Resp++
		if len(d.Endpoints) > 0 {
			d.Endpoints[0].From = from
			if d.Endpoints[0].IP == "" {
				d.Endpoints[0].IP = from
			}
		}
		seen[from] = d // 同一来源只保留一份
	}

	if progress {
		fmt.Fprint(os.Stderr, "\r"+strings.Repeat(" ", 64)+"\r")
	}
	var parts []string
	parts = append(parts, fmt.Sprintf("设备响应 %d 个", st.Resp))
	if st.Self > 0 {
		parts = append(parts, fmt.Sprintf("本机探测包回环 %d 个（已忽略）", st.Self))
	}
	if st.Bad > 0 {
		parts = append(parts, fmt.Sprintf("无法解析 %d 个（非海康设备或畸形包，可用 -raw 查看）", st.Bad))
	}
	if st.Other > 0 {
		parts = append(parts, fmt.Sprintf("其他 %d 个", st.Other))
	}
	fmt.Fprintf(os.Stderr, "[*] 收包：%s\n", strings.Join(parts, "，"))

	if rawMode {
		out := make([]rawPacket, 0, len(rawOrder))
		for _, from := range rawOrder {
			out = append(out, rawPacket{From: from, Data: rawSeen[from]})
		}
		return nil, out, st
	}

	out := make([]*device, 0, len(seen))
	for _, d := range seen {
		out = append(out, d)
	}
	return out, nil, st
}

// mergeBySN 按序列号聚合多端点（双网口设备），保持首次出现的顺序
func mergeBySN(devs []*device) []*device {
	m := map[string]*device{}
	var order []string
	for _, d := range devs {
		key := firstNonEmpty(d.SN, d.macStr(), d.ipStr())
		if key == "" {
			continue
		}
		if exist, ok := m[key]; ok {
			exist.Endpoints = append(exist.Endpoints, d.Endpoints...)
			// 补空字段
			if exist.Model == "" {
				exist.Model = d.Model
			}
			if exist.Firmware == "" {
				exist.Firmware = d.Firmware
			}
			if exist.TypeCode == "" {
				exist.TypeCode = d.TypeCode
			}
			if exist.HttpPort == "" {
				exist.HttpPort = d.HttpPort
			}
			if exist.CmdPort == "" {
				exist.CmdPort = d.CmdPort
			}
			if exist.TLSPort == "" {
				exist.TLSPort = d.TLSPort
			}
			if exist.ChDigital == "" {
				exist.ChDigital = d.ChDigital
			}
			if exist.ChAnalog == "" {
				exist.ChAnalog = d.ChAnalog
			}
			if exist.BootTime == "" {
				exist.BootTime = d.BootTime
			}
			if exist.DSPVer == "" {
				exist.DSPVer = d.DSPVer
			}
			if exist.OEM == "" {
				exist.OEM = d.OEM
			}
			if exist.Platform == "" {
				exist.Platform = d.Platform
			}
			if exist.EZVIZ == "" {
				exist.EZVIZ = d.EZVIZ
			}
			if exist.Activated == "" {
				exist.Activated = d.Activated
			}
			continue
		}
		// 去重端点（同 IP 只留一次）
		cp := *d
		var eps []endpoint
		seenIP := map[string]bool{}
		for _, e := range d.Endpoints {
			k := e.IP + "|" + e.MAC
			if seenIP[k] {
				continue
			}
			seenIP[k] = true
			eps = append(eps, e)
		}
		cp.Endpoints = eps
		m[key] = &cp
		order = append(order, key)
	}

	out := make([]*device, 0, len(order))
	for _, k := range order {
		sortEndpoints(m[k])
		out = append(out, m[k])
	}
	return out
}

// sortEndpoints 按 IP 数值排序，主端点即最小 IP
func sortEndpoints(d *device) {
	sort.SliceStable(d.Endpoints, func(i, j int) bool {
		a, b := net.ParseIP(d.Endpoints[i].IP), net.ParseIP(d.Endpoints[j].IP)
		if a != nil && b != nil {
			if c := bytes.Compare(a.To16(), b.To16()); c != 0 {
				return c < 0
			}
		}
		return d.Endpoints[i].IP < d.Endpoints[j].IP
	})
}

// ============ 排序 / 格式化 ============

func sortDevices(ds []*device) {
	sort.SliceStable(ds, func(i, j int) bool {
		a, b := net.ParseIP(ds[i].ipStr()), net.ParseIP(ds[j].ipStr())
		switch {
		case a != nil && b != nil:
			if c := bytes.Compare(a.To16(), b.To16()); c != 0 {
				return c < 0
			}
		case a != nil:
			return true
		case b != nil:
			return false
		}
		return ds[i].SN < ds[j].SN
	})
}

func sortRawPackets(ps []rawPacket) {
	sort.SliceStable(ps, func(i, j int) bool {
		a, b := net.ParseIP(ps[i].From), net.ParseIP(ps[j].From)
		if a != nil && b != nil {
			return bytes.Compare(a.To16(), b.To16()) < 0
		}
		return ps[i].From < ps[j].From
	})
}

func stateText(s string) string {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "true":
		return "已激活"
	case "false":
		return "未激活"
	case "":
		return "-"
	}
	return s
}

func orDash(s string) string {
	if s == "" {
		return "-"
	}
	return s
}

func joinOrDash(ss []string) string {
	if len(ss) == 0 {
		return "-"
	}
	return strings.Join(ss, ", ")
}

// ============ 表格 ============

func runeWidth(s string) int {
	w := 0
	for _, r := range s {
		if r < 0x80 {
			w++
		} else {
			w += 2
		}
	}
	return w
}

func truncPad(s string, width int) string {
	if runeWidth(s) > width {
		var b strings.Builder
		w := 0
		for _, r := range s {
			rw := 1
			if r >= 0x80 {
				rw = 2
			}
			if w+rw > width-1 {
				break
			}
			b.WriteRune(r)
			w += rw
		}
		s = b.String() + "…"
	}
	pad := width - runeWidth(s)
	if pad < 0 {
		pad = 0
	}
	return s + strings.Repeat(" ", pad)
}

type boxStyle struct {
	tl, tm, tr, ml, mm, mr, bl, bm, br, h, v string
}

var boxUnicode = boxStyle{"┌", "┬", "┐", "├", "┼", "┤", "└", "┴", "┘", "─", "│"}
var boxPlain = boxStyle{"+", "+", "+", "+", "+", "+", "+", "+", "+", "-", "|"}

func border(b *strings.Builder, widths []int, l, m, r, h string) {
	b.WriteString(l)
	for i, w := range widths {
		b.WriteString(strings.Repeat(h, w+2))
		if i < len(widths)-1 {
			b.WriteString(m)
		} else {
			b.WriteString(r)
		}
	}
	b.WriteString("\n")
}

func renderRow(b *strings.Builder, cells []string, style boxStyle) {
	b.WriteString(style.v)
	for _, c := range cells {
		b.WriteString(" " + c + " " + style.v)
	}
	b.WriteString("\n")
}

// gridColWidths 计算每列显示宽度（中文按 2 计，单元格超 maxCell 截断）
func gridColWidths(headers []string, rows [][]string) []int {
	widths := make([]int, len(headers))
	for i, h := range headers {
		widths[i] = runeWidth(h)
	}
	for _, r := range rows {
		for i, c := range r {
			if i < len(widths) {
				if w := runeWidth(c); w > widths[i] {
					widths[i] = w
				}
			}
		}
	}
	for i := range widths {
		if widths[i] > maxCell {
			widths[i] = maxCell
		}
	}
	return widths
}

// gridTotalWidth 渲染后整行的显示宽度（含边框与单元格两侧空格）
func gridTotalWidth(headers []string, rows [][]string) int {
	total := 1
	for _, w := range gridColWidths(headers, rows) {
		total += w + 3
	}
	return total
}

func renderGrid(headers []string, rows [][]string, style boxStyle, footer string) string {
	widths := gridColWidths(headers, rows)
	head := make([]string, len(headers))
	for i, h := range headers {
		head[i] = truncPad(h, widths[i])
	}
	for i := range rows {
		for j := range rows[i] {
			rows[i][j] = truncPad(rows[i][j], widths[j])
		}
	}
	var b strings.Builder
	border(&b, widths, style.tl, style.tm, style.tr, style.h)
	renderRow(&b, head, style)
	border(&b, widths, style.ml, style.mm, style.mr, style.h)
	for _, r := range rows {
		renderRow(&b, r, style)
	}
	border(&b, widths, style.bl, style.bm, style.br, style.h)
	if footer != "" {
		b.WriteString(footer + "\n")
	}
	return b.String()
}

func renderNICTable(nics []nicInfo, style boxStyle) string {
	headers := []string{"#", "网卡", "IPv4", "扫描网段", "链路速率", "类型", "状态", "地址数"}
	rows := make([][]string, 0, len(nics))
	for i, n := range nics {
		cidr := n.CIDR
		if n.CIDR != n.RawCIDR {
			cidr += " *"
		}
		rows = append(rows, []string{
			fmt.Sprintf("%d", i+1), n.Name, n.IPv4, cidr,
			n.Speed, n.Kind, n.Oper, fmt.Sprintf("%d", n.Hosts),
		})
	}
	return renderGrid(headers, rows, style, "")
}

type devCol struct {
	head string
	get  func(d *device) string
	drop int // 丢弃优先级：0=核心永不丢，数字越大越先丢
}

func deviceCols() []devCol {
	return []devCol{
		{"#", func(d *device) string { return fmt.Sprintf("%d", d.Index) }, 0},
		{"网卡", func(d *device) string { return orDash(d.ifaceStr()) }, 4},
		{"IP", func(d *device) string { return joinOrDash(d.allIPs()) }, 0},
		{"序列号", func(d *device) string { return orDash(d.SN) }, 0},
		{"固件版本", func(d *device) string { return orDash(d.Firmware) }, 1},
		{"激活", func(d *device) string { return stateText(d.Activated) }, 3},
		{"子网掩码", func(d *device) string { return uniqJoin(d.allMasks()) }, 6},
		{"网关", func(d *device) string { return uniqJoin(d.allGWs()) }, 5},
		{"设备类型", func(d *device) string { return orDash(d.TypeCode) }, 1},
	}
}

// uniqJoin 去重后拼接：双网口设备两张网卡的掩码/网关通常相同，重复显示没有意义
func uniqJoin(vs []string) string {
	seen := map[string]bool{}
	var out []string
	for _, v := range vs {
		v = strings.TrimSpace(v)
		if v == "" || v == "-" || seen[v] {
			continue
		}
		seen[v] = true
		out = append(out, v)
	}
	if len(out) == 0 {
		return "-"
	}
	return strings.Join(out, ", ")
}

func buildDevGrid(cols []devCol, ds []*device) ([]string, [][]string) {
	headers := make([]string, len(cols))
	for i, c := range cols {
		headers[i] = c.head
	}
	rows := make([][]string, 0, len(ds))
	for _, d := range ds {
		r := make([]string, len(cols))
		for i, c := range cols {
			r[i] = c.get(d)
		}
		rows = append(rows, r)
	}
	return headers, rows
}

func renderDeviceTable(ds []*device, elapsed float64, plain bool, respCount int) string {
	style := boxUnicode
	if plain {
		style = boxPlain
	}
	cols := deviceCols()
	headers, rows := buildDevGrid(cols, ds)
	var dropped []string
	// 终端太窄时按优先级丢列（先掩码、网关，再网卡、激活），核心列(#/IP/序列号)永不丢
	if tw := termWidth(); tw > 0 {
		for len(cols) > 3 && gridTotalWidth(headers, rows)+1 > tw {
			worst, worstIdx := 0, -1
			for i, c := range cols {
				if c.drop > worst {
					worst, worstIdx = c.drop, i
				}
			}
			if worstIdx < 0 {
				break
			}
			dropped = append(dropped, cols[worstIdx].head)
			cols = append(cols[:worstIdx:worstIdx], cols[worstIdx+1:]...)
			headers, rows = buildDevGrid(cols, ds)
		}
	}

	footer := fmt.Sprintf("共 %d 台设备", len(ds))
	if respCount > len(ds) {
		footer += fmt.Sprintf("（%d 个网口响应，已按序列号合并）", respCount)
	}
	footer += fmt.Sprintf(" | 用时 %.1fs | %s", elapsed, nowCST().Format("2006-01-02 15:04:05"))
	if len(dropped) > 0 {
		footer += fmt.Sprintf("\n注：终端宽度不足，已隐藏「%s」，导出 CSV 可看全部字段", strings.Join(dropped, "、"))
	}
	return renderGrid(headers, rows, style, footer)
}

// renderDetail 每台设备的完整信息
func renderDetail(ds []*device) string {
	var b strings.Builder
	b.WriteString("\n──── 设备详情 ────\n")
	for _, d := range ds {
		fmt.Fprintf(&b, "\n[%d] %s\n", d.Index, orDash(d.Model))
		kv := func(k, v string) {
			if v != "" {
				pad := 12 - runeWidth(k)
				if pad < 0 {
					pad = 0
				}
				fmt.Fprintf(&b, "    %s%s: %s\n", k, strings.Repeat(" ", pad), v)
			}
		}
		kv("序列号", d.SN)
		kv("设备类型", d.TypeCode)
		kv("固件版本", d.Firmware)
		kv("DSP版本", d.DSPVer)
		kv("通道数", fmt.Sprintf("数字 %s / 模拟 %s", orDash(d.ChDigital), orDash(d.ChAnalog)))
		kv("端口", fmt.Sprintf("HTTP %s / 服务 %s / TLS %s",
			orDash(d.HttpPort), orDash(d.CmdPort), orDash(d.TLSPort)))
		kv("激活状态", stateText(d.Activated))
		kv("开机时间", d.BootTime)
		kv("OEM", d.OEM)
		kv("平台类型", d.Platform)
		kv("萤石绑定", d.EZVIZ)
		kv("设备锁", d.DeviceLockText())
		kv("传输加密", d.EncryptText())
		kv("IPv6", d.IPv6)
		b.WriteString("    网络端点   :\n")
		for _, e := range d.Endpoints {
			part := fmt.Sprintf("%s", orDash(e.IP))
			if e.Mask != "" {
				part += "/" + e.Mask
			}
			if e.GW != "" {
				part += " 网关 " + e.GW
			}
			if e.Iface != "" {
				part += "  [" + e.Iface + "]"
			}
			if e.MAC != "" {
				part += "  MAC " + e.MAC
			}
			fmt.Fprintf(&b, "                  - %s\n", part)
		}
	}
	return b.String()
}

func (d *device) DeviceLockText() string {
	switch strings.ToLower(d.Lock) {
	case "true":
		return "已锁定"
	case "false":
		return "未锁定"
	}
	return d.Lock
}

func (d *device) EncryptText() string {
	switch strings.ToLower(d.Encrypt) {
	case "true":
		return "已开启"
	case "false":
		return "未开启"
	}
	return d.Encrypt
}

// ============ 原始报文 ============

func hexDump(data []byte, max int) string {
	if len(data) > max {
		data = data[:max]
	}
	var b strings.Builder
	for i := 0; i < len(data); i += 16 {
		end := i + 16
		if end > len(data) {
			end = len(data)
		}
		fmt.Fprintf(&b, "%04x  ", i)
		for j := i; j < end; j++ {
			fmt.Fprintf(&b, "%02x ", data[j])
		}
		for j := end; j < i+16; j++ {
			b.WriteString("   ")
		}
		b.WriteString(" |")
		for j := i; j < end; j++ {
			c := data[j]
			if c >= 32 && c < 127 {
				b.WriteByte(c)
			} else {
				b.WriteByte('.')
			}
		}
		b.WriteString("|\n")
	}
	return b.String()
}

func renderRaw(pkts []rawPacket) string {
	var b strings.Builder
	fmt.Fprintf(&b, "共收到 %d 个设备响应（按来源 IP 排序）\n\n", len(pkts))
	for i, p := range pkts {
		fmt.Fprintf(&b, "========== [%d] 来源 %s | 长度 %d 字节 ==========\n",
			i+1, p.From, len(p.Data))
		b.WriteString(string(p.Data))
		if len(p.Data) == 0 || p.Data[len(p.Data)-1] != '\n' {
			b.WriteString("\n")
		}
		b.WriteString("\n--- HEX（前 512 字节）---\n")
		b.WriteString(hexDump(p.Data, 512))
		b.WriteString("\n")
	}
	return b.String()
}

// ============ CSV / JSON ============

func renderJSON(ds []*device) []byte {
	b, _ := json.MarshalIndent(ds, "", "  ")
	return append(b, '\n')
}

func renderCSV(ds []*device) []byte {
	var buf bytes.Buffer
	buf.WriteString("\xEF\xBB\xBF")
	w := csv.NewWriter(&buf)
	w.Write([]string{
		"序号", "网卡", "设备IP", "来源地址", "型号", "设备类型", "序列号", "MAC",
		"固件版本", "DSP版本", "数字通道", "模拟通道", "HTTP端口", "服务端口",
		"TLS端口", "网关", "子网掩码", "IPv6", "开机时间", "OEM",
		"平台类型", "萤石绑定", "激活状态", "设备锁", "传输加密",
	})
	for _, d := range ds {
		var froms, masks, gws []string
		for _, e := range d.Endpoints {
			froms = append(froms, e.From)
			masks = append(masks, e.Mask)
			gws = append(gws, e.GW)
		}
		w.Write([]string{
			fmt.Sprintf("%d", d.Index), orDash(d.ifaceStr()), joinOrDash(d.allIPs()),
			joinOrDash(froms), orDash(d.Model), orDash(d.TypeCode), orDash(d.SN),
			joinOrDash(d.allMACs()), orDash(d.Firmware), orDash(d.DSPVer),
			orDash(d.ChDigital), orDash(d.ChAnalog), orDash(d.HttpPort),
			orDash(d.CmdPort), orDash(d.TLSPort), joinOrDash(gws),
			joinOrDash(masks), orDash(d.IPv6), orDash(d.BootTime), orDash(d.OEM),
			orDash(d.Platform), orDash(d.EZVIZ), stateText(d.Activated),
			d.DeviceLockText(), d.EncryptText(),
		})
	}
	w.Flush()
	return buf.Bytes()
}

// ============ 自测 ============

func normalizeCIDRForTest(spec string) string {
	ip, ipn, err := net.ParseCIDR(spec)
	if err != nil {
		return "ERR"
	}
	ip4 := ip.To4()
	show := &net.IPNet{IP: ip4.Mask(ipn.Mask), Mask: ipn.Mask}
	if ones, bits := ipn.Mask.Size(); bits == 32 && ones < 24 {
		m := net.CIDRMask(24, 32)
		show = &net.IPNet{IP: ip4.Mask(m), Mask: m}
	}
	return show.String()
}

// 示例报文（DS-7608N-K2，双网口 192.168.1.64）
const realSample = `<?xml version="1.0" encoding="UTF-8" ?>
<ProbeMatch>
<Uuid>E3EB47DB-876D-4C83-819B-DB81748CBA90</Uuid>
<Types>inquiry</Types>
<DeviceType>200734</DeviceType>
<DeviceDescription>DS-7608N-K2</DeviceDescription>
<DeviceSN>DS-7608N-K220200101CCRR001122334455WCVU</DeviceSN>
<CommandPort>8000</CommandPort>
<HttpPort>80</HttpPort>
<SDKOverTLSPort>8443</SDKOverTLSPort>
<MAC>00-11-22-33-44-55</MAC>
<IPv4Address>192.168.1.64</IPv4Address>
<IPv4SubnetMask>255.255.255.0</IPv4SubnetMask>
<IPv4Gateway>192.168.1.1</IPv4Gateway>
<IPv6Address>fe80::211:22ff:fe33:4455</IPv6Address>
<IPv6Gateway>::</IPv6Gateway>
<IPv6MaskLen>64</IPv6MaskLen>
<DHCP>false</DHCP>
<AnalogChannelNum>0</AnalogChannelNum>
<DigitalChannelNum>64</DigitalChannelNum>
<SoftwareVersion>V5.12.002build 260407</SoftwareVersion>
<DSPVersion>V5.0, build 260203</DSPVersion>
<BootTime>2026-12-07 11:34:48</BootTime>
<OEMInfo>N/A</OEMInfo>
<DetailOEMCode>1</DetailOEMCode>
<Activated>true</Activated>
<DeviceLock>true</DeviceLock>
<Encrypt>true</Encrypt>
<SpecificDeviceType>HIK</SpecificDeviceType>
<EZVIZBindStatus>2</EZVIZBindStatus>
</ProbeMatch>`

func selftest() int {
	xmlSample := `<?xml version="1.0" encoding="UTF-8"?>
<ProbeMatch>
<Uuid>8282F1DB-2FA6-4709-B261-3C6B6A48CA17</Uuid>
<Types>inquiry</Types>
<DeviceType>DS-7804HQH-K1</DeviceType>
<DeviceDescription>DS-7804HQH-K1</DeviceDescription>
<DeviceSN>DS-7804HQH-K10420190822CCCHD53257168WCVU</DeviceSN>
<DeviceMac>68-6d-bc-ee-f8-f0</DeviceMac>
<DeviceIPv4Address>192.168.1.227</DeviceIPv4Address>
<DeviceSoftwareVersion>V3.5.38build 191215</DeviceSoftwareVersion>
<Activated>true</Activated>
</ProbeMatch>`

	rawSample := "<?xml version=\"1.0\" encoding=\"UTF-8\" ?>\r\n" +
		"8282F1DB-2FA6-4709-B261-3C6B6A48CA17 inquiry true " +
		"9bb2be4e49c225d4e57e659ecb97214a1ba295f2f7bec69bba7df83c55cc5e18 " +
		"44322 DS-7804HQH-K1 DS-7804HQH-K10420190822CCCHD53257168WCVU " +
		"8000 80 68-6d-bc-ee-f8-f0 192.168.1.227 255.255.255.0 192.168.1.1 " +
		"fe80::6a6d:bcff:feee:f8f0 :: 64 false 4 5 V3.5.38build 191215 " +
		"V5.0, build 191213 2021-05-19 14:31:12 N/A true true"

	ok := true

	// 1) 示例报文：全字段
	d := parseResponse([]byte(realSample))
	checks := []struct {
		name string
		got  string
		want string
	}{
		{"型号", d.Model, "DS-7608N-K2"},
		{"序列号", d.SN, "DS-7608N-K220200101CCRR001122334455WCVU"},
		{"MAC", d.macStr(), "00-11-22-33-44-55"},
		{"IP", d.ipStr(), "192.168.1.64"},
		{"固件", d.Firmware, "V5.12.002build 260407"},
		{"DSP", d.DSPVer, "V5.0, build 260203"},
		{"数字通道", d.ChDigital, "64"},
		{"模拟通道", d.ChAnalog, "0"},
		{"HTTP端口", d.HttpPort, "80"},
		{"服务端口", d.CmdPort, "8000"},
		{"TLS端口", d.TLSPort, "8443"},
		{"网关", d.primary().GW, "192.168.1.1"},
		{"掩码", d.primary().Mask, "255.255.255.0"},
		{"IPv6", d.IPv6, "fe80::211:22ff:fe33:4455"},
		{"开机时间", d.BootTime, "2026-12-07 11:34:48"},
		{"平台", d.Platform, "HIK"},
		{"萤石", d.EZVIZ, "2"},
		{"类型码", d.TypeCode, "200734"},
	}
	for _, c := range checks {
		pass := c.got == c.want
		if !pass {
			ok = false
		}
		status := "PASS"
		if !pass {
			status = "FAIL"
		}
		fmt.Printf("[%s] 示例报文·%s -> %s\n", status, c.name, orDash(c.got))
	}

	// 2) 标准 DeviceXxx 标签
	d2 := parseResponse([]byte(xmlSample))
	if d2.Model != "DS-7804HQH-K1" || d2.macStr() != "68-6d-bc-ee-f8-f0" ||
		d2.ipStr() != "192.168.1.227" || d2.Firmware != "V3.5.38build 191215" {
		ok = false
		fmt.Printf("[FAIL] 标准标签 -> %s/%s/%s/%s\n", d2.Model, d2.macStr(), d2.ipStr(), d2.Firmware)
	} else {
		fmt.Println("[PASS] 标准 DeviceXxx 标签")
	}

	// 3) 老固件裸文本
	d3 := parseResponse([]byte(rawSample))
	if d3.SN != "0420190822CCCHD53257168WCVU" || d3.macStr() != "68-6d-bc-ee-f8-f0" ||
		d3.ipStr() != "192.168.1.227" {
		ok = false
		fmt.Printf("[FAIL] 老固件裸文本 -> SN=%s MAC=%s IP=%s\n", d3.SN, d3.macStr(), d3.ipStr())
	} else {
		fmt.Println("[PASS] 老固件裸文本")
	}

	// 4) 双网口按 SN 聚合
	a := parseResponse([]byte(realSample))
	a.Endpoints[0].From = "192.168.1.64"
	b := parseResponse([]byte(strings.Replace(
		strings.Replace(realSample, "00-11-22-33-44-55", "00-11-22-33-44-56", 1),
		"192.168.1.64", "192.168.0.64", -1)))
	b.Endpoints[0].From = "192.168.0.64"
	merged := mergeBySN([]*device{a, b})
	if len(merged) != 1 || len(merged[0].Endpoints) != 2 {
		ok = false
		fmt.Printf("[FAIL] 双网口聚合 -> %d 台 %d 端点\n", len(merged), len(merged[0].Endpoints))
	} else {
		fmt.Printf("[PASS] 双网口聚合 -> 1 台设备 / %d 个 IP（%s）\n",
			len(merged[0].Endpoints), strings.Join(merged[0].allIPs(), ", "))
	}

	// 5) IP 数值排序
	ds := []*device{
		{Endpoints: []endpoint{{IP: "192.168.1.100"}}},
		{Endpoints: []endpoint{{IP: "192.168.1.9"}}},
		{Endpoints: []endpoint{{IP: "192.168.1.10"}}},
		{Endpoints: []endpoint{{IP: "10.0.0.2"}}},
	}
	sortDevices(ds)
	want := []string{"10.0.0.2", "192.168.1.9", "192.168.1.10", "192.168.1.100"}
	passSort := true
	for i, w := range want {
		if ds[i].ipStr() != w {
			passSort = false
			ok = false
			fmt.Printf("[FAIL] 排序第%d位 期望 %s 实得 %s\n", i+1, w, ds[i].ipStr())
			break
		}
	}
	if passSort {
		fmt.Printf("[PASS] IP 数值排序 -> %s\n", strings.Join(want, " < "))
	}

	// 6) 网段收敛
	if normalizeCIDRForTest("10.1.5.30/16") != "10.1.5.0/24" ||
		normalizeCIDRForTest("192.168.10.100/26") != "192.168.10.64/26" {
		ok = false
		fmt.Println("[FAIL] 网段收敛")
	} else {
		fmt.Println("[PASS] 大网段自动收敛到本机所在 /24")
	}

	if ok {
		return 0
	}
	return 1
}

// ============ 帮助 ============

const helpText = `sadp_scan ` + version + ` —— 海康设备序列号探测（SADP 协议，无需设备密码）

【简介】
  通过海康私有发现协议（UDP 239.255.255.250:37020）探测局域网内的
  海康摄像机 / NVR / DVR / 门禁设备，读取：
      序列号(SN)、型号、MAC、固件版本、通道数、服务端口、网关、
      开机时间、OEM、平台类型、萤石绑定、激活/锁定/加密状态
  设备"发现"阶段不做任何鉴权，不需要设备密码。

【交互模式（推荐：直接双击 / 直接运行）】
  不带任何参数运行时进入交互菜单，输入序号即可执行对应功能：
    1) 扫描全部在线网卡（推荐）      2) 扫描指定网段 / IP
    3) 扫描指定网卡                  4) 列出在线网卡信息
    5) 抓取原始报文（排查用）        6) 二层跨网段扫描（Linux，需 root）
    7) 完整性自检                    8) 使用说明
    9) 检查更新（启动时会自动检查，离线自动跳过）        0) 退出
  也可以在菜单里直接输入命令行参数，例如：-ip 192.168.1.0/24 -timeout 10
  执行完一个功能后回到菜单，可连续操作；结果出来后会问是否导出 CSV。

【扫描过程（选 1 时的默认行为）】
  1. 自动枚举本机所有在线网卡（UP、有 IPv4、非回环、非 down）
  2. 打印每块网卡的：网卡名、IPv4、网段、链路速率、类型、状态
  3. 对每块网卡发「定向广播 + 组播」探测（默认不逐 IP 单播，秒级完成）
  4. 按序列号聚合双网口设备的多个 IP，结果按 IP 数值升序 + 自然序号排列
  5. 与上一次同范围扫描对比，提示新增 / 离线设备（记录在 .sadp_history.json）

【解析说明】
  不同固件标签命名不一致，按三层兜底解析：
    1. 标准标签：DeviceSN / DeviceMac / DeviceIPv4Address / SoftwareVersion
    2. 模糊匹配：标签名含 mac/version/serial/sn/ipv4/desc/tls 即视为对应字段
    3. 正则兜底：从原文抓 MAC 与 Vx.y.z 版本号
  裸文本老固件（无标签）按字段位置回溯解析。

【用法（命令行模式，适合脚本/批量调用）】
  sadp_scan                         不带参数 → 进入交互菜单
  sadp_scan -ip 192.168.1.0/24      直接扫描指定网段（参数方式）
  sadp_scan -l2                     二层广播，可跨同 VLAN 的不同 IP 网段（需 root）
  sadp_scan -detail                 表格 + 每台设备完整信息
  sadp_scan -raw                    抓取设备原始返回报文（排查用）
  sadp_scan -list-nic               只列出在线网卡，不扫描
  sadp_scan -ip 192.168.1.64        只扫指定 IP（跳过网卡自动发现）
  sadp_scan -ip 10.1.2.0/24         扫指定网段（可写多个 -ip）
  sadp_scan -iface eth0             只扫指定网卡（可写多个 -iface）
  sadp_scan -unicast                逐 IP 单播（默认只用广播+组播）
  sadp_scan -timeout 10             监听 10 秒（默认 8）
  sadp_scan -csv -o result.csv      导出 CSV（含全部字段）
  sadp_scan -json -o result.json    导出 JSON（含 endpoints 数组）
  sadp_scan -o result.csv           按扩展名自动选格式
  sadp_scan -no-history             不与上次扫描对比（默认会对比并记录）
  sadp_scan -check-update           只检查是否有新版本
  sadp_scan -no-update-check        启动时不自动检查更新
  sadp_scan -plain                  ASCII 表格
  sadp_scan -v                      显示版本
  sadp_scan -selftest               解析/聚合/排序自测（不需要设备）

  扫描结束出表格后，若在终端交互环境会询问「是否导出 CSV」，
  回车即以 hik-YYYYMMDDHHMMSS.csv 命名导出到当前目录。

【检查更新】
  不带任何参数启动时（进入交互菜单前）会自动检查一次：
    1. 先对版本清单域名做 2 秒 TCP 探测，连不上外网就**静默跳过**，
       不打扰内网/离线环境的使用；
    2. 能连上则拉取版本清单 https://f.xbta.cc/dl/sadp/latest.json，
       与本机版本做语义化比较（2.10.0 > 2.9.9）；
    3. 有新版本会显示版本号与更新说明，询问后下载，校验 SHA256 再替换。
       Linux 用原子 rename；Windows 由批处理在进程退出后替换并自动重启；
       通过多架构自解压脚本运行时（SADP_SELF 有值），更新整个脚本。
  手动检查：菜单 9) 或 sadp_scan -check-update
  关闭自动检查：sadp_scan -no-update-check 或环境变量 SADP_NO_UPDATE_CHECK=1
  自建镜像：环境变量 SADP_UPDATE_URL 指向自己的 latest.json

【跨网段说明】
  默认（UDP）：发 255.255.255.255 + 各网卡定向广播 + 组播。
    能跨 IP 网段的前提是该网段与你三层可达（同一路由域）。
    若设备在另一个 IP 网段但同处一个二层（VLAN/交换机），
    UDP 广播到设备网卡后会被其 IP 层丢弃（目的广播地址不匹配），搜不到。

  加 -l2：额外用 AF_PACKET 手工构造以太网帧（目的 MAC ff:ff:ff:ff:ff:ff、
    IP 目的 255.255.255.255）直接压到链路上，交换机泛洪到整个 VLAN，
    设备网卡在驱动层接收、不做网段过滤 —— 这正是海康 SADP 能"跨网段"
    扫到设备的原因。需要 root / CAP_NET_RAW，普通用户运行会提示失败。

  也就是说：能不能跨网段，取决于「是否同一二层」，而不是三层是否可达。

【参数详解】
  -detail
      在表格之后追加每台设备的完整信息块（端口、网关、开机时间、OEM 等）。
  -raw
      抓取模式：只打印设备返回的原始报文（文本 + 前 512 字节 HEX），不解析。
      用于确认设备实际返回了哪些字段。
  -ip string
      扫描目标，可写 IP 或 CIDR 网段；可多次写，也可逗号分隔（-ip 10.0.0.0/24,192.168.1.5）。
      指定后不再自动发现网卡。
  -iface string
      限定网卡名（如 eth0），可多次。
  -unicast
      网卡模式下逐个 IP 单播，适用于禁用广播/组播的网络（较慢）。
  -l2
      额外发送二层以太网广播帧（Ethernet 目的 MAC 全 F + IP 255.255.255.255），
      可发现同一 VLAN/交换机下不同 IP 网段的设备（SADP 的跨网段原理）。
      需要 root 或 CAP_NET_RAW；无权限时提示失败并继续 UDP 扫描。
  -timeout float
      监听秒数，默认 8（设备多或网络慢可加大）。
  -list-nic
      只打印在线网卡信息后退出。
  -format string
      table（默认）/ csv / json。
  -csv / -json
      -format 的快捷写法。
  -o string
      输出到文件；未指定格式时按扩展名推断。
  -plain
      ASCII 边框。
  -v / -selftest
      版本 / 自测。

【输出说明】
  表格列：# 网卡 IP 序列号 固件版本 激活 子网掩码 网关 设备类型
  双网口设备按序列号合并为一行，网卡/IP/掩码/网关以逗号并列。
  完整信息（型号/MAC/通道/端口/开机时间/激活等）用 -detail 查看。
  CSV：UTF-8 带 BOM，25 列含全部字段（含设备类型），Excel 双击不乱码。
  JSON：设备数组，含 device_type 与 endpoints[] 子数组（IP/MAC/网口/掩码/网关）。

【退出码】
  0 成功 / 1 未发现设备或运行错误 / 2 参数错误

【常见问题】
  0. Windows 双击后窗口一闪而过 → 本版已改为进交互菜单并等待按键；
     如仍闪退，请用 cmd 在该目录执行 sadp_scan.exe 看报错。
     注意：本程序的 .exe 是命令行程序，双击会打开控制台窗口，
     若 Windows 提示"没有关联的应用"，请右键 → 打开方式 → 命令提示符，
     或在 cmd / PowerShell 里运行。
  1. 绑定 UDP 37020 失败 → 先关掉 Windows 上的 SADP 桌面工具。
  2. 搜不到设备 → 同网段？防火墙放行 37020？跨网段用 -ip 单播？
     禁用广播的网络加 -unicast。
  3. 一台设备显示两个 IP → 双网口 NVR 的正常表现，
     本版已按序列号合并为一行，-detail 可看全部端点。
  4. 某字段显示 "-" → 该固件未返回该字段，可 -raw 核实。
  5. 扫描慢 → 默认秒级；加 -unicast 扫大网段会变慢。

【协议说明】
  探测报文：<Probe><Uuid>{随机UUID}</Uuid><Types>inquiry</Types></Probe>
  发送到：  UDP 239.255.255.250:37020（组播）/ 网段定向广播 / 单播
  设备回：  <ProbeMatch>（不同固件字段命名略有差异）
`

// ============ 命令行与运行 ============

// runOpts 一次完整扫描的全部参数（命令行与交互菜单共用）
type runOpts struct {
	ips     []string
	ifaces  []string
	timeout float64
	format  string
	outFile string
	plain   bool
	listNIC bool
	rawMode bool
	detail  bool
	unicast bool
	l2      bool
	noHist  bool
}

// cli 收集命令行参数
type cli struct {
	o        runOpts
	ips      multiFlag
	ifaces   multiFlag
	jsonOut  bool
	csvOut   bool
	format   string
	nopause  bool
	selfTest bool
	showVer  bool
	checkUpd bool
	noUpdChk bool
}

func bindFlags(fs *flag.FlagSet, c *cli) {
	fs.Var(&c.ips, "ip", "单播目标 IP 或网段（可多次）")
	fs.Var(&c.ifaces, "iface", "限定网卡名（可多次）")
	fs.Float64Var(&c.o.timeout, "timeout", 8, "监听秒数")
	fs.BoolVar(&c.jsonOut, "json", false, "JSON 输出")
	fs.BoolVar(&c.csvOut, "csv", false, "CSV 输出")
	fs.StringVar(&c.format, "format", "", "输出格式：table | csv | json")
	fs.StringVar(&c.o.outFile, "o", "", "输出到文件")
	fs.BoolVar(&c.o.plain, "plain", false, "ASCII 表格")
	fs.BoolVar(&c.o.listNIC, "list-nic", false, "只列出在线网卡后退出")
	fs.BoolVar(&c.o.rawMode, "raw", false, "抓取设备原始返回报文（不解析）")
	fs.BoolVar(&c.o.detail, "detail", false, "表格后输出设备完整信息")
	fs.BoolVar(&c.o.unicast, "unicast", false, "网卡模式下逐个 IP 单播")
	fs.BoolVar(&c.o.l2, "l2", false, "二层以太网广播（可跨同 VLAN 的不同 IP 网段，需要 root）")
	fs.BoolVar(&c.o.noHist, "no-history", false, "不做与上次扫描的对比，也不记录历史")
	fs.BoolVar(&c.nopause, "nopause", false, "结束后不等待按键（批量/脚本调用时用）")
	fs.BoolVar(&c.selfTest, "selftest", false, "只跑自测")
	fs.BoolVar(&c.showVer, "v", false, "显示版本")
	fs.BoolVar(&c.checkUpd, "check-update", false, "只检查是否有新版本")
	fs.BoolVar(&c.noUpdChk, "no-update-check", false, "启动时不自动检查更新")
	fs.Usage = func() { fmt.Print(helpText) }
	fs.SetOutput(os.Stdout)
}

// resolveFormat 把 -json / -csv / -format / -o 归一成 table|csv|json
func (c *cli) resolveFormat() (string, error) {
	format := "table"
	switch {
	case c.jsonOut:
		format = "json"
	case c.csvOut:
		format = "csv"
	}
	if c.format != "" {
		format = strings.ToLower(c.format)
	}
	if c.format == "" && !c.jsonOut && !c.csvOut && c.o.outFile != "" {
		switch strings.ToLower(filepath.Ext(c.o.outFile)) {
		case ".csv":
			format = "csv"
		case ".json":
			format = "json"
		}
	}
	if format != "table" && format != "csv" && format != "json" {
		return "", fmt.Errorf("未知格式 %q，可选 table / csv / json", format)
	}
	return format, nil
}

func main() {
	var c cli
	bindFlags(flag.CommandLine, &c)
	flag.Parse()

	if c.showVer {
		fmt.Printf("sadp_scan %s\n", version)
		exitWait(0, c.nopause)
	}
	if c.selfTest {
		exitWait(selftest(), c.nopause)
	}
	if c.checkUpd {
		if checkUpdate(false) {
			exitWait(0, c.nopause)
		}
		exitWait(0, c.nopause)
	}

	format, err := c.resolveFormat()
	if err != nil {
		fmt.Fprintf(os.Stderr, "[!] %v\n", err)
		exitWait(2, c.nopause)
	}
	c.o.format = format
	c.o.ips = []string(c.ips)
	c.o.ifaces = []string(c.ifaces)
	absorbRest(&c, flag.CommandLine)

	// 不带任何参数 + 交互终端 → 进菜单（双击运行时就是这条路径）
	if flag.NFlag() == 0 && !c.nopause && stdinIsTTY() {
		os.Exit(runMenu())
	}
	if flag.NFlag() == 0 {
		// 非交互（管道/脚本）且无参数：打帮助，避免卡住
		fmt.Print(helpText)
		os.Exit(2)
	}

	code, _ := runOnce(c.o)
	exitWait(code, c.nopause)
}

// runOnce 执行一次完整扫描，返回退出码（不直接退出进程，供交互菜单复用）
func runOnce(o runOpts) (int, bool) {
	asked := false
	if o.format == "" {
		o.format = "table"
	}
	if o.timeout <= 0 {
		o.timeout = 8
	}
	style := boxUnicode
	if o.plain {
		style = boxPlain
	}

	var nics []nicInfo
	var targets []*net.UDPAddr
	if len(o.ips) > 0 {
		targets = buildTargetsFromIPs(o.ips)
		if len(targets) == 0 {
			fmt.Fprintln(os.Stderr, "[!] 给定的 IP / 网段无法解析。")
			return 2, asked
		}
	} else {
		nics = detectNICs(o.ifaces)
		if len(nics) == 0 {
			fmt.Fprintln(os.Stderr, "[!] 未发现可用的在线网卡（需要 UP 且有 IPv4 地址）。")
			if len(o.ifaces) > 0 {
				fmt.Fprintf(os.Stderr, "    指定的网卡 %s 不在线或没有 IPv4 地址。\n", strings.Join(o.ifaces, ", "))
			}
			fmt.Fprintln(os.Stderr, "    可改用「扫描指定网段 / IP」直接指定目标。")
			return 1, asked
		}
		if o.listNIC {
			fmt.Print(renderNICTable(nics, style))
			return 0, asked
		}
		if o.format == "table" && !o.rawMode {
			fmt.Println(renderNICTable(nics, style))
		} else {
			var parts []string
			for _, n := range nics {
				parts = append(parts, fmt.Sprintf("%s(%s %s %s)", n.Name, n.IPv4, n.CIDR, n.Speed))
			}
			fmt.Fprintf(os.Stderr, "[*] 在线网卡 %d 块：%s\n", len(nics), strings.Join(parts, " | "))
		}
		targets = targetsFromNICs(nics, o.unicast)
	}
	if o.listNIC {
		fmt.Print(renderNICTable(detectNICs(o.ifaces), style))
		return 0, asked
	}

	start := time.Now()
	results, rawPkts, st := scan(targets, nics, o.timeout, o.rawMode, o.l2)
	elapsed := time.Since(start).Seconds()

	if o.rawMode {
		if len(rawPkts) == 0 {
			fmt.Fprintln(os.Stderr, "[空] 未收到任何设备响应。")
			printNoDeviceHint(st)
			return 1, asked
		}
		sortRawPackets(rawPkts)
		payload := []byte(renderRaw(rawPkts))
		if o.outFile != "" {
			if err := os.WriteFile(o.outFile, payload, 0644); err != nil {
				fmt.Fprintf(os.Stderr, "[!] 写入 %s 失败: %v\n", o.outFile, err)
				return 1, asked
			}
			fmt.Fprintf(os.Stderr, "[+] 已写入 %s（%d 个响应，%d 字节）\n",
				o.outFile, len(rawPkts), len(payload))
			return 0, asked
		}
		os.Stdout.Write(payload)
		return 0, asked
	}

	if len(results) == 0 {
		fmt.Fprintln(os.Stderr, "[空] 未发现设备。")
		printNoDeviceHint(st)
		return 1, asked
	}

	respCount := len(results)
	// 网口归属
	for _, d := range results {
		for i := range d.Endpoints {
			d.Endpoints[i].Iface = matchNIC(d.Endpoints[i].From, nics)
		}
	}
	results = mergeBySN(results)
	sortDevices(results)
	for i, d := range results {
		d.Index = i + 1
	}

	// 与上次同范围扫描对比（新增/离线），可用 -no-history 关闭
	if !o.noHist {
		compareAndSave(results, scopeOf(nics, o.ips))
	}

	var payload []byte
	switch o.format {
	case "csv":
		payload = renderCSV(results)
	case "json":
		payload = renderJSON(results)
	default:
		payload = []byte(renderDeviceTable(results, elapsed, o.plain, respCount))
		if o.detail {
			payload = append(payload, []byte(renderDetail(results))...)
		}
	}

	if o.outFile != "" {
		if err := os.WriteFile(o.outFile, payload, 0644); err != nil {
			fmt.Fprintf(os.Stderr, "[!] 写入 %s 失败: %v\n", o.outFile, err)
			return 1, asked
		}
		fmt.Fprintf(os.Stderr, "[+] 已写入 %s（%d 台，%d 字节）\n",
			o.outFile, len(results), len(payload))
		return 0, asked
	}
	os.Stdout.Write(payload)

	// 表格输出后，交互式询问是否导出 CSV（仅终端交互时）
	if o.format == "table" && stdinIsTTY() {
		asked = true
		maybeExportCSV(results)
	}
	return 0, asked
}

// printNoDeviceHint 搜不到设备时的排查指引（按实际收到的包给针对性提示）
func printNoDeviceHint(st scanStat) {
	if st.Resp == 0 && st.Self > 0 && st.Other == 0 {
		fmt.Fprintf(os.Stderr, "  本次只收到 %d 个本机自己发出的探测包（回环），没有任何设备响应。\n", st.Self)
		fmt.Fprintln(os.Stderr, "  说明探测包发出去了但没被设备接收或回答，重点查下面 ①③④：")
	} else {
		fmt.Fprintln(os.Stderr, "  排查：")
	}
	fmt.Fprintln(os.Stderr, "  ① Windows 首次运行在防火墙弹窗点「允许访问」，或管理员 cmd 执行：")
	fmt.Fprintln(os.Stderr, "     netsh advfirewall firewall add rule name=\"sadp_scan\" dir=in action=allow protocol=UDP localport=37020")
	fmt.Fprintln(os.Stderr, "  ② 是否开着 SADP 桌面工具（它占用 UDP 37020，会抢包）")
	fmt.Fprintln(os.Stderr, "  ③ 设备与本机是否同网段 / 同 VLAN（跨网段必须用「指定网段 / IP」填设备实际网段）")
	fmt.Fprintln(os.Stderr, "  ④ 网络禁广播/组播时，改用「指定网段 / IP」并勾选单播（-unicast）")
	fmt.Fprintln(os.Stderr, "  ⑤ 确认手机热点/路由器没开「AP 隔离」（同网段设备互相不可见）")
}

func stdinIsTTY() bool {
	return isTTY(os.Stdin.Fd())
}

func maybeExportCSV(results []*device) {
	fmt.Print("\n是否导出 CSV 文件？[Y/n]（回车=导出，输入文件名=自定义，n=不导出）: ")
	line, err := stdinReader.ReadString('\n')
	if err != nil && line == "" {
		return
	}
	ans := strings.TrimSpace(line)
	var name string
	switch strings.ToLower(ans) {
	case "", "y", "yes", "是":
		name = "hik-" + nowCST().Format("20060102150405") + ".csv"
	case "n", "no", "否":
		fmt.Println("已跳过导出。")
		return
	default:
		name = ans
		if !strings.HasSuffix(strings.ToLower(name), ".csv") {
			name += ".csv"
		}
	}
	data := renderCSV(results)
	abs, _ := filepath.Abs(name)
	if err := os.WriteFile(name, data, 0644); err != nil {
		fmt.Fprintf(os.Stderr, "[!] 导出失败: %v\n", err)
		return
	}
	fmt.Printf("[+] 已导出 %s（%d 台设备，%d 字节）\n", abs, len(results), len(data))
}
