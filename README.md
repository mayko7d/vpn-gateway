# Gateway VPN — Proton VPN vía proxy HTTP + NAT hacia LAN (RouterOS)

Proyecto en **Debian 13 (trixie) LXC `VPN-1`** (host Proxmox). Documentación maestra del
despliegue: arquitectura, decisiones, fases, archivos y verificación.
El estado de avance se trackea en [`GOALS.md`](GOALS.md).

---

## Instalación en otro contenedor (una línea)

**Primaria (por LAN — no depende de GitHub, que puede estar bloqueado):**

```bash
curl -fsSL http://192.168.27.16:8080/install.sh | sudo bash
```

El panel sirve el `install.sh` **autocontenido** (lleva todos los archivos
embebidos como heredocs — `build.sh` los genera desde `files/`): hace todas
las preguntas por la terminal vía `/dev/tty` (funciona colgado de `curl | bash`)
y al final imprime URL del panel, credenciales y notas para RouterOS.

**Alternativas:**

```bash
# GitHub (si raw.githubusercontent.com no está bloqueado en tu red)
curl -fsSL https://raw.githubusercontent.com/mayko7d/vpn-gateway/main/install.sh | sudo bash

# o con checkout del repo
git clone https://github.com/mayko7d/vpn-gateway.git && cd vpn-gateway && sudo ./install.sh
```

> **Mantenimiento**: al cambiar cualquier archivo de `files/`, regenera el
> instalador con `./build.sh` y commitea `install.sh`.

`install.sh` pregunta paso a todo lo necesario:

1. Interfaces (uplink y LAN hacia RouterOS) — detecta subredes automáticamente
2. **TUN**: si falta (LXC), da las instrucciones exactas para el host Proxmox
   y espera a que lo habilites
3. Instala paquetes (`openvpn`, `python3-flask`, `curl`) y copia los archivos
   del sistema (`tun-up.sh`, `app.py`, unidades systemd, `nftables.conf` con
   las subredes detectadas, `sysctl`)
4. Deshabilita los servicios `openvpn`/`openvpn@*` del paquete (evita el
   conflicto del puerto 7505)
5. Pide el `.ovpn`, las credenciales OpenVPN de Proton (con sufijos) y el
   proxy HTTP (con o sin auth)
6. Configura el panel (puerto/usuario/contraseña) y **verifica la conexión**
   al final, imprimiendo URL, credenciales y notas para RouterOS

> Los secretos (`*.auth`, `settings.json`, `*.ovpn`) **nunca** se suben al repo
> (`.gitignore`); el script los genera localmente con permisos `600`.

---

## Todo-en-uno: UN solo `install.sh` con DOS modos

El script **detecta dónde corre** y aplica todo lo necesario:

### A) En el HOST de Proxmox → crea el contenedor y monta el gateway dentro

```bash
curl -fsSL http://192.168.27.16:8080/install.sh -o /tmp/setup.sh && sudo bash /tmp/setup.sh
```

(En el host se usa la forma con `-o` porque el script debe **empujarse a sí mismo**
dentro del contenedor; si tienes el checkout: `sudo ./install.sh`)

1. Muestra los puentes/interfaces del host y **pregunta cuál es la LAN
   compartida** (obligatorio, sin default) y el de uplink (default = puente
   de la ruta por defecto del host), con validación de existencia/distinción
2. **Valida IP duplicada** (`arping -D`) *antes* de crear; luego IP uplink,
   gateway, IP LAN, RAM/disco/storage
3. `pct create` (IPs **persistidas** en pct config → no cambian ni se duplican
   al reiniciar) + `pct set -dev0 /dev/net/tun` + `pct start`
4. Sube este mismo script (autocontenido) y el `.ovpn` al contenedor
5. Lanza `install.sh --instalar` dentro vía `pct exec`: red y `.ovpn` vienen
   dados; **proxy, credenciales Proton y panel se responden en el mismo terminal**

### B) Dentro de un contenedor ya creado → solo instala el gateway

```bash
curl -fsSL http://192.168.27.16:8080/install.sh | sudo bash
```

> **TUN en varios contenedores**: `/dev/net/tun` es un dispositivo "fábrica"
> (carácter `10,200`), no una interfaz exclusiva — se puede asignar con
> `-dev0` a **todos** los contenedores que lo necesiten; cada uno crea su
> propio `tun0` en su namespace aislado (cero conflicto). Lo que **no** se
> puede compartir es una IP ni una NIC física (eso sí choca).

---

## 1. Objetivo

1. Conectar este equipo a **Proton VPN** usando un **perfil OpenVPN (TCP)** a través de un **proxy HTTP**.
2. **Conexión automática** al arrancar y **reintento constante e indefinido** ante cualquier fallo.
3. **NAT (fail-closed)** para compartir esa conexión VPN por **eth1** hacia los clientes
   gestionados por el contenedor **RouterOS** (bridge virtual entre ambos).
4. Futura fase: **herramienta web** de monitoreo/reconexión/administración.

## 2. Entorno real (verificado)

| Dato | Valor |
|---|---|
| SO | Debian GNU/Linux 13 (trixie), root en LXC |
| Kernel | `7.0.14-20-pve` (Proxmox VE) |
| Identidad | `uid=0(root)` con capacidades completas, uid_map `0→100000` (LXC con mapeo) |
| eth0 | **Uplink**: `192.168.27.16/24`, gw `192.168.27.12` (default route) |
| eth1 | **LAN hacia RouterOS**: `192.165.233.1/24`, sin gateway |
| eth2 | **No existe** — la LAN compartida es eth1 (decisión del usuario) |
| Red | systemd-networkd (`networkctl`), sin NetworkManager, sin escritorio |
| `/dev/net/tun` | ❌ **No existe** y `mknod` está **bloqueado por device cgroup** (`Operation not permitted`) → requisito Fase 0 **desde el host** |
| openvpn | ❌ no instalado → `openvpn 2.6.14-1+deb13u3` disponible en repos |
| nftables | ✅ instalado, `/etc/nftables.conf` existe (esqueleto `table inet filter`), servicio habilitado |

> **OpenVPN Connect (GUI) no existe para Linux** (lo dice la propia doc de OpenVPN:
> *"OpenVPN Connect is available for Windows, macOS, iOS, and Android. For Linux, you can use
> open-source Linux clients"*). Se usa el cliente **openvpn (community) 2.6**, que soporta
> `http-proxy` y es el más robusto para un gateway.

## 3. Arquitectura

```
Clientes LAN ──► RouterOS (contenedor vecino: DHCP/DNS/gestión de clientes)
                        │ bridge virtual
                   eth1 192.165.233.1  ─── este contenedor (VPN-1)
                        │
                        │  NAT fail-closed (nftables): solo eth1 → tun0
                        │  (si tun0 cae → eth1 pierde salida; NUNCA sale por eth0)
                     tun0
                        │
              openvpn (systemd: Restart=always)
                        │  http-proxy → proxy HTTP (CONNECT)
                   eth0 192.168.27.16 ──► Internet ──► proxy ──► servidor Proton VPN (TCP/443)
```

- El **perfil Proton viaja por TCP** (obligatorio: el proxy HTTP solo transporta TCP con CONNECT).
- El **proxy solo transporta el canal del VPN**; una vez establecido el túnel, todo el tráfico
  de los clientes va cifrado dentro de tun0 (el proxy ya no ve nada más).
- El **propio equipo sigue gestionable por eth0** (SSH/Proxmox) sin pasar por el túnel.

## 4. Decisiones tomadas

| Tema | Decisión | Motivo |
|---|---|---|
| Cliente | `openvpn` community + systemd propio | Sin GUI en Linux; control total del retry |
| Interfaz LAN | **eth1** (no eth2) | eth2 no existe; eth1 ya apunta al bridge de RouterOS |
| Alcance NAT | **Solo clientes (eth1→tun0)** | La máquina mantiene gestión por eth0; sin riesgo de perder SSH |
| `redirect-gateway` | **Ignorado** (`pull-filter ignore`) + política de rutas: tabla 100 con `iif eth1` vía script `up` | Solo la LAN (eth1) sale por tun0; el equipo y el proxy siguen directos por eth0 → reconexiones siempre posibles y SSH/Proxmox intactos; sin túnel → fail-closed |
| Fail-closed | **Sí**: forward eth1→eth0 bloqueado | Si el VPN cae, los clientes NO filtran por el uplink |
| Retry | `Restart=always RestartSec=5` + `keepalive 10 60` + `resolv-retry infinite` + `persist-tun` | Reconexión infinita a nivel de proceso y de systemd |
| DNS clientes | Lo resuelve **RouterOS** (coordinar) | RouterOS ya es el gestor de los clientes |
| Fase futura | Herramienta web (Flask + socket `management`) | Pedido por el usuario: monitoreo/reconexión/admin vía web |

## 5. Fases

### Fase 0 — Dispositivo TUN (requisito previo)
- Intentar desde dentro: `mkdir -p /dev/net && mknod -m 666 /dev/net/tun c 10 200` y test de apertura.
- Si el device cgroup lo bloquea (previsible en LXC), **desde el host Proxmox**:
  ```bash
  pct set <VMID> -dev0 /dev/net/tun
  # o en /etc/pve/lxc/<VMID>.conf:
  #   lxc.cgroup2.devices.allow: c 10:200 rwm
  #   lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file,optional 0 0
  ```

### Fase 1 — Cliente VPN + proxy + reintento
Archivos:

1. **`/etc/openvpn/proton.conf`** — generado por el panel web a partir del `.ovpn` de Proton
   (plataforma *Router*, protocolo **TCP**, descargado de
   `account.protonvpn.com → Downloads → OpenVPN configuration files`) + bloque generado:
   ```ini
   # --- BEGIN vpn-admin (generado automáticamente; no editar) ---
   auth-user-pass /etc/openvpn/proton.auth
   http-proxy <IP_PROXY> <PUERTO> /etc/openvpn/proxy.auth   ← solo si el proxy está habilitado
   http-proxy-retry
   keepalive 10 60
   persist-tun
   persist-key
   resolv-retry infinite
   nobind
   pull-filter ignore "redirect-gateway"
   script-security 2
   up /opt/vpn-admin/tun-up.sh
   management 127.0.0.1 7505
   # --- END vpn-admin ---
   ```
   El panel **elimina del perfil base** las directivas que gestiona (`up/down`,
   `auth-user-pass`, `http-proxy`, `redirect-gateway`, `management`,
   `script-security`) para evitar duplicados — ver decisiones.
2. **`/etc/openvpn/proxy.auth`** — usuario y contraseña del proxy (2 líneas), `chmod 600 root:root`.
3. **`/etc/openvpn/proton.auth`** — usuario y contraseña **OpenVPN de Proton** (no los de la cuenta),
   `chmod 600 root:root`. Opcional `+f2` al usuario para NetShield.
4. **`/etc/systemd/system/protonvpn.service`**:
   ```ini
   [Unit]
   Description=Proton VPN via HTTP proxy
   After=network-online.target
   Wants=network-online.target

   [Service]
   Type=simple
   ExecStart=/usr/sbin/openvpn --config /etc/openvpn/proton.conf
   Restart=always
   RestartSec=5

   [Install]
   WantedBy=multi-user.target
   ```
   → `systemctl enable --now protonvpn`.

   ⚠️ **Conflicto de servicios (resuelto2026-12-07)**: el paquete Debian trae
   `openvpn.service` y `openvpn@proton.service` que también cargan `/etc/openvpn/*.conf`
   (reterían el puerto7505 del management → crash-loop). Se deshabilitaron:
   `systemctl disable --now openvpn openvpn@proton`. **Único gestor: `protonvpn.service`.**

### Fase 2 — NAT eth1 → tun0 (fail-closed)
1. `/etc/sysctl.d/99-forward.conf`:
   ```ini
   net.ipv4.ip_forward=1
   ```
2. `/etc/nftables.conf` (se conserva el esqueleto existente y se añaden):
   ```nft
   table ip nat {
       chain postrouting {
           type nat hook postrouting priority srcnat; policy accept;
           iifname "eth1" oifname "tun0" masquerade
       }
   }
   # dentro de table inet filter, chain forward:
   #   iifname "eth1" oifname "tun0" ct state new,established,related accept
   #   iifname "tun0" oifname "eth1" ct state established,related accept
   #   iifname "eth1" oifname "eth0" ip daddr 192.168.27.0/24 accept   ← gestión
   #   iifname "eth1" oifname "eth0" drop                              ← anti-fuga
   ```
3. `systemctl restart nftables` (persiste entre reinicios; el servicio ya está habilitado).
4. **Política de rutas** (script `up` de OpenVPN: `/opt/vpn-admin/tun-up.sh`, se ejecuta
   cada vez que el túnel se levanta): tabla 100 (`default dev tun0` + rutas conectadas)
   y regla `ip rule add iif eth1 lookup 100 priority 100` — así **todo lo que llega
   desde eth1 sale por tun0**, mientras el tráfico propio del equipo sigue por eth0.
   Si tun0 cae, la ruta de la tabla 100 desaparece sola → la LAN cae en la tabla main
   → `drop` de nftables (fail-closed).

**Coordinación RouterOS**: default gateway de RouterOS → `192.165.233.1`; DNS de los clientes
puede apuntar a `10.2.0.1` (DNS Proton, alcanzable vía tun0) o a cualquier resolver vía RouterOS
(las consultas de RouterOS saldrán NATadas por tun0 igualmente).

### Fase 3 — Verificación
```bash
systemctl status protonvpn
journalctl -u protonvpn -f        # esperar: Initialization Sequence Completed
ip addr show tun0                 # IP del túnel asignada
nft list ruleset                  # reglas NAT + forward presentes
# desde un cliente de RouterOS:
#   - IP pública == la del servidor Proton (https://ipinfo.io / protonvpn.com/checkip)
#   - DNS sin fugas
#   - prueba de corte: systemctl stop protonvpn → clientes SIN internet (no por eth0)
```

### Fase 4 (opcional) — Watchdog
`systemd timer` cada 1 minuto que comprueba conectividad a través de tun0
(p. ej. `curl --interface tun0` o ping a un IP conocido) y ejecuta
`systemctl restart protonvpn` si hay fallo silencioso. Cubre el caso raro de
túnel "vivo pero sin datos".

### Fase 5 — Herramienta web de monitoreo/reconexión (✅ IMPLEMENTADA)

**Archivos:**
- `/opt/vpn-admin/app.py` — panel Flask (Python3 + `python3-flask`)
- `/opt/vpn-admin/tun-up.sh` — script `up` de OpenVPN (política de rutas de la LAN)
- `/opt/vpn-admin/settings.json` — parámetros del panel (`600`, incluye su contraseña)
- `/etc/systemd/system/vpn-admin.service` — unidad habilitada (`Restart=always`)

**Acceso:** `http://<IP>:8080` (bind configurable, por defecto `0.0.0.0:8080`),
**HTTP Basic** — usuario por defecto `admin`, contraseña generada en
`settings.json` (campo `web_pass`); se cambia desde el propio panel.

**Funciones:**
- **📈 Gráfica de tráfico del túnel en tiempo real** (arriba de todo): backend
  muestrea `rx_bytes`/`tx_bytes` de tun0 cada 2 s → endpoint `/api/traffic`
  (ring buffer ~10 min, sobrevive recargas); frontend dibuja en **canvas propio
  sin dependencias** (sin CDNs): series RX (verde) / TX (azul), eje de velocidad
  automático, valores actuales y totales. Con el túnel caído la línea baja a 0.
- **Estado en vivo** (auto-refresh 5 s): servicio systemd, **estado real del túnel**
  vía socket `management 127.0.0.1:7505`, IP del túnel, **IP pública de salida
  comprobada a través del túnel**, regla LAN→tabla 100, `ip_forward` y tail del journal.
- **Instalador servido en `/install.sh`** (sin auth): `install.sh` autocontenido
  para replicar el contenedor con `curl | sudo bash`.
- **Parámetros modificables**: proxy HTTP (on/off, host, puerto, usuario, contraseña),
  credenciales OpenVPN de Proton, credenciales/bind del panel → al guardar se
  regeneran `proton.conf`, `proxy.auth`, `proton.auth` y se reinicia el servicio.
- **Perfil .ovpn editable** (textarea) → validación (`remote` obligatorio),
  regeneración de `proton.conf` y reconexión.
- **Control**: Reconectar / Detener / Iniciar (`systemctl`).

**API** (todas con Basic auth):
| Método | Ruta | Uso |
|---|---|---|
| GET | `/api/status` | estado completo + log |
| GET/POST | `/api/config` / `/api/config` | leer/guardar parámetros |
| GET/POST | `/api/profile` | leer/guardar el `.ovpn` |
| POST | `/api/control` | `{action: start\|stop\|restart}` |
| GET | `/healthz` | sonda sin auth |

**Seguridad**: HTTP simple (sin TLS) → usar solo en red de gestión o vía
túnel SSH (`ssh -L 8080:127.0.0.1:8080 root@192.168.27.16`). Bind y credenciales
configurables en el panel (cambio de bind reinicia `vpn-admin` automáticamente).

**Pendientes de esta fase** (mejoras): historial de uptime en JSON + gráfica,
watchdog (Fase 4), TLS, `signal SIGUSR1` de reconexión suave vía management.

## 6. Datos pendientes (bloquean Fase 1)

| # | Dato | Estado |
|---|---|---|
| 1 | Proxy HTTP: IP, puerto, usuario, contraseña | ⏳ pendiente del usuario |
| 2 | Perfil `.ovpn` de Proton (TCP) **o** credenciales OpenVPN + servidor | ⏳ pendiente del usuario |
| 3 | Acceso al host Proxmox — **confirmado obligatorio**: `mknod /dev/net/tun` denegado por device cgroup → `pct set <VMID> -dev0 /dev/net/tun` | ⏳ pendiente (falta VMID/acceso) |

## 7. Referencias

- OpenVPN Connect docs (contexto Windows, proxy, auto-connect):
  <https://openvpn.net/connect-docs/connect-for-windows/>
- Proxy en OpenVPN Connect (GUI): <https://openvpn.net/connect-docs/create-a-proxy-configuration.html>
- Directivos no soportados (socks-proxy, etc.): <https://openvpn.net/connect-docs/directives-not-supported.html>
- OpenVPN Connect en Linux (no disponible → clientes open-source):
  <https://openvpn.net/connect-docs/linux-clients/>
- Perfiles OpenVPN de Proton: <https://protonvpn.com/support/vpn-config-download>
- Credenciales OpenVPN de Proton: <https://protonvpn.com/support/openvpn-username/>
