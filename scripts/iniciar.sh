#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_FILE="$PROJECT_DIR/src/main/resources/config.properties"
EXAMPLE_FILE="$PROJECT_DIR/src/main/resources/config.properties.example"

fail() {
    printf 'Error: %s\n' "$1" >&2
    exit 1
}

if ! command -v java >/dev/null 2>&1; then
    fail "No se encontró Java. Instala un JDK 21 o superior."
fi

JAVA_VERSION="$(java -version 2>&1 | sed -n '1s/.*version "\([0-9][0-9]*\).*/\1/p')"
if [[ ! "$JAVA_VERSION" =~ ^[0-9]+$ ]] || (( JAVA_VERSION < 21 )); then
    fail "Se necesita Java 21 o superior; versión detectada: ${JAVA_VERSION:-desconocida}."
fi
if ! command -v javac >/dev/null 2>&1; then
    fail "No se encontró javac. Instala un JDK, no solo el JRE."
fi

JAVAC_VERSION="$(javac -version 2>&1 | sed -n 's/^javac \([0-9][0-9]*\).*/\1/p')"
if [[ ! "$JAVAC_VERSION" =~ ^[0-9]+$ ]] || (( JAVAC_VERSION < 21 )); then
    fail "Se necesita un JDK 21 o superior; javac detectado: ${JAVAC_VERSION:-desconocido}."
fi

if ! command -v python3 >/dev/null 2>&1; then
    fail "Se necesita Python 3 para leer y validar la configuración de MongoDB."
fi

if [[ ! -f "$CONFIG_FILE" ]]; then
    cp "$EXAMPLE_FILE" "$CONFIG_FILE"
    chmod 600 "$CONFIG_FILE"
    fail "Se creó src/main/resources/config.properties. Configura tus credenciales y vuelve a ejecutar."
fi
chmod 600 "$CONFIG_FILE"

if ! command -v mvn >/dev/null 2>&1; then
    fail "No se encontró Maven. Instálalo y vuelve a ejecutar este script."
fi

if ! command -v mongosh >/dev/null 2>&1; then
    fail "No se encontró mongosh. Instala MongoDB Shell junto con MongoDB Community."
fi

if [[ -z "${DISPLAY:-}" && -z "${WAYLAND_DISPLAY:-}" ]]; then
    fail "No se detectó una sesión gráfica para abrir la interfaz Swing."
fi

if ! MONGO_CONFIG="$(python3 - "$CONFIG_FILE" 2>&1 <<'PY'
import re
import sys
from pathlib import Path
from urllib.parse import quote

properties = {}
for raw_line in Path(sys.argv[1]).read_text(encoding="utf-8").splitlines():
    line = raw_line.strip()
    if not line or line.startswith(("#", "!")):
        continue
    key, separator, value = line.partition("=")
    if separator:
        properties[key.strip()] = value.strip()

user = properties.get("mongo.user", "")
password = properties.get("mongo.password", "")
host = properties.get("mongo.host", "localhost")
port = properties.get("mongo.port", "27017")
auth_db = properties.get("mongo.authDb", "admin")
database = properties.get("mongo.database", "AD_refugio")

if not user or not password or user.startswith("TU_") or password.startswith("TU_"):
    sys.exit("Configura mongo.user y mongo.password en config.properties.")
if not re.fullmatch(r"[A-Za-z0-9.-]+", host):
    sys.exit("mongo.host solo puede contener letras, números, puntos y guiones.")
if not port.isdigit() or not 1 <= int(port) <= 65535:
    sys.exit("mongo.port no es un puerto válido.")
if not database or not auth_db:
    sys.exit("mongo.database y mongo.authDb no pueden estar vacíos.")

uri = (
    f"mongodb://{quote(user, safe='')}:{quote(password, safe='')}"
    f"@{host}:{port}/{quote(database, safe='')}"
    f"?authSource={quote(auth_db, safe='')}"
)
print(uri)
print(host)
print(port)
PY
)"; then
    fail "$MONGO_CONFIG"
fi
mapfile -t MONGO_SETTINGS <<< "$MONGO_CONFIG"

if (( ${#MONGO_SETTINGS[@]} != 3 )); then
    fail "No se pudo leer la configuración de MongoDB."
fi
MONGO_URI="${MONGO_SETTINGS[0]}"
MONGO_HOST="${MONGO_SETTINGS[1]}"
MONGO_PORT="${MONGO_SETTINGS[2]}"

mongo_tcp_available() {
    python3 - "$MONGO_HOST" "$MONGO_PORT" <<'PY'
import socket
import sys

try:
    with socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=2):
        pass
except OSError:
    sys.exit(1)
PY
}

if ! mongo_tcp_available; then
    SERVICE=""
    for candidate in mongod mongodb; do
        if systemctl list-unit-files --type=service --no-legend \
            "${candidate}.service" 2>/dev/null | grep -q "^${candidate}.service"; then
            SERVICE="$candidate"
            break
        fi
    done
    if [[ -z "$SERVICE" ]]; then
        fail "MongoDB no responde en $MONGO_HOST:$MONGO_PORT y no se encontró un servicio systemd mongod/mongodb."
    fi

    printf 'Iniciando el servicio MongoDB (%s)...\n' "$SERVICE"
    if (( EUID == 0 )); then
        systemctl start "$SERVICE"
    elif command -v sudo >/dev/null 2>&1; then
        sudo systemctl start "$SERVICE"
    else
        fail "Inicia MongoDB manualmente con: sudo systemctl start $SERVICE"
    fi

    for attempt in {1..30}; do
        if mongo_tcp_available; then
            break
        fi
        sleep 1
    done
fi

if ! mongo_tcp_available; then
    fail "MongoDB no quedó disponible en $MONGO_HOST:$MONGO_PORT."
fi

if ! mongosh "$MONGO_URI" --quiet --eval \
    'if (db.runCommand({ ping: 1 }).ok !== 1) quit(1)' >/dev/null; then
    fail "MongoDB responde, pero la autenticación o la configuración no es válida."
fi

printf 'Inicializando datos de ejemplo sin borrar datos existentes...\n'
mongosh "$MONGO_URI" --quiet --file "$PROJECT_DIR/scripts/init_mongodb.js"

cd "$PROJECT_DIR"
printf 'Compilando e iniciando la aplicación...\n'
exec mvn -q -DskipTests compile exec:java
