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
