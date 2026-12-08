# GOALS — Checklist de despliegue

> Se actualiza conforme se avanza. Detalle técnico en [`README.md`](README.md).
> Leyenda: ☑ hecho · ◐ en curso · ☐ pendiente · ⛔ bloqueado

| ID | Goal | Estado | Notas / evidencia |
|----|------|--------|--------------------|
| G0 | Documentación del proyecto (README + GOALS) | ☑ | `/root/vpn-gateway/README.md`, `GOALS.md` |
| G1 | Dispositivo `/dev/net/tun` disponible en el contenedor | ⛔ | `mknod` **denegado** por device cgroup (`Operation not permitted`) → requiere desde host: `pct set <VMID> -dev0 /dev/net/tun` (VMID no visible desde dentro) |
| G2 | Cliente `openvpn` instalado | ☑ | `OpenVPN 2.6.14 x86_64` instalado desde repos Debian |
| G3 | Perfil Proton (TCP) + credenciales + proxy HTTP configurados | ☑ | Proxy **`192.168.100.23:3128` sin auth** configurado desde el panel; handshake confirma salida vía proxy: `Peer Connection Initiated with [AF_INET]192.168.100.23:3128` |
| G4 | Servicio systemd `protonvpn` habilitado con reintento infinito | ☑ | Unidad creada + `enable`; `Restart=always RestartSec=5` demostrado en journal (*restart counter*), reintento constante contra el servidor |
| G5 | Túnel verificado (`Initialization Sequence Completed`, IP pública = Proton) | ☑ | **Vía proxy**: `Initialization Sequence Completed` + descarga10MB = **742 kbps** (antes0) + IP pública vía túnel **`149.88.17.145`** (checkip.amazonaws.com) + **0 resets** desde 01:21 |
| G6 | NAT eth1→tun0 + ip_forward + reglas fail-closed activas | ☑ | `/etc/nftables.conf` + `/etc/sysctl.d/99-forward.conf`; verificado con `nft list ruleset` (forward + masquerade activos, `ip_forward=1`) |
| G7 | Verificación desde cliente RouterOS (IP Proton, sin fugas, prueba de corte) | ⛔ | Depende de G5 + G6 + default-gw en RouterOS → 192.165.233.1 |
| G8 | (Opcional) Watchdog systemd timer anti-fallo silencioso | ☐ | Fase 4 |
| G9 | Herramienta web de monitoreo/reconexión/admin | ☑ | Panel Flask activo (`vpn-admin.service`, :8080, Basic auth `admin`/`mya`): **gráfica de tráfico en tiempo real** (muestreo 2 s → `/api/traffic`, canvas sin dependencias), estado vivo (servicio + túnel vía management + IP pública + log), edición de proxy/credenciales/perfil con regeneración de configs, control start/stop/restart, e **instalador autocontenido servido en `/install.sh`**. Repo: `github.com/mayko7d/vpn-gateway` (público, sin secretos; `build.sh` regenera install.sh desde `files/`). Nota: `raw.githubusercontent.com` está bloqueado en esta red → bootstrap primario vía panel. |
| G10 | Todo-en-uno: crear contenedor + instalar desde el host | ☑ | **Unificado en `install.sh`** (dos modos por detección: con `pct` → modo host: pregunta explícitamente el bridge de la LAN compartida (sin default), `pct create` con IPs persistentes, `pct set -dev0` TUN, `pct start`, self-push + `.ovpn`, `pct exec --instalar` interactivo por stdin; sin `pct` → solo instala). **Sin dependencias de paquetes en el host** (validación de duplicados solo dentro del contenedor vía apt). Smoke test con stubs de pct/pvesm/pveam ✓ — cazo bugs en el camino (`-eq0`, `pipefail`+arping, `__tty =1`, parsing `ReceivedN`). Plantilla nftables sincronizada con todos los ajustes (IPv6 reject + counters). TUN compartible entre contenedores. |

## Acceso al panel web (Fase 5)

- **URL**: `http://192.168.27.16:8080` (o desde tu máquina: `ssh -L 8080:127.0.0.1:8080 root@192.168.27.16` → `http://127.0.0.1:8080`)
- **Usuario**: `admin` · **Contraseña**: `mya` (también en `/opt/vpn-admin/settings.json` → `web_pass`; cambiable desde el panel)

## Bloqueos abiertos

1. ~~Datos proxy HTTP~~ ✅ `192.168.100.23:3128` sin auth — configurado y verificado (G3/G5).
2. ~~Host Proxmox / TUN~~ ✅ resuelto (`pct set <VMID> -dev0 /dev/net/tun`).
3. **G7 (último)**: prueba desde un cliente de RouterOS — requiere gateway de RouterOS
   → `192.165.233.1` y DNS (p. ej. `10.98.0.1`), luego verificar IP pública + prueba de corte.

## Nota operativa: conflicto de servicios openvpn (2026-12-07)

El paquete Debian instala `openvpn.service`/`openvpn@proton.service`, que **también** levanta
`/etc/openvpn/*.conf` — retenía el puerto `7505` (management) y provocaba crash-loop de
`protonvpn.service` (falso "sin túnel" mientras la huérfana respondía al panel).
**Resuelto**: `systemctl disable --now openvpn openvpn@proton` — el único gestor es
nuestra unidad `protonvpn.service`.

## Evidencia de conexión (2026-12-06)

- TCP+TLS a `149.102.224.162:443` (`node-us-227.protonvpn.net`) → `Peer Connection Initiated`
- Credenciales válidas: `PUSH_REPLY,redirect-gateway ipv6 def1,...,ifconfig 10.98.0.14 255.255.0.0,...`
  (el `redirect-gateway` del push lo descarta el `pull-filter ignore` de la config)
- TUN habilitado desde el host (`pct set <VMID> -dev0 /dev/net/tun`) → túnel arriba:
  `Initialization Sequence Completed`, tun0 con IP (10.98.0.x/16), tabla100 + regla `iif eth1` activas

## Diagnóstico de ruta (2026-12-06) — hallazgo clave

**Rate-limiter específico hacia la IP del entry Proton `149.102.224.162`** (~6 pps sostenidos,
indiferente al tamaño del paquete):

| Test | Resultado |
|---|---|
| Ráfaga20 pps → gateway /1.1.1.1 | 0% /2% pérdida ✓ |
| Ráfaga20 pps → entry Proton | **70-74% pérdida** ✗ |
| Ráfaga1 pps → entry Proton | **0%** (50/50) ✓ |
| Descarga directa eth0 10MB | 1,6 Mbps ✓ (uplink sano) |
| Descarga por túnel TCP o UDP | **0 bytes** ✗ |
| Petición pequeña por túnel | pasa ✓ (va a baja tasa) |

**Efecto**: el canal de control (pings cada10 s) pasa → sesión establece; el flujo de datos
excede el presupuesto de tasa → pérdidas masivas (65% retransmisión) → stall → servidor envía
`Connection reset` cada ~2 min → ciclo. El auto-check de IP del panel (TLS cada5 s) agravaba
el problema → hecho **manual** (botón) en el panel.

**Solución prevista**: el **proxy HTTP** pedido desde el inicio — cambia el destino de
nuestros paquetes (la red ya no ve tráfico hacia Proton) y la IP que Proton ve (límite
por-IP no aplica). Fallback: perfil **UDP** (pasa a baja tasa) si el proxy no resuelve.
