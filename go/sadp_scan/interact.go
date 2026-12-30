package main

// 交互式菜单：不带任何参数、双击运行时进入，输入序号或直接输入命令行参数即可执行。
// 执行完一个功能后回到菜单，可连续操作；输入 0 退出。

import (
	"bufio"
	"flag"
	"fmt"
	"os"
	"runtime"
	"strconv"
	"strings"
)

// stdinReader 全局唯一的标准输入缓冲，菜单/子提问/CSV 询问共用
// （多个 bufio.Reader 会互相抢预读缓冲，导致输入丢失）
var stdinReader = bufio.NewReader(os.Stdin)

// readLine 读一行；ok=false 表示输入流已结束（EOF），调用方应退出而不是当默认值
func readLine(prompt string) (string, bool) {
	fmt.Print(prompt)
	line, err := stdinReader.ReadString('\n')
	if err != nil && line == "" {
		return "", false
	}
	return strings.TrimSpace(line), true
}

// waitEnter 等待一次回车；输入流结束返回 false
func waitEnter() bool {
	fmt.Print("按回车键返回菜单...")
	line, err := stdinReader.ReadString('\n')
	return err == nil || line != ""
}

func menuText() string {
	l2 := "   6) 二层跨网段扫描（同 VLAN 不同 IP 网段，需 root）"
	if runtime.GOOS == "windows" {
		l2 = "   6) 二层跨网段扫描（Windows 不支持，请改用 2) 填设备所在网段）"
	}
	return "\n" +
		"  sadp_scan " + version + " · 海康设备序列号探测（SADP 协议，无需设备密码）\n" +
		"  ──────────────────────────────────────────────────────────\n" +
		"   1) 扫描全部在线网卡（推荐，秒级出结果）\n" +
		"   2) 扫描指定网段 / IP\n" +
		"   3) 扫描指定网卡\n" +
		"   4) 列出在线网卡信息（网卡 / IP / 网段 / 速率 / 类型）\n" +
		"   5) 抓取原始报文（排查用，不解析）\n" +
		l2 + "\n" +
		"   7) 完整性自检（不联网，验证解析与排序）\n" +
		"   8) 使用说明\n" +
		"   9) 检查更新（当前 v" + version + "）\n" +
		"   0) 退出\n" +
		"  ──────────────────────────────────────────────────────────\n" +
		"  也可直接输入参数执行，例如：-ip 192.168.1.0/24 -timeout 10\n"
}

func askTimeout() float64 {
	s, ok := readLine("  监听秒数（回车=8）: ")
	if !ok || s == "" {
		return 8
	}
	v, err := strconv.ParseFloat(s, 64)
	if err != nil || v <= 0 || v > 300 {
		fmt.Println("  [!] 秒数无效，使用默认 8")
		return 8
	}
	return v
}

// splitSpecs 把 "10.0.0.0/24, 192.168.3.5" 这类输入拆成多个目标
func splitSpecs(s string) []string {
	fields := strings.FieldsFunc(s, func(r rune) bool {
		return r == ',' || r == '，' || r == ' ' || r == '\t' || r == ';' || r == '；'
	})
	var out []string
	for _, f := range fields {
		if f = strings.TrimSpace(f); f != "" {
			out = append(out, f)
		}
	}
	return out
}

// runArgLine 把菜单里直接输入的一整行参数当命令行执行
// 返回 true 表示内部已完成交互（问了 CSV），外层不必再等回车
func runArgLine(line string) bool {
	args := strings.Fields(line)
	var c cli
	fs := flag.NewFlagSet("sadp_scan", flag.ContinueOnError)
	bindFlags(fs, &c)
	fs.SetOutput(os.Stdout)
	if err := fs.Parse(args); err != nil {
		if err == flag.ErrHelp {
			return true
		}
		fmt.Printf("  [!] 参数错误: %v\n", err)
		return false
	}
	if c.showVer {
		fmt.Printf("sadp_scan %s\n", version)
		return false
	}
	if c.selfTest {
		selftest()
		return false
	}
	format, err := c.resolveFormat()
	if err != nil {
		fmt.Printf("  [!] %v\n", err)
		return false
	}
	c.o.format = format
	c.o.ips = []string(c.ips)
	c.o.ifaces = []string(c.ifaces)
	absorbRest(&c, fs)
	_, asked := runOnce(c.o)
	return asked
}

// printNICOverview 启动时先自动执行 4)：列出在线网卡，方便确认网卡/速率是否识别正常
func printNICOverview() {
	nics := detectNICs(nil)
	if len(nics) == 0 {
		fmt.Println("  [!] 未发现可用的在线网卡（需要 UP 且有 IPv4 地址）。")
		fmt.Println("      可用菜单 2) 直接指定要扫描的网段 / IP。")
		return
	}
	fmt.Print(renderNICTable(nics, boxUnicode))
}

func runMenu() int {
	printNICOverview()
	// 启动时自动检查更新：连不上外网直接静默跳过，不打断现场使用
	if os.Getenv("SADP_NO_UPDATE_CHECK") == "" {
		if checkUpdate(true) {
			// 已下载并替换，退出让用户重新启动新版本
			return 0
		}
	}
	for {
		fmt.Print(menuText())
		choice, ok := readLine("请输入序号: ")
		if !ok {
			fmt.Println()
			return 0
		}
		fmt.Println()
		asked := false
		switch strings.ToLower(choice) {
		case "", "1":
			_, asked = runOnce(runOpts{timeout: 6, format: "table"})

		case "2":
			spec, ok := readLine("  请输入网段或 IP（多个用逗号/空格分隔，如 192.168.3.0/24 192.168.1.64）: ")
			if !ok {
				return 0
			}
			parts := splitSpecs(spec)
			if len(parts) == 0 {
				fmt.Println("  [!] 没输入内容，返回菜单。")
				break
			}
			t := askTimeout()
			_, asked = runOnce(runOpts{ips: parts, timeout: t, format: "table"})

		case "3":
			nics := detectNICs(nil)
			if len(nics) == 0 {
				fmt.Println("  [!] 没有可用的在线网卡。")
				break
			}
			fmt.Println("  在线网卡：")
			for i, n := range nics {
				fmt.Printf("    %d) %-16s %-16s %-18s %s\n",
					i+1, n.Name, n.IPv4, n.CIDR, n.Speed)
			}
			sel, ok := readLine("  请输入网卡序号: ")
			if !ok {
				return 0
			}
			idx, err := strconv.Atoi(sel)
			if err != nil || idx < 1 || idx > len(nics) {
				fmt.Println("  [!] 序号无效，返回菜单。")
				break
			}
			t := askTimeout()
			_, asked = runOnce(runOpts{ifaces: []string{nics[idx-1].Name}, timeout: t, format: "table"})

		case "4":
			nics := detectNICs(nil)
			if len(nics) == 0 {
				fmt.Println("  [!] 没有可用的在线网卡。")
				break
			}
			fmt.Print(renderNICTable(nics, boxUnicode))

		case "5":
			spec, ok := readLine("  目标网段/IP（回车=自动识别本机网卡所在网段）: ")
			if !ok {
				return 0
			}
			t := askTimeout()
			out, ok := readLine("  存成文件？输入文件名（回车=不存，直接打印）: ")
			if !ok {
				return 0
			}
			_, asked = runOnce(runOpts{ips: splitSpecs(spec), timeout: t, format: "table", rawMode: true, outFile: out})

		case "6":
			if runtime.GOOS == "windows" {
				fmt.Println("  [!] Windows 不支持二层原始帧（需要 Npcap）。")
				fmt.Println("      设备在别的网段时，请用 2) 直接填设备的实际网段，例如 192.168.1.0/24。")
				break
			}
			fmt.Println("  提示：需要 root 权限，且与设备处于同一 VLAN / 交换机。")
			t := askTimeout()
			_, asked = runOnce(runOpts{timeout: t, format: "table", l2: true})

		case "7":
			selftest()

		case "8", "h", "help", "?", "帮助":
			fmt.Print(helpText)

		case "9":
			if checkUpdate(false) {
				return 0
			}

		case "0", "q", "quit", "exit", "退出":
			fmt.Println("  已退出。")
			return 0

		default:
			if strings.HasPrefix(choice, "-") {
				asked = runArgLine(choice)
			} else {
				fmt.Printf("  [!] 无效序号 %q，请输入 0-8（或直接输入 -ip 这类参数）。\n", choice)
			}
		}
		if !asked && !waitEnter() {
			return 0
		}
	}
}
