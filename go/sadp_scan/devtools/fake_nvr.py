#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""sadp_scan 本地联调用的模拟设备（无需真实 NVR）。

绑定 127.0.0.2 与 127.0.0.3 的 UDP 37020，收到 <Probe> 就回 <ProbeMatch>，
模拟"一台双网口 NVR"：两个网口 IP 不同、序列号相同，用于验证：

  - 报文解析（全部字段）
  - 双网口按序列号聚合
  - CSV / JSON 导出
  - 扫描历史对比

用法：
    python3 fake_nvr.py            # 前台运行，Ctrl+C 退出

    另开一个终端：
    ./sadp_scan -ip 127.0.0.2,127.0.0.3 -timeout 3 -detail

注意：两个 127.0.0.x 地址在 Linux 上天然可用（loopback 段），无需额外配置网卡。
"""
import socket
import threading
import sys

BASE = """<?xml version="1.0" encoding="UTF-8" ?>
<ProbeMatch>
<Uuid>E3EB47DB-876D-4C83-819B-DB81748CBA90</Uuid>
<Types>inquiry</Types>
<DeviceType>200734</DeviceType>
<DeviceDescription>DS-7608N-K2</DeviceDescription>
<DeviceSN>DS-7608N-K220200101CCRR001122334455WCVU</DeviceSN>
<CommandPort>8000</CommandPort>
<HttpPort>80</HttpPort>
<SDKOverTLSPort>8443</SDKOverTLSPort>
<MAC>{mac}</MAC>
<IPv4Address>{ip}</IPv4Address>
<IPv4SubnetMask>255.255.255.0</IPv4SubnetMask>
<IPv4Gateway>{gw}</IPv4Gateway>
<IPv6Address>fe80::211:22ff:fe33:4455</IPv6Address>
<AnalogChannelNum>0</AnalogChannelNum>
<DigitalChannelNum>64</DigitalChannelNum>
<SoftwareVersion>V5.12.002build 260407</SoftwareVersion>
<DSPVersion>V5.0, build 260203</DSPVersion>
<BootTime>2024-01-01 08:00:00</BootTime>
<OEMInfo>N/A</OEMInfo>
<Activated>true</Activated>
<DeviceLock>true</DeviceLock>
<Encrypt>true</Encrypt>
<SpecificDeviceType>HIK</SpecificDeviceType>
<EZVIZBindStatus>2</EZVIZBindStatus>
</ProbeMatch>"""


def serve(bind_ip, ip, mac, gw):
    body = BASE.format(ip=ip, mac=mac, gw=gw).encode()
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind((bind_ip, 37020))
    print(f"[fake] listening on {bind_ip}:37020 -> reply {ip} mac {mac}", flush=True)
    while True:
        try:
            data, addr = s.recvfrom(65535)
        except KeyboardInterrupt:
            return
        except Exception as e:  # noqa: BLE001
            print(f"[fake] {bind_ip} recv error: {e}", flush=True)
            return
        if b"inquiry" in data:
            s.sendto(body, addr)


# 同一台 NVR 的两个网口，分别从两个来源回包
jobs = [
    ("127.0.0.2", "192.168.1.64", "00-11-22-33-44-55", "192.168.1.1"),
    ("127.0.0.3", "192.168.0.64", "00-11-22-33-44-56", "192.168.0.1"),
]

for j in jobs:
    threading.Thread(target=serve, args=j, daemon=True).start()

try:
    threading.Event().wait()
except KeyboardInterrupt:
    sys.exit(0)
