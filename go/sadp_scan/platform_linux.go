//go:build linux

package main

// 平台相关实现（Linux）：sysfs 网卡信息、组播加入、二层以太网广播。

import (
	"crypto/rand"
	"encoding/binary"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"unsafe"
)

func readSysFile(ifname, file string) string {
	b, err := os.ReadFile(filepath.Join("/sys/class/net", ifname, file))
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(b))
}

// isTTY 真终端判断：用 ioctl(TCGETS)，
// 不能用 os.Stdin.Stat()——/dev/null 也是 char device 会被误判为终端
func isTTY(fd uintptr) bool {
	var t syscall.Termios
	_, _, errno := syscall.Syscall6(syscall.SYS_IOCTL, fd,
		uintptr(syscall.TCGETS), uintptr(unsafe.Pointer(&t)), 0, 0, 0)
	return errno == 0
}

type winsize struct {
	Row, Col, Xpixel, Ypixel uint16
}

// termWidth 读取终端列数（ioctl TIOCGWINSZ），非终端返回 0
func termWidth() int {
	var ws winsize
	_, _, errno := syscall.Syscall6(syscall.SYS_IOCTL, os.Stdout.Fd(),
		uintptr(syscall.TIOCGWINSZ), uintptr(unsafe.Pointer(&ws)), 0, 0, 0)
	if errno != 0 || ws.Col == 0 {
		return 0
	}
	return int(ws.Col)
}

// nicAttrs 返回 (速率, 类型, 状态)，Linux 全部取自 sysfs
func nicAttrs(itf net.Interface, oper string) (speed, kind, operTxt string) {
	return nicSpeed(itf.Name), nicKind(itf.Name), firstNonEmpty(oper, "unknown")
}
func nicKind(name string) string {
	if _, err := os.Stat(filepath.Join("/sys/class/net", name, "wireless")); err == nil {
		return "无线"
	}
	if _, err := os.Stat(filepath.Join("/sys/class/net", name, "device")); err == nil {
		return "有线"
	}
	return "虚拟"
}
func nicSpeed(name string) string {
	s := readSysFile(name, "speed")
	if s == "" {
		return "未知"
	}
	n, err := strconv.Atoi(s)
	if err != nil || n <= 0 {
		return "未知"
	}
	if n >= 1000 && n%1000 == 0 {
		return fmt.Sprintf("%d Mbps (%d Gbps)", n, n/1000)
	}
	return fmt.Sprintf("%d Mbps", n)
}
func joinGroups(fd uintptr) {
	ifaces, err := net.Interfaces()
	if err != nil {
		return
	}
	group := net.ParseIP(mcastAddr).To4()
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
			var mreq syscall.IPMreq
			copy(mreq.Multiaddr[:], group)
			copy(mreq.Interface[:], ip4)
			syscall.SetsockoptIPMreq(int(fd), syscall.IPPROTO_IP, syscall.IP_ADD_MEMBERSHIP, &mreq)
		}
	}
}
func sendMcastVia(uc *net.UDPConn, ifIP net.IP, probe []byte, dst *net.UDPAddr) {
	if ifIP != nil {
		ip4 := ifIP.To4()
		if rc, err := uc.SyscallConn(); err == nil {
			rc.Control(func(fd uintptr) {
				var a [4]byte
				copy(a[:], ip4)
				syscall.SetsockoptInet4Addr(int(fd), syscall.IPPROTO_IP, syscall.IP_MULTICAST_IF, a)
			})
		}
	}
	uc.WriteTo(probe, dst)
}
func htons(v uint16) uint16 { return v<<8 | v>>8 }
func ipChecksum(b []byte) uint16 {
	var sum uint32
	for i := 0; i+1 < len(b); i += 2 {
		sum += uint32(b[i])<<8 | uint32(b[i+1])
	}
	if len(b)%2 == 1 {
		sum += uint32(b[len(b)-1]) << 8
	}
	for sum>>16 > 0 {
		sum = (sum & 0xffff) + (sum >> 16)
	}
	return ^uint16(sum)
}
func buildEthIPUDP(srcMAC []byte, srcIP, dstIP net.IP, payload []byte) []byte {
	udpLen := 8 + len(payload)
	ipLen := 20 + udpLen
	frame := make([]byte, 14+ipLen)

	// Ethernet
	for i := 0; i < 6; i++ {
		frame[i] = 0xff
	}
	copy(frame[6:12], srcMAC)
	binary.BigEndian.PutUint16(frame[12:14], 0x0800)

	// IPv4
	ip := frame[14 : 14+ipLen]
	ip[0] = 0x45
	binary.BigEndian.PutUint16(ip[2:4], uint16(ipLen))
	var idb [2]byte
	rand.Read(idb[:])
	binary.BigEndian.PutUint16(ip[4:6], binary.BigEndian.Uint16(idb[:]))
	ip[8] = 64 // TTL
	ip[9] = 17 // UDP
	copy(ip[12:16], srcIP.To4())
	copy(ip[16:20], dstIP.To4())
	binary.BigEndian.PutUint16(ip[10:12], ipChecksum(ip[:20]))

	// UDP
	udp := ip[20:]
	binary.BigEndian.PutUint16(udp[0:2], sadpPort)
	binary.BigEndian.PutUint16(udp[2:4], sadpPort)
	binary.BigEndian.PutUint16(udp[4:6], uint16(udpLen))
	// IPv4 下 UDP 校验和可置 0
	copy(udp[8:], payload)

	return frame
}
func sendL2(nics []nicInfo, probe []byte) (int, error) {
	sent := 0
	var lastErr error
	for _, n := range nics {
		ifi, err := net.InterfaceByName(n.Name)
		if err != nil || len(ifi.HardwareAddr) != 6 {
			continue
		}
		srcIP := net.ParseIP(n.IPv4)
		if srcIP == nil {
			continue
		}
		fd, err := syscall.Socket(syscall.AF_PACKET, syscall.SOCK_RAW, int(htons(syscall.ETH_P_IP)))
		if err != nil {
			lastErr = err
			continue
		}
		sll := &syscall.SockaddrLinklayer{Protocol: htons(syscall.ETH_P_IP), Ifindex: ifi.Index}
		if err := syscall.Bind(fd, sll); err != nil {
			lastErr = err
			syscall.Close(fd)
			continue
		}
		frame := buildEthIPUDP(ifi.HardwareAddr, srcIP, net.IPv4bcast, probe)
		if err := syscall.Sendto(fd, frame, 0, sll); err != nil {
			lastErr = err
		} else {
			sent++
		}
		syscall.Close(fd)
	}
	return sent, lastErr
}

func setSockOpts(fd uintptr) {
	syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_REUSEADDR, 1)
	syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_BROADCAST, 1)
}

// exitWait 非 Windows 平台无需等待按键
func exitWait(code int, nopause bool) { os.Exit(code) }
