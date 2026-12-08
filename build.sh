#!/usr/bin/env bash
# =============================================================================
# build.sh — Genera install.sh (autocontenido) a partir de:
#   install-base.sh  (lógica interactiva, con placeholder "# @EMBED@")
#   files/*          (fuentes: app.py, tun-up.sh, unidades, template nftables)
#
# Uso:  ./build.sh     (y luego commitea install.sh generado)
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

python3 - <<'PY'
import pathlib

base = pathlib.Path("install-base.sh").read_text()
files = [
    "tun-up.sh",
    "app.py",
    "protonvpn.service",
    "vpn-admin.service",
    "99-forward.conf",
    "nftables.conf.template",
]

blocks = []
for f in files:
    safe = "".join(c if c.isalnum() else "_" for c in f)
    # rstrip: el formato añade "\n" antes del delimitador; sin esto cada
    # archivo embebido terminaría con un byte de más.
    content = pathlib.Path("files", f).read_text().rstrip("\n")
    # delimitador único; el contenido va sin expandir (heredoc entrecomillado)
    blocks.append('cat > "$FILES/%s" <<\'EOF_%s\'\n%s\nEOF_%s'
                  % (f, safe, content, safe))

payload = "\n".join(blocks)
marker = "  # @EMBED@"
if marker not in base:
    raise SystemExit("ERROR: no se encontró el placeholder %r en install-base.sh" % marker)

pathlib.Path("install.sh").write_text(base.replace(marker, payload))
print("install.sh generado")
PY

chmod 755 install.sh
bash -n install.sh
bash -n crear-contenedor.sh
# despliegue: el panel los sirve en /install.sh y /crear-contenedor.sh
install -m644 install.sh /opt/vpn-admin/install.sh
install -m644 crear-contenedor.sh /opt/vpn-admin/crear-contenedor.sh
echo "OK: install.sh ($(wc -c < install.sh) bytes) + crear-contenedor.sh ($(wc -c < crear-contenedor.sh) bytes) desplegados en /opt/vpn-admin/"
