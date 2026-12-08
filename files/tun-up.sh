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
