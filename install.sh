#!/usr/bin/env bash
# =============================================================================
# install.sh — Replicador interactivo del gateway VPN
#
#   Proton VPN (perfil .ovpn) + proxy HTTP + NAT hacia la LAN (RouterOS)
#   + panel web de monitoreo/reconexión.
#
# Pensado para Debian13 (LXC/Proxmox); funciona en Debian/Ubuntu limpio.
#
# Uso (copia y pega):
#   curl -fsSL https://raw.githubusercontent.com/mayko7d/vpn-gateway/main/install.sh | sudo bash
#
# o desde un checkout del repo:
#   sudo ./install.sh
#
# Pregunta todo lo necesario: interfaces, TUN, perfil, credenciales Proton,
# proxy, panel... y verifica la conexión al final.
# =============================================================================
set -euo pipefail

GRN=$'\e[32m'; RED=$'\e[31m'; YLW=$'\e[33m'; CYN=$'\e[36m'; RST=$'\e[0m'
ok()   { echo "${GRN}[OK]${RST} $*"; }
warn() { echo "${YLW}[!]${RST} $*"; }
err()  { echo "${RED}[X]${RST} $*" >&2; }
die()  { err "$@"; exit 1; }

# Todas las preguntas van a /dev/tty: imprescindible para "curl | bash",
# donde stdin es el propio script.
prompt() { # prompt VAR "pregunta" ["default"] ["hide"]
  local __var="$1" __q="$2" __def="${3:-}" __hide="${4:-}"
  #1) si la variable ya viene del entorno (bootstrap desde el host con
  #    pct exec), no se pregunta y se usa tal cual
  if [ -n "${!__var:-}" ]; then return 0; fi
  local __val="" __p
  if [ -n "$__def" ]; then
    __p="$__q${CYN}[$__def]${RST}: "
  else
    __p="$__q: "
  fi
  #2) si hay terminal propia (/dev/tty) se usa; si no (pct exec, pipe...),
  #    se lee de stdin — asi el host puede alimentar las respuestas
  local __tty=0
  { : < /dev/tty; } 2>/dev/null && __tty=1
  if [ "$__hide" = "hide" ]; then
    if [ "$__tty" = 1 ]; then
      IFS= read -r -s -p "$__p" __val < /dev/tty || die "Sin terminal para preguntar: $__q"
    else
      IFS= read -r -s -p "$__p" __val || die "Sin terminal ni stdin para preguntar: $__q"
    fi
    echo
  else
    if [ "$__tty" = 1 ]; then
      IFS= read -r -p "$__p" __val < /dev/tty || die "Sin terminal para preguntar: $__q"
    else
      IFS= read -r -p "$__p" __val || die "Sin terminal ni stdin para preguntar: $__q"
    fi
  fi
  if [ -z "$__val" ]; then __val="$__def"; fi
  printf -v "$__var" '%s' "$__val"
}

[ "$(id -u)" -eq 0 ] || die "Ejecuta como root (sudo)."

# ===========================================================================
# MODO HOST (Proxmox): detectado si existe pct y NO estamos en un contenedor.
# Crea el contenedor (IPs persistentes + TUN automatico + arranque) y lanza
# la instalacion DENTRO con --instalar (las respuestas van por este terminal).
# Si no hay pct (estamos dentro de un contenedor) -> modo instalador normal.
# ===========================================================================
if [ "${1:-}" != "--instalar" ] && command -v pct >/dev/null 2>&1 \
   && ! systemd-detect-virt 2>/dev/null | grep -q lxc; then
  echo
  echo "=== Modo HOST detectado (Proxmox) — creacion completa del gateway ==="
  echo
  prompt VMID "VMID del nuevo contenedor (num, libre)" ""
  [[ "${VMID:-}" =~ ^[0-9]+$ ]] || die "VMID invalido: '$VMID'"
  if pct status "$VMID" >/dev/null 2>&1; then
    die "El VMID $VMID ya existe (pct status OK). Elige otro."
  fi
  prompt CTHOST "Hostname" "vpn-gateway"

  # --- puentes: se listan los reales y se PREGUNTA cual es la LAN compartida
  #     (obligatorio, sin default a ciegas); el uplink se detecta de la
  #     ruta por defecto del host ---
  BRIDGES=$(for d in /sys/class/net/*; do if [ -d "$d/bridge" ]; then basename "$d"; fi; done | tr '\n' ' ')
  if [ -z "${BRIDGES// /}" ]; then
    BRIDGES=$(ls /sys/class/net | tr '\n' ' ')
    warn "No se detectaron puentes - interfaces disponibles: $BRIDGES"
  fi
  GW_DEV=$(ip route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev") print $(i+1)}' | head -1)
  GW_DEF=$(ip route show default 2>/dev/null | awk '/default/{print $3; exit}')
  echo "  Puentes/interfaces del host: $BRIDGES"
  [ -n "$GW_DEV" ] && echo "  El host sale a Internet por: $GW_DEV"

  prompt BR1 "Bridge de la LAN COMPARTIDA (el que se reparte con RouterOS/contenedores)" ""
  [ -n "${BR1:-}" ] || die "Tienes que indicar el bridge de la LAN compartida."
  prompt BR0 "Bridge del UPLINK (Internet)" "${GW_DEV:-}"
  [ -n "${BR0:-}" ] || die "Tienes que indicar el bridge de uplink."
  if [ "$BR0" = "$BR1" ]; then
    die "Uplink y LAN no pueden ser el mismo bridge ('$BR0')."
  fi
  for b in "$BR0" "$BR1"; do
    if [ ! -e "/sys/class/net/$b" ]; then
      die "El interface '$b' no existe en el host. Disponibles: $BRIDGES"
    elif [ ! -d "/sys/class/net/$b/bridge" ]; then
      warn "'$b' no parece un bridge (pct puede rechazarlo como bridge=...)"
    fi
  done
  if [ -n "$GW_DEV" ] && [ "$BR1" = "$GW_DEV" ]; then
    warn "Ojo: '$BR1' (la LAN compartida) es por donde el host sale a Internet."
  fi
  prompt GW "Gateway del uplink (vacio = el del host: ${GW_DEF:-ninguno})" "${GW_DEF:-}"
  prompt IP0 "IP uplink del contenedor en CIDR (ej. 192.168.27.16/24)" ""
  [ -n "${IP0:-}" ] || die "Falta la IP uplink (CIDR)."
  prompt IP1 "IP LAN del contenedor en CIDR (ej. 192.168.137.1/24)" "192.168.137.1/24"

  prompt MEM    "RAM (MB)" "1024"
  prompt SWAP   "Swap (MB)" "512"
  prompt CORES  "vCores" "2"
  prompt ROOTGB "Disco root (GB)" "8"

  # anti-IP-duplicada ANTES de crear (el incidente de la .15)
  IP0_ADDR=${IP0%%/*}
  if command -v arping >/dev/null 2>&1; then
    DUPN=$(arping -D -I "$BR0" -c 2 -w 3 "$IP0_ADDR" 2>/dev/null | awk '/Received/{n=$0; sub(/.*Received/,"",n); sub(/[^0-9].*/,"",n); print n}' || true)
    if [ -n "$DUPN" ] && [ "$DUPN" -gt 0 ]; then
      warn "IP DUPLICADA: otro dispositivo ya responde por $IP0_ADDR en $BR0."
      prompt DUP_OK "¿Ya esta corregido en la red? Continuar? (s/N)" "N"
      [[ "$DUP_OK" =~ ^[sS] ]] || die "Corrige la IP y vuelve a ejecutar."
    else
      ok "Sin IP duplicada para $IP0_ADDR"
    fi
  else
    warn "arping no disponible: validacion de duplicados omitida (apt install iputils-arping)"
  fi

  STORE_DEF=$(pvesm status --content rootfs 2>/dev/null | awk 'NR>1 && $3=="active"{print $1; exit}')
  prompt STORAGE "Storage para rootfs y template" "${STORE_DEF:-local-lvm}"
  pveam update >/dev/null 2>&1 || true
  AVAIL=$(pveam available --section system 2>/dev/null | awk '/debian-13-standard/{print $1}' | tail -1 || true)
  [ -n "$AVAIL" ] || AVAIL=$(pveam available --section system 2>/dev/null | awk '/debian-1[23]-standard/{print $1}' | tail -1 || true)
  [ -n "$AVAIL" ] || die "No hay templates Debian disponibles en pveam."
  if ! pveam list "$STORAGE" 2>/dev/null | grep -q "$AVAIL"; then
    ok "Descargando template $AVAIL en $STORAGE ..."
    pveam download "$STORAGE" "$AVAIL"
  fi
  TPL="$STORAGE:vztmpl/$AVAIL"

  NET0="name=eth0,bridge=$BR0,ip=$IP0"
  [ -n "${GW:-}" ] && NET0="$NET0,gw=$GW"
  ok "Creando contenedor $VMID ($CTHOST): eth0=$IP0 · eth1=$IP1"
  pct create "$VMID" "$TPL" --hostname "$CTHOST" \
    --net0 "$NET0" --net1 "name=eth1,bridge=$BR1,ip=$IP1" \
    --memory "$MEM" --swap "$SWAP" --cores "$CORES" \
    --rootfs "$STORAGE:$ROOTGB" --ostype debian
  pct set "$VMID" -dev0 /dev/net/tun
  ok "TUN habilitado (-dev0) · IPs persistidas en pct config (no cambian al reiniciar)"
  pct start "$VMID"
  ok "Contenedor arrancado (esperando servicios de red...)"
  sleep 5

  # llevar ESTE mismo script al contenedor (autocontenido, con los archivos embebidos)
  SELF="${BASH_SOURCE[0]:-}"
  SELF="$(readlink -f "$SELF" 2>/dev/null || echo "$SELF")"
  if [ -f "$SELF" ]; then
    SRC="$SELF"
  else
    prompt PANEL_URL "URL del panel para bajarse install.sh" "http://192.168.27.16:8080"
    SRC="/tmp/vpn-setup-$$.sh"
    curl -fsSL "$PANEL_URL/install.sh" -o "$SRC" \
      || die "No se pudo descargar $PANEL_URL/install.sh"
  fi
  pct push "$VMID" "$SRC" /root/install.sh 0755
  ok "install.sh dentro del contenedor"

  while true; do
    prompt OVPN_HOST "Ruta del .ovpn de Proton en ESTE host" ""
    if [ -f "${OVPN_HOST:-}" ]; then break; fi
    err "No existe: ${OVPN_HOST:-"(vacio)"}"
  done
  pct push "$VMID" "$OVPN_HOST" /root/client.ovpn 0600
  ok ".ovpn copiado al contenedor"

  echo
  echo "=== Instalador DENTRO del contenedor (responde aqui mismo) ==="
  echo "    eth0/eth1 y el .ovpn vienen dados; faltan: proxy, credenciales y panel"
  echo "--------------------------------------------------------------------"
  pct exec "$VMID" -- env WAN=eth0 LAN=eth1 OVPN=/root/client.ovpn bash /root/install.sh --instalar
  echo "--------------------------------------------------------------------"
  CTIP=$(pct exec "$VMID" -- sh -c 'ip -4 -o addr show dev eth0 | awk "{print \$4}"' | cut -d/ -f1)
  echo
  ok "TODO LISTO — contenedor $VMID ($CTHOST) con el gateway VPN dentro"
  echo "    Panel : http://${CTIP}:8080"
  echo "    TUN   : habilitado en pct config"
  echo "    Verif : pct exec $VMID -- journalctl -u protonvpn -n 20 --no-pager"
  exit 0
fi

# --------------------------------------------------- archivos (locales o embebidos)
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-.}")" && pwd 2>/dev/null || pwd)"
if [ -d "$HERE/files" ]; then
  FILES="$HERE/files"
  echo "Usando archivos locales: $FILES"
else
  FILES="$(mktemp -d /tmp/vpn-gateway-files.XXXXXX)"
  echo "--- Escribiendo archivos embebidos en $FILES ---"
cat > "$FILES/tun-up.sh" <<'EOF_tun_up_sh'
#!/bin/sh
# tun-up.sh — script "up" de OpenVPN (se ejecuta cada vez que el túnel se levanta)
#
# Política de rutas: el tráfico que LLEGA desde la LAN (hacia RouterOS) sale
# por el túnel mediante la tabla100. El tráfico propio del equipo NO se toma
# (sigue por el uplink) y el proxy siempre es accesible directamente.
#
# Si tun0 desaparece, la ruta por defecto de la tabla100 se elimina sola
# (el kernel la purga al borrar el dispositivo) y el tráfico de la LAN cae
# en la tabla main -> uplink -> regla "drop" de nftables (fail-closed).
#
# Interfases: /etc/vpn-gateway.conf define WAN (uplink) y LAN (hacia RouterOS).
# Valores por defecto: WAN=eth0 LAN=eth1 (compatibles con el primer despliegue).
#
# NOTA: iproute2 rechaza direcciones con bits de host (192.168.1.1/24) con
# "Invalid prefix for given prefix length" -> se convierte a red con python3.

[ -f /etc/vpn-gateway.conf ] && . /etc/vpn-gateway.conf
WAN="${WAN:-eth0}"
LAN="${LAN:-eth1}"

dev="${dev:-tun0}"

# Ruta por defecto de la tabla100 -> túnel
ip route replace default dev "$dev" table 100

# Convierte a.b.c.d/len en su red a.b.c.x/len (best effort, nunca fatal)
to_net() {
	python3 -c 'import ipaddress,sys;print(ipaddress.ip_network(sys.argv[1],strict=False))' "$1" 2>/dev/null
}

lan=$(ip -4 -o addr show dev "$LAN" 2>/dev/null | awk '{print $4}' | head -n1)
if [ -n "$lan" ]; then
	net=$(to_net "$lan")
	[ -n "$net" ] && ip route replace "$net" dev "$LAN" table 100
fi

mgmt=$(ip -4 -o addr show dev "$WAN" 2>/dev/null | awk '{print $4}' | head -n1)
if [ -n "$mgmt" ]; then
	net=$(to_net "$mgmt")
	[ -n "$net" ] && ip route replace "$net" dev "$WAN" table 100
fi

# Regla de política: todo lo que entra por la LAN consulta la tabla100
# (solo se añade una vez; sobrevive a las reconexiones)
ip rule show | grep -q "iif $LAN" || ip rule add iif "$LAN" lookup 100 priority 100

# Ruta al LAN de clientes detrás de RouterOS (CLIENT_NET via LAN_PEER).
# Sin ella las respuestas salen por el uplink (gateway que se "duerme"
# periodicamente) y el panel deja de responder aunque esté vivo.
if [ -n "${CLIENT_NET:-}" ] && [ -n "${LAN_PEER:-}" ]; then
	ip route replace "$CLIENT_NET" via "$LAN_PEER" dev "$LAN"
fi

exit 0
EOF_tun_up_sh
cat > "$FILES/app.py" <<'EOF_app_py'
#!/usr/bin/env python3
"""
VPN Admin — panel web sencillo para el gateway VPN (Proton VPN + proxy HTTP).

Funciones:
  - Estado en vivo: servicio systemd, estado real del túnel (socket management),
    IP del túnel, IP pública de salida (vía túnel), log reciente.
  - Parámetros editables: proxy (host/puerto/credenciales), credenciales
    OpenVPN de Proton, credenciales y bind del propio panel.
  - Perfil .ovpn editable (se regenera /etc/openvpn/proton.conf).
  - Control: iniciar / detener / reiniciar el servicio protonvpn.

Archivos:
  /opt/vpn-admin/settings.json     parámetros (600)
  /etc/openvpn/proton-profile.ovpn perfil base del usuario
  /etc/openvpn/proton.conf         generado (perfil + bloque vpn-admin)
  /etc/openvpn/{proxy,proton}.auth generados (2 líneas: usuario / contraseña)

Se ejecuta como servicio systemd `vpn-admin.service` (root).
"""
import json
import os
import re
import secrets
import socket
import subprocess
import threading
import time
from collections import deque

from flask import Flask, Response, jsonify, render_template_string, request

BASE = "/opt/vpn-admin"
SETTINGS_FILE = os.path.join(BASE, "settings.json")
PROFILE_FILE = "/etc/openvpn/proton-profile.ovpn"
CONF_FILE = "/etc/openvpn/proton.conf"
PROXY_AUTH = "/etc/openvpn/proxy.auth"
PROTON_AUTH = "/etc/openvpn/proton.auth"
UNIT = "protonvpn"
MGMT = ("127.0.0.1", 7505)

DEFAULTS = {
    "bind_host": "0.0.0.0",
    "bind_port": 8080,
    "web_user": "admin",
    "web_pass": "",
    "proxy_enabled": False,
    "proxy_host": "",
    "proxy_port": 8080,
    "proxy_user": "",
    "proxy_pass": "",
    "proton_user": "",
    "proton_pass": "",
}

app = Flask(__name__)


# ----------------------------------------------------------------- utilidades
def load_settings():
    s = dict(DEFAULTS)
    try:
        with open(SETTINGS_FILE, encoding="utf-8") as f:
            s.update(json.load(f))
    except (OSError, ValueError):
        pass
    if not s.get("web_pass"):                     # primera ejecución
        s["web_pass"] = secrets.token_urlsafe(10)
        save_settings(s)
    return s


def save_settings(s):
    os.makedirs(BASE, exist_ok=True)
    tmp = SETTINGS_FILE + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(s, f, indent=2, ensure_ascii=False)
        f.write("\n")
    os.replace(tmp, SETTINGS_FILE)
    os.chmod(SETTINGS_FILE, 0o600)


def read_file(path, default=""):
    try:
        with open(path, encoding="utf-8") as f:
            return f.read()
    except OSError:
        return default


def write_file(path, content):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(content)
    os.replace(tmp, path)


def run(cmd, timeout=30):
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return p.returncode, (p.stdout + p.stderr).strip()
    except Exception as e:                        # noqa: BLE001
        return 1, str(e)


# ----------------------------------------------------- generación de configs
# Directivas que este panel gestiona (se eliminan del perfil base para
# evitar duplicados/conflictos; se reañaden en el bloque generado).
PROFILE_STRIP = re.compile(
    r"^\s*(up|down|route-up|ipchange|client-connect|tls-verify|"
    r"auth-user-pass|http-proxy|socks-proxy|redirect-gateway|"
    r"management|script-security)\b"
)


def transform_profile(text):
    lines = [ln for ln in text.splitlines() if not PROFILE_STRIP.match(ln)]
    return "\n".join(lines).strip() + "\n"


def build_block(s):
    lines = [
        "# --- BEGIN vpn-admin (generado automáticamente; no editar) ---",
        "auth-user-pass /etc/openvpn/proton.auth",
        "auth-nocache",
    ]
    if s.get("proxy_enabled") and s.get("proxy_host"):
        # Proxy sin autenticación: sin argumento authfile (openvpn lo soporta)
        auth_arg = " /etc/openvpn/proxy.auth" if s.get("proxy_user") else ""
        lines += [
            "http-proxy %s %d%s"
            % (s["proxy_host"], int(s.get("proxy_port") or 0), auth_arg),
            "http-proxy-retry",
        ]
    lines += [
        "keepalive 10 60",
        "persist-tun",
        "persist-key",
        "resolv-retry infinite",
        "nobind",
        # Solo la LAN (eth1) sale por el túnel (ver tun-up.sh); el tráfico
        # propio del equipo y el proxy siguen directos por eth0.
        'pull-filter ignore "redirect-gateway"',
        "script-security 2",
        "up /opt/vpn-admin/tun-up.sh",
        "management 127.0.0.1 7505",
        "# --- END vpn-admin ---",
        "",
    ]
    return "\n".join(lines)


def regenerate_conf():
    s = load_settings()
    profile = read_file(PROFILE_FILE)
    if profile.strip() and "remote" in profile:
        body = transform_profile(profile)
    else:
        body = "# (perfil aún no cargado desde el panel web)\n"
    write_file(CONF_FILE, body + "\n" + build_block(s))
    write_file(PROXY_AUTH, "%s\n%s\n" % (s.get("proxy_user", ""), s.get("proxy_pass", "")))
    write_file(PROTON_AUTH, "%s\n%s\n" % (s.get("proton_user", ""), s.get("proton_pass", "")))
    os.chmod(PROXY_AUTH, 0o600)
    os.chmod(PROTON_AUTH, 0o600)


# ------------------------------------------------------------ estado / control
def mgmt_state():
    """Estado real del túnel vía el socket management (127.0.0.1:7505)."""
    try:
        s = socket.create_connection(MGMT, timeout=3)
        s.settimeout(3)
        buf = b""
        while b"OpenVPN Management Interface" not in buf and len(buf) < 8192:
            chunk = s.recv(4096)
            if not chunk:
                break
            buf += chunk
        s.sendall(b"state\n")
        data = b""
        try:
            while b"END" not in data and len(data) < 8192:
                chunk = s.recv(4096)
                if not chunk:
                    break
                data += chunk
        except socket.timeout:
            pass  # sin END: seguimos con lo leído
        try:
            s.sendall(b"quit\n")
            s.close()
        except OSError:
            pass
        # El comando "state" responde CSV directo: ts,ESTADO,desc,ip_tun,remoto,puesto,...
        # (con notificaciones activas vendría como ">STATE:csv"; se aceptan ambos).
        rec = None
        for ln in data.decode("utf-8", "replace").replace("\r", "").splitlines():
            if ln.startswith(">STATE:"):
                rec = ln[len(">STATE:"):]
            elif ln and ln != "END" and "," in ln:
                rec = ln
        if not rec:
            return None
        f = rec.split(",")
        out = {"state": f[1] if len(f) > 1 else "?"}
        if out["state"] == "CONNECTED":
            out["tun_ip"] = f[3] if len(f) > 3 else ""
            out["server"] = "%s:%s" % (f[4], f[5]) if len(f) > 5 else ""
        return out
    except OSError:
        return None


def public_ip_via_tunnel():
    """IP pública vista desde dentro del túnel (si hay túnel activo).

    Intenta https://checkip.amazonaws.com/ y, si el rate-limit del túnel lo
    impide, http://checkip.amazonaws.com/ (intercambio de ~5 paquetes, cabe
    en el presupuesto de ~6 pps de la ruta directa hasta tener el proxy).
    """
    host = "checkip.amazonaws.com"
    try:
        ip = socket.gethostbyname(host)
        run(["ip", "route", "replace", ip + "/32", "dev", "tun0"])
        try:
            for url, port in (("https://%s/" % host, 443),
                              ("http://%s/" % host, 80)):
                code, out = run([
                    "curl", "-4", "-s", "-m", "8",
                    "--resolve", "%s:%d:%s" % (host, port, ip),
                    url,
                ], timeout=20)
                out = (out or "").strip()
                if code == 0 and re.fullmatch(r"\d{1,3}(\.\d{1,3}){3}", out):
                    return out
        finally:
            run(["ip", "route", "del", ip + "/32", "dev", "tun0"])
    except Exception:                             # noqa: BLE001
        pass
    return None


def status_dict():
    _, svc = run(["systemctl", "is-active", UNIT])
    _, started = run(["systemctl", "show", UNIT, "-p", "ActiveEnterTimestamp", "--value"])
    _, fwd = run(["cat", "/proc/sys/net/ipv4/ip_forward"])
    _, rules = run(["ip", "rule", "show"])
    _, log = run(["journalctl", "-u", UNIT, "-n", "40", "--no-pager", "-o", "short-iso"])
    st = mgmt_state()
    return {
        "service": svc or "unknown",
        "started": started or "",
        "tunnel": st,
        # IP pública: comprobación manual (endpoint /api/public-ip) — el auto-check
        # cada5s colapsaba el buffer de retransmisión del túnel y provocaba resets.
        "public_ip": None,
        "ip_forward": (fwd or "").strip(),
        "lan_rule": "iif eth1" in (rules or ""),
        "profile_loaded": bool(
            read_file(PROFILE_FILE).strip()
            and "remote" in read_file(PROFILE_FILE)
        ),
        "log": (log or "").splitlines(),
    }


# ------------------------------------------------------------ trafico tunel
# Muestreo cada2 s de los contadores de tun0 -> velocidad (B/s) en un ring
# buffer de ~10 min. El frontend lo pinta en un canvas sin dependencias.
_TRAFFIC = deque(maxlen=300)
_traffic_lock = threading.Lock()
_totals = {"rx": 0, "tx": 0}


def _read_tun_counters():
    try:
        rx = int(open("/sys/class/net/tun0/statistics/rx_bytes").read())
        tx = int(open("/sys/class/net/tun0/statistics/tx_bytes").read())
        return rx, tx
    except OSError:
        return None


def _traffic_sampler():
    prev = None
    while True:
        now = time.time()
        c = _read_tun_counters()
        with _traffic_lock:
            if c is None:
                # tun0 caido: se registra tramo en cero (se ve en la grafica)
                _TRAFFIC.append({"t": int(now), "rx": 0, "tx": 0})
                prev = None
            else:
                rx, tx = c
                _totals["rx"], _totals["tx"] = rx, tx
                if prev is not None and now > prev[0]:
                    dt = now - prev[0]
                    drx, dtx = rx - prev[1], tx - prev[2]
                    _TRAFFIC.append({
                        "t": int(now),
                        # contadores negativos = tunel recreado -> cuenta0
                        "rx": max(0, int(drx / dt)),
                        "tx": max(0, int(dtx / dt)),
                    })
                prev = (now, rx, tx)
        time.sleep(2)


threading.Thread(target=_traffic_sampler, daemon=True).start()


@app.get("/api/traffic")
def api_traffic():
    """Series de velocidad del tunel (B/s) + totales, para la grafica."""
    with _traffic_lock:
        return jsonify({
            "points": list(_TRAFFIC),
            "rx_total": _totals["rx"],
            "tx_total": _totals["tx"],
        })


# ------------------------------------------------------------------- autenticación
def check_auth(user, pwd):
    s = load_settings()
    return bool(s.get("web_pass")) and user == s.get("web_user") and pwd == s.get("web_pass")


@app.before_request
def require_auth():
    if request.path in ("/healthz", "/install.sh"):
        return None
    auth = request.authorization
    if not auth or not check_auth(auth.username or "", auth.password or ""):
        return Response(
            "Autenticación requerida\n",
            status=401,
            headers={"WWW-Authenticate": 'Basic realm="VPN Admin"'},
        )
    return None


# ----------------------------------------------------------------------- rutas
@app.get("/healthz")
def healthz():
    return "ok\n"


def _serve_script(name):
    """Sirve un script del panel (bootstrap sin GitHub — raw está bloqueado)."""
    try:
        with open("/opt/vpn-admin/" + name, "rb") as f:
            data = f.read()
        return Response(
            data,
            mimetype="text/x-sh",
            headers={"Content-Disposition": "attachment; filename=" + name},
        )
    except OSError:
        return Response("# %s no disponible\n" % name, status=404,
                        mimetype="text/plain")


@app.get("/install.sh")
def serve_install():
    """Instalador autocontenido con DOS modos:

    - En el HOST de Proxmox (donde existe pct): crea el contenedor (IPs
      persistentes, TUN -dev0, arranque) y lanza la instalacion dentro.
    - Dentro de un contenedor: solo instala el gateway.

    curl -fsSL http://<ip-panel>:8080/install.sh | sudo bash
    """
    return _serve_script("install.sh")


@app.get("/")
def index():
    return render_template_string(PAGE)


@app.get("/api/status")
def api_status():
    return jsonify(status_dict())


@app.get("/api/public-ip")
def api_public_ip():
    """Comprobación bajo demanda de la IP pública saliendo por el túnel."""
    st = mgmt_state()
    if not st or st.get("state") != "CONNECTED":
        return jsonify({"public_ip": None, "error": "Túnel no conectado"}), 400
    return jsonify({"public_ip": public_ip_via_tunnel()})


@app.get("/api/config")
def api_config():
    s = load_settings()
    return jsonify({
        "bind_host": s["bind_host"],
        "bind_port": s["bind_port"],
        "web_user": s["web_user"],
        "proxy_enabled": bool(s["proxy_enabled"]),
        "proxy_host": s["proxy_host"],
        "proxy_port": s["proxy_port"],
        "proxy_user": s["proxy_user"],
        "proton_user": s["proton_user"],
        "proxy_pass_set": bool(s["proxy_pass"]),
        "proton_pass_set": bool(s["proton_pass"]),
        "web_pass_set": bool(s["web_pass"]),
    })


@app.post("/api/config")
def api_save_config():
    b = request.get_json(silent=True) or {}
    s = load_settings()
    old_bind = (s["bind_host"], s["bind_port"])

    s["bind_host"] = (b.get("bind_host") or "0.0.0.0").strip()
    try:
        s["bind_port"] = int(b.get("bind_port") or 8080)
    except (TypeError, ValueError):
        return jsonify({"error": "Puerto inválido"}), 400
    s["web_user"] = (b.get("web_user") or s["web_user"]).strip()

    s["proxy_enabled"] = bool(b.get("proxy_enabled"))
    s["proxy_host"] = (b.get("proxy_host") or "").strip()
    try:
        s["proxy_port"] = int(b.get("proxy_port") or 0)
    except (TypeError, ValueError):
        return jsonify({"error": "Puerto de proxy inválido"}), 400
    if b.get("proxy_user"):
        s["proxy_user"] = b["proxy_user"].strip()

    if b.get("proton_user"):
        s["proton_user"] = b["proton_user"].strip()

    # Contraseñas: vacío = no cambiar
    if b.get("proxy_pass"):
        s["proxy_pass"] = b["proxy_pass"]
    if b.get("proton_pass"):
        s["proton_pass"] = b["proton_pass"]
    if b.get("web_pass"):
        s["web_pass"] = b["web_pass"]

    if s["proxy_enabled"] and (not s["proxy_host"] or not s["proxy_port"]):
        return jsonify({"error": "Proxy habilitado pero falta host o puerto"}), 400
    if not s["proton_user"] or not s["proton_pass"]:
        return jsonify({"error": "Faltan credenciales de Proton (usuario/contraseña)"}), 400

    save_settings(s)
    regenerate_conf()
    run(["systemctl", "restart", UNIT])

    msg = "Parámetros guardados y VPN reiniciada."
    if (s["bind_host"], s["bind_port"]) != old_bind:
        msg = "Parámetros guardados. El bind del panel cambió: reiniciando vpn-admin…"
        threading.Timer(
            0.8, lambda: run(["systemctl", "restart", "vpn-admin"])
        ).start()
    return jsonify({"ok": True, "message": msg})


@app.get("/api/profile")
def api_get_profile():
    return jsonify({"profile": read_file(PROFILE_FILE)})


@app.post("/api/profile")
def api_save_profile():
    b = request.get_json(silent=True) or {}
    prof = (b.get("profile") or "").strip()
    if not prof:
        return jsonify({"error": "Perfil vacío"}), 400
    if not re.search(r"^\s*remote\s", prof, re.M):
        return jsonify({"error": "El perfil no contiene una directiva 'remote'"}), 400
    write_file(PROFILE_FILE, prof + "\n")
    regenerate_conf()
    run(["systemctl", "restart", UNIT])
    return jsonify({"ok": True, "message": "Perfil guardado y VPN reiniciada."})


@app.post("/api/control")
def api_control():
    b = request.get_json(silent=True) or {}
    action = b.get("action")
    if action not in ("start", "stop", "restart"):
        return jsonify({"error": "Acción no válida"}), 400
    run(["systemctl", action, UNIT])
    return jsonify({"ok": True, "message": {
        "start": "Servicio iniciado.",
        "stop": "Servicio detenido.",
        "restart": "Servicio reiniciado (reconectando).",
    }[action]})


# ------------------------------------------------------------------ página HTML
PAGE = r"""<!doctype html>
<html lang="es"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>VPN Admin — Gateway</title>
<style>
:root{--bg:#0f141a;--card:#171e26;--line:#263140;--txt:#e6edf3;--mut:#8b98a9}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--txt);font:14px/1.5 system-ui,-apple-system,"Segoe UI",sans-serif}
.wrap{max-width:1020px;margin:0 auto;padding:20px}
h1{font-size:20px;margin:0 0 4px}h2{font-size:15px;margin:0 0 12px;color:#c9d1d9}
.sub{color:var(--mut);margin-bottom:18px}
.card{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:16px;margin-bottom:16px}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(200px,1fr));gap:10px;margin-bottom:12px}
.kv{background:#10161d;border:1px solid var(--line);border-radius:8px;padding:10px}
.kv .k{color:var(--mut);font-size:12px}.kv .v{font-size:15px;font-weight:600;word-break:break-all}
.badge{display:inline-block;padding:2px 9px;border-radius:20px;font-size:12px;font-weight:700}
.ok{background:#1f6f31;color:#aff5b4}.bad{background:#6e2320;color:#ffd7d5}.mid{background:#5c4405;color:#f2cc60}
button{background:#238636;border:0;color:#fff;padding:8px 14px;border-radius:7px;cursor:pointer;font-weight:600;font:inherit}
button.alt{background:#30363d}button.danger{background:#b62324}
label{display:block;color:var(--mut);font-size:12px;margin:10px 0 4px}
input[type=text],input[type=password],input[type=number],textarea{width:100%;background:#0d1117;border:1px solid var(--line);color:var(--txt);border-radius:7px;padding:8px 10px;font:inherit}
textarea{min-height:230px;font-family:ui-monospace,Menlo,monospace;font-size:12px;white-space:pre}
.row{display:flex;gap:10px;flex-wrap:wrap}.row>div{flex:1;min-width:150px}
.chk{display:flex;gap:8px;align-items:center;margin-top:12px;color:var(--txt);font-weight:600}
pre#log{background:#0d1117;border:1px solid var(--line);border-radius:8px;padding:10px;height:210px;overflow:auto;font-size:12px;margin:0;white-space:pre-wrap}
#toast{position:fixed;bottom:18px;right:18px;background:#1f6f31;color:#fff;padding:10px 16px;border-radius:8px;opacity:0;transition:.3s;max-width:360px;z-index:9}
#toast.err{background:#b62324}
.mut{color:var(--mut);font-size:12px}
.btns{display:flex;gap:8px;flex-wrap:wrap;margin-bottom:12px}
</style></head><body><div class="wrap">

<h1>🛡 VPN Admin</h1>
<div class="sub">Gateway Proton VPN vía proxy HTTP — eth1 (RouterOS) → tun0</div>

<div class="card">
  <h2>📈 Tráfico del túnel <span class="mut" style="font-weight:400">— muestreo cada 2 s · últimos 10 min</span></h2>
  <div class="grid">
    <div class="kv"><div class="k">↓ Recibido (RX)</div><div class="v" id="trx">—</div></div>
    <div class="kv"><div class="k">↑ Enviado (TX)</div><div class="v" id="ttx">—</div></div>
    <div class="kv"><div class="k">Totales RX / TX</div><div class="v" id="ttot">—</div></div>
    <div class="kv"><div class="k">Muestras</div><div class="v" id="tnpts">—</div></div>
  </div>
  <canvas id="chart" style="width:100%;height:190px;display:block"></canvas>
  <div class="mut" style="margin-top:6px">
    <span style="color:#3fb950">■</span> recibido &nbsp;&nbsp;
    <span style="color:#58a6ff">■</span> enviado &nbsp;&nbsp;
    (si el túnel está caído la línea baja a 0)
  </div>
</div>

<div class="card">
  <h2>Estado</h2>
  <div class="grid">
    <div class="kv"><div class="k">Servicio protonvpn</div><div class="v" id="svc">…</div></div>
    <div class="kv"><div class="k">Túnel</div><div class="v" id="tun">…</div></div>
    <div class="kv"><div class="k">IP del túnel</div><div class="v" id="tunip">—</div></div>
    <div class="kv"><div class="k">IP pública (vía túnel)</div><div class="v" id="pubip">—</div>
      <button class="alt" style="margin-top:6px;padding:3px 8px;font-size:12px" onclick="checkIp()">comprobar</button></div>
    <div class="kv"><div class="k">Regla LAN → tabla 100</div><div class="v" id="rule">…</div></div>
    <div class="kv"><div class="k">ip_forward</div><div class="v" id="fwd">…</div></div>
  </div>
  <div class="btns">
    <button onclick="ctl('restart')">🔄 Reconectar</button>
    <button class="danger" onclick="ctl('stop')">⏹ Detener</button>
    <button class="alt" onclick="ctl('start')">▶ Iniciar</button>
    <button class="alt" onclick="load()">⟳ Actualizar</button>
  </div>
  <pre id="log">cargando…</pre>
</div>

<div class="card">
  <h2>Parámetros</h2>
  <form id="cfg">
    <label class="chk"><input type="checkbox" id="proxy_enabled"> Usar proxy HTTP para la conexión VPN</label>
    <div class="row">
      <div><label>Proxy host</label><input type="text" id="proxy_host" placeholder="IP o dominio"></div>
      <div><label>Puerto</label><input type="number" id="proxy_port" min="1" max="65535"></div>
      <div><label>Usuario proxy</label><input type="text" id="proxy_user" autocomplete="off"></div>
      <div><label>Contraseña proxy</label><input type="password" id="proxy_pass" placeholder="(sin cambiar)" autocomplete="new-password"></div>
    </div>
    <div class="row">
      <div><label>Usuario OpenVPN Proton</label><input type="text" id="proton_user" autocomplete="off"></div>
      <div><label>Contraseña Proton</label><input type="password" id="proton_pass" placeholder="(sin cambiar)" autocomplete="new-password"></div>
    </div>
    <hr style="border-color:#263140;border-style:dashed;margin:14px 0">
    <div class="row">
      <div><label>Usuario del panel</label><input type="text" id="web_user"></div>
      <div><label>Contraseña del panel</label><input type="password" id="web_pass" placeholder="(sin cambiar)" autocomplete="new-password"></div>
      <div><label>Bind host</label><input type="text" id="bind_host" placeholder="0.0.0.0"></div>
      <div><label>Puerto panel</label><input type="number" id="bind_port" min="1" max="65535"></div>
    </div>
    <p class="mut">Vacío en las contraseñas = no cambiar. Guardar reinicia la VPN con la nueva configuración.</p>
    <button type="submit">💾 Guardar parámetros</button>
  </form>
</div>

<div class="card">
  <h2>Perfil .ovpn (Proton — plataforma Router, protocolo TCP)</h2>
  <textarea id="profile" spellcheck="false" placeholder="Pega aquí el contenido del .ovpn de Proton…"></textarea>
  <p class="mut">Se regenera <code>/etc/openvpn/proton.conf</code> añadiendo el bloque de este panel
  (proxy, auth, keepalive, rutas). Sin <code>redirect-gateway</code>: solo la LAN sale por el túnel.</p>
  <button onclick="saveProfile()">💾 Guardar perfil y reconectar</button>
</div>

</div>
<div id="toast"></div>
<script>
const $=id=>document.getElementById(id);
function toast(m,err){const t=$('toast');t.textContent=m;t.className=err?'err':'';t.style.opacity=1;
  clearTimeout(t._h);t._h=setTimeout(()=>t.style.opacity=0,4000);}
async function api(path,opts){const r=await fetch(path,opts);let j={};
  try{j=await r.json()}catch(e){j={error:await r.text()}}
  if(!r.ok)throw new Error(j.error||('HTTP '+r.status));return j;}
function badge(txt,cls){return '<span class="badge '+cls+'">'+txt+'</span>';}

async function load(){
  try{
    const s=await api('/api/status');
    $('svc').innerHTML = s.service==='active'?badge('ACTIVO','ok'):
      s.service==='failed'?badge('FALLIDO','bad'):
      s.service==='activating'?badge('REINTENTANDO','mid'):badge(s.service.toUpperCase(),'bad');
    const st=s.tunnel&&s.tunnel.state;
    $('tun').innerHTML = st==='CONNECTED'?badge('CONECTADO','ok'):
      st?badge(st,'mid'):
      (s.service==='active'||s.service==='activating')?badge('CONECTANDO…','mid'):
      badge('SIN TÚNEL','bad');
    $('tunip').textContent=(s.tunnel&&s.tunnel.tun_ip)||'—';
    $('pubip').textContent=s.public_ip||'—';
    $('rule').innerHTML=s.lan_rule?badge('OK','ok'):badge('NO','bad');
    $('fwd').textContent=s.ip_forward==='1'?'1 ✓':'0 ✗';
    $('log').textContent=(s.log||[]).join('\n')||'(sin log)';
    $('log').scrollTop=$('log').scrollHeight;
  }catch(e){ $('svc').innerHTML=badge('SIN RESPUESTA','bad'); }
}

async function checkIp(){
  $('pubip').textContent='…';
  try{const r=await api('/api/public-ip'); $('pubip').textContent=r.public_ip||'no disponible';}
  catch(e){$('pubip').textContent='error';}
}

function fmtRate(bps){ // bytes/s -> megabits/s (unidad de red)
  if(bps==null) return '—';
  const m = bps*8/1e6;
  if(m>=10) return m.toFixed(1)+' Mbps';
  if(m>=1) return m.toFixed(2)+' Mbps';
  if(m>=0.01) return m.toFixed(3)+' Mbps';
  return m.toFixed(4)+' Mbps';
}
function fmtBytes(b){
  if(b==null) return '—';
  const u=['B','KB','MB','GB','TB']; let i=0,v=b;
  while(v>=1024 && i<u.length-1){v/=1024;i++;}
  return (v<10?v.toFixed(2):Math.round(v))+' '+u[i];
}
let chartPts=[];
async function loadTraffic(){
  try{
    const d=await api('/api/traffic');
    chartPts=d.points||[];
    const last=chartPts[chartPts.length-1];
    $('trx').textContent=last?fmtRate(last.rx):'—';
    $('ttx').textContent=last?fmtRate(last.tx):'—';
    $('ttot').textContent=fmtBytes(d.rx_total)+' / '+fmtBytes(d.tx_total);
    $('tnpts').textContent=chartPts.length+' /300';
    drawChart();
  }catch(e){}
}
function drawChart(){
  const cv=$('chart'); if(!cv) return;
  const dpr=window.devicePixelRatio||1;
  const w=cv.clientWidth||600, h=cv.clientHeight||190;
  cv.width=w*dpr; cv.height=h*dpr;
  const ctx=cv.getContext('2d'); ctx.setTransform(dpr,0,0,dpr,0,0);
  ctx.clearRect(0,0,w,h);
  const pad={l:56,r:8,t:10,b:20};
  const iw=w-pad.l-pad.r, ih=h-pad.t-pad.b;
  ctx.font='10px system-ui'; ctx.lineWidth=1;
  if(chartPts.length<2){
    ctx.fillStyle='#8b98a9'; ctx.font='12px system-ui';
    ctx.fillText('Sin datos todavía (el muestreo empieza al cargar)…', pad.l, h/2);
    return;
  }
  let max=0;
  for(const p of chartPts){ max=Math.max(max,p.rx,p.tx); }
  max=(max||1024)*1.15;
  const n=chartPts.length;
  const X=i=>pad.l+(n>1?iw*i/(n-1):0);
  const Y=v=>pad.t+ih-(v/max)*ih;
  // rejilla + etiquetas de velocidad
  ctx.strokeStyle='#263140'; ctx.fillStyle='#8b98a9';
  for(let g=0;g<=4;g++){
    const v=max*g/4, y=Y(v);
    ctx.beginPath(); ctx.moveTo(pad.l,y); ctx.lineTo(w-pad.r,y); ctx.stroke();
    ctx.fillText(fmtRate(v),2,y+3);
  }
  // eje temporal
  const hhmm=ts=>new Date(ts*1000).toTimeString().slice(0,8);
  const t0=hhmm(chartPts[0].t), t1=hhmm(chartPts[n-1].t);
  ctx.fillText(t0,pad.l,h-5);
  ctx.fillText(t1,w-pad.r-ctx.measureText(t1).width,h-5);
  // series (area + linea)
  function series(key,color){
    ctx.beginPath();
    ctx.moveTo(X(0),Y(chartPts[0][key]));
    for(let i=1;i<n;i++) ctx.lineTo(X(i),Y(chartPts[i][key]));
    ctx.strokeStyle=color; ctx.lineWidth=1.6; ctx.stroke();
    ctx.lineTo(X(n-1),pad.t+ih); ctx.lineTo(X(0),pad.t+ih); ctx.closePath();
    ctx.fillStyle=color+'2b'; ctx.fill();
  }
  series('tx','#58a6ff');
  series('rx','#3fb950');
}

async function ctl(action){
  try{const r=await api('/api/control',{method:'POST',
    headers:{'Content-Type':'application/json'},body:JSON.stringify({action})});
    toast(r.message);setTimeout(load,800);}catch(e){toast(e.message,true);}
}

async function loadCfg(){
  const c=await api('/api/config');
  $('proxy_enabled').checked=c.proxy_enabled;
  $('proxy_host').value=c.proxy_host; $('proxy_port').value=c.proxy_port;
  $('proxy_user').value=c.proxy_user; $('proton_user').value=c.proton_user;
  $('web_user').value=c.web_user; $('bind_host').value=c.bind_host;
  $('bind_port').value=c.bind_port;
  $('proxy_pass').placeholder=c.proxy_pass_set?'(sin cambiar)':'(sin definir)';
  $('proton_pass').placeholder=c.proton_pass_set?'(sin cambiar)':'(sin definir)';
  $('web_pass').placeholder=c.web_pass_set?'(sin cambiar)':'(sin definir)';
}

$('cfg').addEventListener('submit',async ev=>{
  ev.preventDefault();
  const body={
    proxy_enabled:$('proxy_enabled').checked,
    proxy_host:$('proxy_host').value, proxy_port:$('proxy_port').value,
    proxy_user:$('proxy_user').value, proxy_pass:$('proxy_pass').value,
    proton_user:$('proton_user').value, proton_pass:$('proton_pass').value,
    web_user:$('web_user').value, web_pass:$('web_pass').value,
    bind_host:$('bind_host').value, bind_port:$('bind_port').value,
  };
  try{const r=await api('/api/config',{method:'POST',
    headers:{'Content-Type':'application/json'},body:JSON.stringify(body)});
    toast(r.message);$('proxy_pass').value='';$('proton_pass').value='';$('web_pass').value='';
    setTimeout(load,1200);}catch(e){toast(e.message,true);}
});

async function saveProfile(){
  try{const r=await api('/api/profile',{method:'POST',
    headers:{'Content-Type':'application/json'},
    body:JSON.stringify({profile:$('profile').value})});
    toast(r.message);setTimeout(load,1500);}catch(e){toast(e.message,true);}
}

(async()=>{ try{ $('profile').value=(await api('/api/profile')).profile; }catch(e){}
  try{ await loadCfg(); }catch(e){}
  load(); setInterval(load,5000);
  loadTraffic(); setInterval(loadTraffic,2000); })();
</script>
</body></html>
"""


if __name__ == "__main__":
    cfg = load_settings()
    regenerate_conf()
    app.run(host=cfg["bind_host"], port=int(cfg["bind_port"]), threaded=True)
EOF_app_py
cat > "$FILES/protonvpn.service" <<'EOF_protonvpn_service'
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
EOF_protonvpn_service
cat > "$FILES/vpn-admin.service" <<'EOF_vpn_admin_service'
[Unit]
Description=VPN Admin - panel web del gateway VPN
After=network.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 /opt/vpn-admin/app.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF_vpn_admin_service
cat > "$FILES/99-forward.conf" <<'EOF_99_forward_conf'
# Gateway VPN: permitir reenvío de paquetes (NAT eth1 -> tun0)
net.ipv4.ip_forward=1
EOF_99_forward_conf
cat > "$FILES/nftables.conf.template" <<'EOF_nftables_conf_template'
#!/usr/sbin/nft -f

flush ruleset

# ---------------------------------------------------------------------------
# Gateway VPN — filtrado
#   eth0 = uplink (192.168.27.15)      eth1 = LAN RouterOS (192.165.233.1)
#   tun0 = túnel Proton VPN
# ---------------------------------------------------------------------------
table inet filter {
	chain input {
		type filter hook input priority filter; policy accept;
	}

	chain forward {
		type filter hook forward priority filter; policy accept;

		# IPv6: el tunel no tiene prefijo v6 -> rechazo RAPIDO con ICMPv6
		# para que las apps caigan a IPv4 al instante (si no, el kernel los
		# descarta en silencio y los clientes retransmiten sin parar).
		iifname "@LAN_DEV@" oifname "tun0" meta nfproto ipv6 counter reject with icmpv6 admin-prohibited
		iifname "tun0" oifname "@LAN_DEV@" meta nfproto ipv6 counter reject with icmpv6 admin-prohibited

		# LAN (eth1) -> túnel VPN (tun0): permitir nuevos y establecidos
		iifname "@LAN_DEV@" oifname "tun0" ct state new,established,related counter accept

		# Túnel (tun0) -> LAN (eth1): respuestas del tráfico ya establecido
		iifname "tun0" oifname "@LAN_DEV@" ct state established,related counter accept

		# Red de gestión: la LAN puede alcanzar eth0 solo hacia la subred local
		# (p. ej. RouterOS -> servicios del host Proxmox), nunca hacia Internet.
		iifname "@LAN_DEV@" oifname "@WAN_DEV@" ip daddr @MGMT_NET@ counter accept

		# Anti-fuga (fail-closed): sin VPN no hay salida hacia el uplink.
		# Si tun0 está caído, el tráfico de la LAN no sale por eth0.
		iifname "@LAN_DEV@" oifname "@WAN_DEV@" counter drop
	}

	chain output {
		type filter hook output priority filter; policy accept;
	}
}

# ---------------------------------------------------------------------------
# NAT: solo el tráfico de la LAN sale NATado por el túnel
# ---------------------------------------------------------------------------
table ip nat {
	chain postrouting {
		type nat hook postrouting priority srcnat; policy accept;
		iifname "@LAN_DEV@" oifname "tun0" counter masquerade
	}
}
EOF_nftables_conf_template
  ok "Archivos listos (script autocontenido: no necesita GitHub ni Internet)"
fi

echo
echo "=== Replicador de gateway VPN — Proton + proxy HTTP + NAT ==="
echo "    Tunel Proton via proxy -> sale por la interfaz LAN -> RouterOS"
echo

# ------------------------------------------------------------------ paquetes
echo "--- Paquetes ---"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq || warn "apt-get update con avisos (continuando)"
apt-get install -y -qq openvpn python3-flask curl iputils-arping \
  || die "No se pudieron instalar openvpn/python3-flask/curl/arping"
ok "openvpn, python3-flask, curl instalados"

# ---------------------------------------------------------------------- red
echo
echo "--- Red ---"
prompt WAN "Interfaz de uplink (Internet/proxy)" "eth0"
prompt LAN "Interfaz LAN (hacia RouterOS)" "eth1"
ip link show "$WAN" >/dev/null 2>&1 || die "No existe la interfaz '$WAN'."
ip link show "$LAN" >/dev/null 2>&1 || die "No existe la interfaz '$LAN'."
WAN_IP=$(ip -4 -o addr show dev "$WAN" | awk '{print $4}' | head -1)
LAN_IP=$(ip -4 -o addr show dev "$LAN" | awk '{print $4}' | head -1)
[ -n "$WAN_IP" ] || die "La interfaz $WAN no tiene IPv4 - configurala antes."
printf 'WAN=%s\nLAN=%s\n' "$WAN" "$LAN" > /etc/vpn-gateway.conf
chmod 600 /etc/vpn-gateway.conf
MGMT_NET=$(python3 -c 'import ipaddress,sys;print(ipaddress.ip_network(sys.argv[1],strict=False))' "$WAN_IP")
ok "uplink=$WAN ($WAN_IP) · LAN=$LAN (${LAN_IP:-sin IPv4 aun}) · gestion=$MGMT_NET"
echo "    Nota: la IP la asigna el HOST antes de ejecutar este script"
echo "    (p.ej. Proxmox: pct set <VMID> -net0 name=eth0,bridge=<bridge>,ip=${WAN_IP%%/*}/24)."
echo "    Aqui NO se cambia, para que no se pierda al reiniciar."

# Validacion anti-incidente: ¿otro dispositivo en la red tiene NUESTRA IP?
# (IP duplicada = caché ARP de los clientes hacia la MAC equivocada = "web caida")
DUPN=$(arping -D -I "$WAN" -c 2 -w 3 "${WAN_IP%%/*}" 2>/dev/null | awk '/Received/ {print $2}')
if [ -n "$DUPN" ] && [ "$DUPN" -gt 0 ]; then
  warn "IP DUPLICADA en la red: otro dispositivo responde por ${WAN_IP%%/*} !"
  warn "Sintoma: los clientes envian tus paquetes a la MAC equivocada y el"
  warn "servicio parece caido aunque este vivo."
  prompt DUP_OK "¿Ya corregiste la IP en el host? Continuar igualmente? (s/N)" "N"
  if [[ ! "$DUP_OK" =~ ^[sS] ]]; then
    die "Corrige la IP en el host (pct set ... ip=...) y vuelve a ejecutar el script."
  fi
elif [ -n "$DUPN" ]; then
  ok "Sin IP duplicada para ${WAN_IP%%/*}"
fi

# ---------------------------------------------------------------------- TUN
echo
echo "--- Dispositivo TUN ---"
if [ -e /dev/net/tun ] && (exec 3<>/dev/net/tun && exec 3<&-) 2>/dev/null; then
  ok "/dev/net/tun disponible"
else
  warn "Falta /dev/net/tun (tipico en LXC no privilegiado). En el HOST Proxmox:"
  echo "        pct set <VMID> -dev0 /dev/net/tun"
  echo "      o en /etc/pve/lxc/<VMID>.conf:"
  echo "        lxc.cgroup2.devices.allow: c 10:200 rwm"
  echo "        lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file,optional 0 0"
  prompt t "Pulsa Enter cuando este habilitado (o n para continuar sin el)" ""
  if (exec 3<>/dev/net/tun && exec 3<&-) 2>/dev/null; then
    ok "/dev/net/tun disponible"
  else
    warn "Sin TUN: el servicio quedara en reintento automatico hasta que lo habilites."
  fi
fi

# ------------------------------------------------------------------ archivos
echo
echo "--- Archivos del sistema ---"
install -D -m755 "$FILES/tun-up.sh"         /opt/vpn-admin/tun-up.sh
install -D -m644 "$FILES/app.py"            /opt/vpn-admin/app.py
install -D -m644 "$FILES/protonvpn.service" /etc/systemd/system/protonvpn.service
install -D -m644 "$FILES/vpn-admin.service" /etc/systemd/system/vpn-admin.service
install -D -m644 "$FILES/99-forward.conf"   /etc/sysctl.d/99-forward.conf
sed -e "s|@MGMT_NET@|$MGMT_NET|g" \
    -e "s|@WAN_DEV@|$WAN|g" \
    -e "s|@LAN_DEV@|$LAN|g" \
    "$FILES/nftables.conf.template" > /etc/nftables.conf
sysctl -q -p /etc/sysctl.d/99-forward.conf
systemctl enable --now nftables >/dev/null 2>&1 || systemctl restart nftables
ok "nftables (NAT + fail-closed), ip_forward, tun-up.sh, app.py y unidades instalados"

echo
echo "--- Evitar conflicto con los servicios openvpn del paquete ---"
systemctl disable --now openvpn openvpn@proton 2>/dev/null || true
ok "Servicios duplicados deshabilitados (unico gestor: protonvpn.service)"

# -------------------------------------------------------------------- perfil
echo
echo "--- Perfil Proton (.ovpn) ---"
echo "    Descargalo en: account.protonvpn.com -> Downloads -> OpenVPN configuration files"
echo "    (Plataforma: Router o Windows · Protocolo: TCP)"
while true; do
  prompt OVPN "Ruta del archivo .ovpn" ""
  if [ -f "$OVPN" ]; then break; fi
  err "No existe: $OVPN"
done
grep -Eq '^[[:space:]]*remote[[:space:]]' "$OVPN" || die "El archivo no contiene directiva 'remote'."
cp "$OVPN" /etc/openvpn/proton-profile.ovpn
ok "Perfil copiado a /etc/openvpn/proton-profile.ovpn"

# ------------------------------------------------------ credenciales Proton
echo
echo "--- Credenciales OpenVPN de Proton (NO las de la cuenta) ---"
echo "    (Account -> OpenVPN username · sufijos: +b:10 fuerza salida, +f2 NetShield)"
prompt PUSER "Usuario OpenVPN Proton" ""
[ -n "$PUSER" ] || die "Usuario vacio."
prompt PPASS "Contrasena OpenVPN Proton" "" hide
[ -n "$PPASS" ] || die "Contrasena vacia."

# -------------------------------------------------------------------- proxy
echo
echo "--- Proxy HTTP del tunel ---"
PROXY_ENABLED=false; PROXY_HOST=""; PROXY_PORT=""; PROXY_USER=""; PROXY_PASS=""
prompt USEPROXY "Usar proxy HTTP para conectar a Proton? (s/N)" "N"
if [[ "$USEPROXY" =~ ^[sS] ]]; then
  PROXY_ENABLED=true
  prompt PROXY_HOST "  Proxy host (IP o dominio)" ""
  [ -n "$PROXY_HOST" ] || die "Host de proxy vacio."
  prompt PROXY_PORT "  Puerto" "3128"
  prompt PROXY_USER "  Usuario del proxy (vacio = sin autenticacion)" ""
  if [ -n "$PROXY_USER" ]; then
    prompt PROXY_PASS "  Contrasena del proxy" "" hide
  fi
  ok "Proxy: ${PROXY_USER:+$PROXY_USER@}$PROXY_HOST:$PROXY_PORT"
else
  ok "Sin proxy (conexion directa - puede estar limitada por la red)."
fi

# -------------------------------------------------------------------- panel
echo
echo "--- Panel web (monitoreo/reconexion) ---"
prompt PANEL_PORT "Puerto del panel" "8080"
prompt PANEL_USER "Usuario del panel" "admin"
prompt PANEL_PASS "Contrasena del panel (vacio = se genera aleatoria)" "" hide
if [ -z "$PANEL_PASS" ]; then
  PANEL_PASS=$(head -c 64 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 16)
  echo "  -> Contrasena generada: $PANEL_PASS"
fi

# -------------------------------------------------------------- settings.json
export _WPORT="$PANEL_PORT" _WUSER="$PANEL_USER" _WPASS="$PANEL_PASS" \
       _PE="$PROXY_ENABLED" _PH="$PROXY_HOST" _PPORT="$PROXY_PORT" \
       _PU="$PROXY_USER" _PX="$PROXY_PASS" \
       _PNU="$PUSER" _PNP="$PPASS"
python3 - <<'PY'
import json, os
s = {
    "bind_host": "0.0.0.0",
    "bind_port": int(os.environ["_WPORT"]),
    "web_user": os.environ["_WUSER"],
    "web_pass": os.environ["_WPASS"],
    "proxy_enabled": os.environ["_PE"] == "true",
    "proxy_host": os.environ["_PH"],
    "proxy_port": int(os.environ["_PPORT"] or 0),
    "proxy_user": os.environ["_PU"],
    "proxy_pass": os.environ["_PX"],
    "proton_user": os.environ["_PNU"],
    "proton_pass": os.environ["_PNP"],
}
with open("/opt/vpn-admin/settings.json", "w") as f:
    json.dump(s, f, indent=2, ensure_ascii=False)
    f.write("\n")
os.chmod("/opt/vpn-admin/settings.json", 0o600)
PY
ok "settings.json escrito (permisos 600 - contiene secretos, no se sube al repo)"

# ------------------------------------------------------------------ servicios
echo
echo "--- Servicios ---"
systemctl daemon-reload
systemctl enable --now vpn-admin >/dev/null 2>&1
sleep 1                        # vpn-admin genera /etc/openvpn/proton.conf al arrancar
systemctl enable protonvpn
systemctl restart protonvpn
ok "vpn-admin (panel) y protonvpn (tunel) habilitados con reintento automatico"

# ---------------------------------------------------------------- verificacion
echo
echo "--- Verificacion (hasta 45 s) ---"
STATE="solo-reintentando"
for _ in $(seq 1 15); do
  sleep 3
  RESP=$(curl -s -u "$PANEL_USER:$PANEL_PASS" "http://127.0.0.1:$PANEL_PORT/api/status" 2>/dev/null || true)
  if printf '%s' "$RESP" | grep -q '"state": "CONNECTED"'; then
    STATE="CONECTADO"
    break
  fi
done

WAN_HOST=${WAN_IP%%/*}
if [ "$STATE" = "CONECTADO" ]; then
  ok "TUNEL CONECTADO"
  PUB=$(curl -s -u "$PANEL_USER:$PANEL_PASS" "http://127.0.0.1:$PANEL_PORT/api/public-ip" 2>/dev/null || true)
  echo "    IP publica via tunel: $PUB"
else
  warn "Tunel aun no conectado. Diagnostico:"
  echo "      journalctl -u protonvpn -n 30 --no-pager"
  echo "      curl -u $PANEL_USER:$PANEL_PASS http://127.0.0.1:$PANEL_PORT/api/status"
fi

# ------------------------------------------------------------------- resumen
echo
echo "========================= RESUMEN ========================="
echo " Panel web   : http://$WAN_HOST:$PANEL_PORT"
echo " Usuario     : $PANEL_USER"
echo " Contrasena  : $PANEL_PASS"
echo " Tunel       : $STATE"
echo " Red         : uplink=$WAN  ·  LAN=$LAN${LAN_IP:+ ($LAN_IP)}"
echo " RouterOS    : gateway -> $WAN_HOST (esta maquina)  ·  DNS clientes -> 10.98.0.1"
echo " Logs        : journalctl -u protonvpn -f"
echo " Archivos    : /etc/openvpn/proton.conf (generado por el panel)"
echo "               /opt/vpn-admin/settings.json (secretos,600)"
echo "==========================================================="
if [ ! -e /dev/net/tun ]; then
  echo
  warn "Recuerda habilitar el TUN en el host: pct set <VMID> -dev0 /dev/net/tun"
fi
echo
echo "Tras probar desde un cliente de la LAN: cambia la contrasena del panel"
echo "desde la propia web (Parametros -> Contrasena del panel)."
