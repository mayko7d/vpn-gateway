#!/usr/bin/env bash
# =============================================================================
# crear-contenedor.sh — CREA y ARRANCA un contenedor LXC en Proxmox con el
# gateway VPN (Proton + proxy HTTP + NAT + panel web) ya montado dentro.
#
# Se ejecuta en el HOST de Proxmox (necesita pct y pveam):
#
#   curl -fsSL http://192.168.27.16:8080/crear-contenedor.sh | sudo bash
#
# o desde un checkout del repo:
#   sudo ./crear-contenedor.sh
#
# Pregunta: VMID, hostname, bridges, IPs (uplink y LAN), RAM/disco, storage,
# template... Crea el contenedor con pct (las IP quedan PERSISTIDAS en su
# config -> no vuelven a cambiar ni a duplicarse al reiniciar), habilita el
# TUN (-dev0), lo arranca, mete install.sh dentro y lanza el instalador
# (las respuestas del instalador se dan en este mismo terminal).
# =============================================================================
set -euo pipefail

GRN=$'\e[32m'; RED=$'\e[31m'; YLW=$'\e[33m'; CYN=$'\e[36m'; RST=$'\e[0m'
ok()   { echo "${GRN}[OK]${RST} $*"; }
warn() { echo "${YLW}[!]${RST} $*"; }
err()  { echo "${RED}[X]${RST} $*" >&2; }
die()  { err "$@"; exit 1; }

prompt() { # prompt VAR "pregunta" ["default"] ["hide"]
  local __var="$1" __q="$2" __def="${3:-}" __hide="${4:-}"
  if [ -n "${!__var:-}" ]; then return 0; fi
  local __val="" __p
  if [ -n "$__def" ]; then
    __p="$__q${CYN}[$__def]${RST}: "
  else
    __p="$__q: "
  fi
  local __tty=0
  { : < /dev/tty; } 2>/dev/null && __tty=1
  if [ "$__hide" = "hide" ]; then
    if [ "$__tty" = 1 ]; then
      IFS= read -r -s -p "$__p" __val < /dev/tty || die "Sin terminal: $__q"
    else
      IFS= read -r -s -p "$__p" __val || die "Sin terminal ni stdin: $__q"
    fi
    echo
  else
    if [ "$__tty" = 1 ]; then
      IFS= read -r -p "$__p" __val < /dev/tty || die "Sin terminal: $__q"
    else
      IFS= read -r -p "$__p" __val || die "Sin terminal ni stdin: $__q"
    fi
  fi
  if [ -z "$__val" ]; then __val="$__def"; fi
  printf -v "$__var" '%s' "$__val"
}

# --------------------------------------------------------------- validaciones
[ "$(id -u)" -eq 0 ] || die "Ejecuta como root (sudo)."
command -v pct >/dev/null 2>&1 \
  || die "No existe 'pct': esto se ejecuta en el HOST de Proxmox, no en un contenedor."
if systemd-detect-virt 2>/dev/null | grep -q lxc; then
  die "Estas DENTRO de un contenedor. Ejecuta este script en el host de Proxmox."
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-.}")" && pwd 2>/dev/null || pwd)"

echo
echo "=== Crear contenedor + gateway VPN (Proton + proxy + NAT + panel) ==="
echo

# ------------------------------------------------------------- parametros CT
prompt VMID "VMID del nuevo contenedor (num, libre)" ""
[[ "${VMID:-}" =~ ^[0-9]+$ ]] || die "VMID invalido: '$VMID'"
if pct status "$VMID" >/dev/null 2>&1; then
  die "El VMID $VMID ya existe (pct status $VMID OK). Elige otro."
fi
prompt CTHOST "Hostname" "vpn-gateway"

# ---------------------------------------------------------------------- red
prompt BR0 "Bridge para eth0 (uplink/internet)" "vmbr0"
GW_DEF=$(ip route show default 2>/dev/null | awk '/default/{print $3; exit}')
prompt GW "Gateway por defecto para eth0 (vacio = el del host: ${GW_DEF:-ninguno})" "${GW_DEF:-}"
prompt IP0 "IP uplink del contenedor en CIDR (ej. 192.168.27.16/24)" ""
[ -n "${IP0:-}" ] || die "Falta la IP uplink (CIDR)."
prompt BR1 "Bridge para eth1 (LAN hacia RouterOS)" "vmbr1"
prompt IP1 "IP LAN del contenedor en CIDR (ej. 192.168.137.1/24)" "192.168.137.1/24"

# ---------------------------------------------------------------- recursos
prompt MEM   "RAM (MB)" "1024"
prompt SWAP  "Swap (MB)" "512"
prompt CORES "vCores" "2"
prompt ROOTGB "Disco root (GB)" "8"

# ------------------------------------------------------------ storage+template
STORE_DEF=$(pvesm status --content rootfs 2>/dev/null | awk 'NR>1 && $4=="active"{print $1; exit}')
prompt STORAGE "Storage para rootfs y template" "${STORE_DEF:-local-lvm}"
pveam update >/dev/null 2>&1 || true
AVAIL=$(pveam available --section system 2>/dev/null | awk '/debian-13-standard/{print $1}' | tail -1)
if [ -z "$AVAIL" ]; then
  AVAIL=$(pveam available --section system 2>/dev/null | awk '/debian-1[23]-standard/{print $1}' | tail -1)
fi
[ -n "$AVAIL" ] || die "No hay templates de Debian disponibles en pveam."
if ! pveam list "$STORAGE" 2>/dev/null | grep -q "$AVAIL"; then
  ok "Descargando template $AVAIL en $STORAGE ..."
  pveam download "$STORAGE" "$AVAIL"
fi
TPL="$STORAGE:vztmpl/$AVAIL"

# ------------------------------------------------------------------- crear CT
NET0="name=eth0,bridge=$BR0,ip=$IP0"
[ -n "${GW:-}" ] && NET0="$NET0,gw=$GW"
ok "Creando contenedor $VMID ($CTHOST) — eth0=$IP0 · eth1=$IP1"
pct create "$VMID" "$TPL" \
  --hostname "$CTHOST" \
  --net0 "$NET0" \
  --net1 "name=eth1,bridge=$BR1,ip=$IP1" \
  --memory "$MEM" --swap "$SWAP" --cores "$CORES" \
  --rootfs "$STORAGE:$ROOTGB" \
  --ostype debian
ok "Contenedor creado (IPs persistidas en pct config -> no cambian al reiniciar)"

# ------------------------------------------------------------------ TUN + boot
pct set "$VMID" -dev0 /dev/net/tun
ok "TUN habilitado: pct set $VMID -dev0 /dev/net/tun"
pct start "$VMID"
ok "Contenedor arrancado (esperando servicios de red...)"
sleep 5

# ------------------------------------------------- llevar install.sh al CT
if [ -f "$HERE/install.sh" ]; then
  SRC="$HERE/install.sh"
else
  prompt PANEL_URL "URL del panel de donde bajar install.sh" "http://192.168.27.16:8080"
  SRC="/tmp/vpn-install-$$.sh"
  curl -fsSL "$PANEL_URL/install.sh" -o "$SRC" \
    || die "No se pudo descargar $PANEL_URL/install.sh (¿panel caido o IP cambiada?)"
fi
pct push "$VMID" "$SRC" /root/install.sh 0755
ok "install.sh dentro del contenedor"

# ----------------------------------------------------------------- .ovpn
while true; do
  prompt OVPN_HOST "Ruta del .ovpn de Proton en ESTE host" ""
  if [ -f "${OVPN_HOST:-}" ]; then break; fi
  err "No existe: ${OVPN_HOST:-"(vacio)"}"
done
pct push "$VMID" "$OVPN_HOST" /root/client.ovpn 0600
ok ".ovpn copiado al contenedor"

# ------------------------------------------- lanzar instalador DENTRO del CT
echo
echo "=== Instalador dentro del contenedor (responde aqui mismo) ==="
echo "    (red: eth0/eth1 ya vienen dadas; el .ovpn tambien; el resto: proxy,"
echo "     credenciales Proton y panel se preguntan aqui abajo)"
echo "--------------------------------------------------------------------"
pct exec "$VMID" -- env WAN=eth0 LAN=eth1 OVPN=/root/client.ovpn bash /root/install.sh
echo "--------------------------------------------------------------------"

CTIP=$(pct exec "$VMID" -- sh -c 'ip -4 -o addr show dev eth0 | awk "{print \$4}"' | cut -d/ -f1)
echo
ok "TODO LISTO — contenedor $VMID ($CTHOST) con el gateway VPN dentro"
echo "    Panel : http://${CTIP}:8080  (credenciales que acabas de indicar)"
echo "    TUN   : habilitado en pct config"
echo "    Verif : pct exec $VMID -- journalctl -u protonvpn -n 20 --no-pager"
