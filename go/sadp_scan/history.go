package main

// 扫描历史：记录上一次相同范围的扫描结果，本次扫描后对比新增 / 离线设备。
// 数据存当前目录 .sadp_history.json（单文件、纯明文本地保存，不含任何凭据）。

import (
	"encoding/json"
	"fmt"
	"os"
	"sort"
	"strings"
)

const historyFile = ".sadp_history.json"

type histDevice struct {
	Key   string   `json:"key"` // 优先 SN，其次 MAC
	SN    string   `json:"sn"`
	Model string   `json:"model"`
	IPs   []string `json:"ips"`
}

type histSnapshot struct {
	At      string       `json:"at"`
	Scope   string       `json:"scope"`
	Devices []histDevice `json:"devices"`
}

// histKey 设备的稳定标识：优先序列号，没序列号用第一个 MAC
func histKey(d *device) string {
	if d.SN != "" {
		return d.SN
	}
	if m := d.macStr(); m != "" && m != "-" {
		return "mac:" + m
	}
	return ""
}

func loadHistory() *histSnapshot {
	b, err := os.ReadFile(historyFile)
	if err != nil {
		return nil
	}
	var h histSnapshot
	if err := json.Unmarshal(b, &h); err != nil {
		return nil
	}
	return &h
}

func saveHistory(h *histSnapshot) {
	b, err := json.MarshalIndent(h, "", "  ")
	if err != nil {
		return
	}
	// 写不进去（目录只读等）就静默跳过，不影响扫描结果
	_ = os.WriteFile(historyFile, b, 0644)
}

// scopeOf 扫描范围标识：只有范围完全一致才做对比，
// 否则换个网段扫会满屏"离线"（噪音），这种情况只提示不对比。
func scopeOf(nics []nicInfo, ips []string) string {
	if len(ips) > 0 {
		cp := append([]string(nil), ips...)
		sort.Strings(cp)
		return "ip:" + strings.Join(cp, ",")
	}
	var names []string
	for _, n := range nics {
		names = append(names, n.Name+"="+n.CIDR)
	}
	sort.Strings(names)
	return "nic:" + strings.Join(names, ",")
}

// compareAndSave 与上一次扫描对比并保存本次快照
func compareAndSave(results []*device, scope string) {
	cur := &histSnapshot{
		At:    nowCST().Format("2006-01-02 15:04:05"),
		Scope: scope,
	}
	curSet := map[string]histDevice{}
	for _, d := range results {
		k := histKey(d)
		if k == "" {
			continue
		}
		hd := histDevice{Key: k, SN: d.SN, Model: d.Model, IPs: d.allIPs()}
		curSet[k] = hd
		cur.Devices = append(cur.Devices, hd)
	}

	old := loadHistory()
	if old == nil {
		saveHistory(cur)
		if len(cur.Devices) > 0 {
			fmt.Fprintf(os.Stderr, "\n[*] 首次扫描，已记录 %d 台设备（下次扫同一范围会自动对比新增/离线）\n",
				len(cur.Devices))
		}
		return
	}
	if old.Scope != scope {
		saveHistory(cur)
		fmt.Fprintf(os.Stderr, "\n[*] 上次扫描（%s，共 %d 台）的范围与本次不同，本次不做对比（已更新记录）\n",
			old.At, len(old.Devices))
		return
	}

	oldSet := map[string]histDevice{}
	for _, d := range old.Devices {
		oldSet[d.Key] = d
	}

	var added, gone []histDevice
	online := 0
	for k, d := range curSet {
		if _, ok := oldSet[k]; ok {
			online++
		} else {
			added = append(added, d)
		}
	}
	for k, d := range oldSet {
		if _, ok := curSet[k]; !ok {
			gone = append(gone, d)
		}
	}
	sort.Slice(added, func(i, j int) bool { return added[i].Key < added[j].Key })
	sort.Slice(gone, func(i, j int) bool { return gone[i].Key < gone[j].Key })

	fmt.Fprintf(os.Stderr, "\n[*] 与上次扫描（%s，同一范围）对比：在线 %d 台，新增 %d 台，离线 %d 台\n",
		old.At, online, len(added), len(gone))
	for _, d := range added {
		fmt.Fprintf(os.Stderr, "      [+] 新增 %s（%s）\n", orDash(d.SN), orDash(d.Model))
	}
	for _, d := range gone {
		fmt.Fprintf(os.Stderr, "      [-] 离线 %s（%s）  上次 IP %s\n",
			orDash(d.SN), orDash(d.Model), joinOrDash(d.IPs))
	}
	if len(added) == 0 && len(gone) == 0 {
		fmt.Fprintln(os.Stderr, "      设备清单与上次完全一致")
	}

	saveHistory(cur)
}
