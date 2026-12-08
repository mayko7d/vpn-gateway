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

[ "$(id -u)" -eq0 ] || die "Ejecuta como root (sudo)."

# --------------------------------------------------- archivos (locales o embebidos)
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-.}")" && pwd 2>/dev/null || pwd)"
if [ -d "$HERE/files" ]; then
  FILES="$HERE/files"
  echo "Usando archivos locales: $FILES"
else
  FILES="$(mktemp -d /tmp/vpn-gateway-files.XXXXXX)"
  echo "--- Escribiendo archivos embebidos en $FILES ---"
  # @EMBED@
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
