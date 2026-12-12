# Captive Portal 探测响应（2026-12-12）

板子上 `/www/` 下三个文件 + uhttpd 一条配置，让所有平台的「网络是否可达」探测都能拿到期望的响应。
背景见 `05-docs/STATE.md` 的「2026-12-12 又无互联网连接」章节。

## 部署

```sh
# 1) Windows NCSI
printf 'Microsoft Connect Test' > /www/connecttest.txt

# 2) Apple
printf '<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>\n' > /www/hotspot-detect.html

# 3) Android / MIUI / OPPO / vivo / 华为 的 generate_204（需要真 204，静态文件做不到）
cat > /www/cgi-bin/probe204 <<'EOF'
#!/bin/sh
printf "Status: 204 No Content\r\n\r\n"
EOF
chmod +x /www/cgi-bin/probe204
uci set uhttpd.main.error_page="/cgi-bin/probe204"
uci commit uhttpd
/etc/init.d/uhttpd restart

# 4) DNS 劫持（本来就有，保留手机厂商标的；Windows 的只留 connecttest）
#    dns.msftncsi.com 要删掉，让它解析到 131.107.255.255
uci del_list dhcp.@dnsmasq[0].address="/dns.msftncsi.com/192.168.1.1"
uci add_list dhcp.@dnsmasq[0].address="/www.msftconnecttest.com/192.168.1.1"
uci commit dhcp
/etc/init.d/dnsmasq restart
```

## 验收

```sh
# Windows 侧（npm 用 curl，busybox wget 没有 -S）
curl -s -w "HTTP=%{http_code}\n" http://www.msftconnecttest.com/connecttest.txt   # 200 + Microsoft Connect Test
curl -s -o NUL -w "HTTP=%{http_code}\n" http://connect.rom.miui.com/generate_204  # 204
curl -s -o NUL -w "HTTP=%{http_code}\n" http://captive.apple.com/hotspot-detect.html  # 200
```

## 副作用

客户端会**始终显示"已连接互联网"**，即使上游真断。要判断真实连通性：

```sh
ping -c 2 172.16.255.254
grep -c "69.8.140.87" /proc/net/nf_conntrack
```
