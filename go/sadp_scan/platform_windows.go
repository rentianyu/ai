//go:build windows

package main

// 平台相关实现（Windows）：
//   - 通过 ws2_32.dll 加入组播组、按接口发送组播（Windows 无 sysfs）
//   - 通过 iphlpapi.dll 的 GetIfEntry 读取网卡速率/类型/状态（Linux 读 sysfs）
//   - 二层广播(-l2)不支持（Windows 发 raw 帧需 Npcap）
//   - 启动时把控制台代码页设为 UTF-8
//   - 结束前等待回车，避免双击运行时窗口一闪而过

import (
	"errors"
	"fmt"
	"net"
	"os"
	"syscall"
	"unsafe"
)

var errL2Unsupported = errors.New("二层广播(-l2)仅支持 Linux")

var (
	ws2_32         = syscall.NewLazyDLL("ws2_32.dll")
	procSetsockopt = ws2_32.NewProc("setsockopt")

	iphlpapi     = syscall.NewLazyDLL("iphlpapi.dll")
	procGetIfRow = iphlpapi.NewProc("GetIfEntry")

	kernel32              = syscall.NewLazyDLL("kernel32.dll")
	procGetConsoleMode    = kernel32.NewProc("GetConsoleMode")
	procGetConsoleBufInfo = kernel32.NewProc("GetConsoleScreenBufferInfo")
)

func init() {
	k32 := syscall.NewLazyDLL("kernel32.dll")
	if p := k32.NewProc("SetConsoleOutputCP"); p.Find() == nil {
		p.Call(65001)
	}
	if p := k32.NewProc("SetConsoleCP"); p.Find() == nil {
		p.Call(65001)
	}
}

func readSysFile(ifname, file string) string { return "" }

// consoleScreenBufferInfo 对应 Win32 CONSOLE_SCREEN_BUFFER_INFO
type consoleScreenBufferInfo struct {
	Size              struct{ X, Y int16 }
	CursorPosition    struct{ X, Y int16 }
	Attributes        uint16
	Window            struct{ Left, Top, Right, Bottom int16 }
	MaximumWindowSize struct{ X, Y int16 }
}

// termWidth 读取控制台窗口列数，非控制台返回 0
func termWidth() int {
	var info consoleScreenBufferInfo
	var h uintptr
	if f, err := os.Stdout.Stat(); err == nil && f.Mode()&os.ModeCharDevice != 0 {
		h = os.Stdout.Fd()
	} else {
		h = os.Stdout.Fd()
	}
	r, _, _ := procGetConsoleBufInfo.Call(h, uintptr(unsafe.Pointer(&info)))
	if r == 0 {
		return 0
	}
	w := int(info.Window.Right-info.Window.Left) + 1
	if w <= 0 {
		w = int(info.Size.X)
	}
	return w
}

// isTTY 用 GetConsoleMode 判断是否真正的控制台句柄
// 兜底：个别终端模拟器/MSYS 环境下 GetConsoleMode 可能失败，
// 此时退回字符设备判断——Windows 上双击运行一定是控制台，
// 宁可多判一次 TTY 也不能让窗口闪退。
func isTTY(fd uintptr) bool {
	var mode uint32
	if r, _, _ := procGetConsoleMode.Call(fd, uintptr(unsafe.Pointer(&mode))); r != 0 {
		return true
	}
	fi, err := os.Stdin.Stat()
	return err == nil && fi.Mode()&os.ModeCharDevice != 0
}

// mibIfRow 对应 Win32 MIB_IFROW（860 字节，全部 4 字节对齐）
type mibIfRow struct {
	WszName           [256]uint16
	DwIndex           uint32
	DwType            uint32
	DwMtu             uint32
	DwSpeed           uint32
	DwPhysAddrLen     uint32
	BPhysAddr         [8]byte
	DwAdminStatus     uint32
	DwOperStatus      uint32
	DwLastChange      uint32
	DwInOctets        uint32
	DwInUcastPkts     uint32
	DwInNUcastPkts    uint32
	DwInDiscards      uint32
	DwInErrors        uint32
	DwInUnknownProtos uint32
	DwOutOctets       uint32
	DwOutUcastPkts    uint32
	DwOutNUcastPkts   uint32
	DwOutDiscards     uint32
	DwOutErrors       uint32
	DwOutQLen         uint32
	DwDescrLen        uint32
	BDescr            [256]byte
}

// formatLinkSpeed 把 bit/s 转成 "1000 Mbps (1 Gbps)" / "未知"
func formatLinkSpeed(bps uint32) string {
	// MIB_IFROW.dwSpeed 是 DWORD（bit/s），超过 4.29 Gbps 会溢出，
	// 超出合理区间一律按未知处理，避免显示荒谬数值
	if bps < 1000000 || bps > 4000000000 {
		return "未知"
	}
	mbps := float64(bps) / 1000000.0
	if mbps >= 1000 {
		g := mbps / 1000.0
		if g == float64(int(g)) {
			return fmt.Sprintf("%.0f Mbps (%.0f Gbps)", mbps, g)
		}
		return fmt.Sprintf("%.0f Mbps (%.1f Gbps)", mbps, g)
	}
	if mbps == float64(int(mbps)) {
		return fmt.Sprintf("%.0f Mbps", mbps)
	}
	return fmt.Sprintf("%.1f Mbps", mbps)
}

// nicAttrs 用 GetIfEntry 查网卡速率(bit/s)、类型、oper 状态
// dwType: 6=以太网, 71=802.11 无线, 其余按虚拟处理
// dwOperStatus: 4=connected, 5=operational, 3=connecting, 2=disconnected
func nicAttrs(itf net.Interface, oper string) (speed, kind, operTxt string) {
	row := mibIfRow{DwIndex: uint32(itf.Index)}
	if r, _, _ := procGetIfRow.Call(uintptr(unsafe.Pointer(&row))); r != 0 {
		// 查询失败（极少数精简系统），给未知但保留可用性
		return firstNonEmpty(oper, "未知"), "未知", firstNonEmpty(oper, "unknown")
	}
	speed = formatLinkSpeed(row.DwSpeed)
	switch row.DwType {
	case 6:
		kind = "有线"
	case 71:
		kind = "无线"
	default:
		if row.DwType == 0 {
			kind = "未知"
		} else {
			kind = "虚拟"
		}
	}
	switch row.DwOperStatus {
	case 4, 5:
		operTxt = "up"
	case 2:
		operTxt = "down"
	case 3:
		operTxt = "connecting"
	default:
		operTxt = "unknown"
	}
	return speed, kind, operTxt
}

// joinGroups 通过 ws2_32 setsockopt 加入组播组
// IPPROTO_IP=0, IP_ADD_MEMBERSHIP=12, struct ip_mreq{multiaddr[4]; ifaddr[4]} 共 8 字节
func joinGroups(fd uintptr) {
	ifaces, err := net.Interfaces()
	if err != nil {
		return
	}
	group := net.ParseIP(mcastAddr).To4()
	if group == nil {
		return
	}
	for _, itf := range ifaces {
		if itf.Flags&net.FlagUp == 0 || itf.Flags&net.FlagLoopback != 0 {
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
			if ip4 == nil {
				continue
			}
			var mreq [8]byte
			copy(mreq[0:4], group)
			copy(mreq[4:8], ip4)
			// 用局部切片取地址（unsafe.Pointer(&mreq[0]) 在此处是合法的栈地址）
			procSetsockopt.Call(fd, 0, 12,
				uintptr(unsafe.Pointer(&mreq[0])), 8)
		}
	}
}

// sendMcastVia 指定出口网卡发送组播
// 多网卡时若不设 IP_MULTICAST_IF(=9)，组播只会从系统默认接口发出，
// 导致另一块网卡上的设备收不到（这是 Windows 上"搜不到设备"的常见原因之一）
func sendMcastVia(uc *net.UDPConn, ifIP net.IP, probe []byte, dst *net.UDPAddr) {
	if ip4 := ifIP.To4(); ip4 != nil {
		if rc, err := uc.SyscallConn(); err == nil {
			rc.Control(func(fd uintptr) {
				var a [4]byte
				copy(a[:], ip4)
				procSetsockopt.Call(fd, 0 /*IPPROTO_IP*/, 9, /*IP_MULTICAST_IF*/
					uintptr(unsafe.Pointer(&a[0])), 4)
			})
		}
	}
	uc.WriteTo(probe, dst)
}

func sendL2(nics []nicInfo, probe []byte) (int, error) {
	return 0, errL2Unsupported
}

func setSockOpts(fd uintptr) {
	syscall.SetsockoptInt(syscall.Handle(fd), syscall.SOL_SOCKET, syscall.SO_REUSEADDR, 1)
	syscall.SetsockoptInt(syscall.Handle(fd), syscall.SOL_SOCKET, syscall.SO_BROADCAST, 1)
}

// exitWait Windows 下结束前等待回车，避免双击运行时窗口直接关闭
func exitWait(code int, nopause bool) {
	if !nopause && stdinIsTTY() {
		fmt.Print("\n按回车键退出...")
		stdinReader.ReadString('\n')
	}
	os.Exit(code)
}
