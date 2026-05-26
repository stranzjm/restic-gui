#!/bin/bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVER="${SCRIPT_DIR}/restic-gui-server.sh"
PIDFILE="${SCRIPT_DIR}/restic-gui.pid"
PORT=""

while getopts "p:" opt; do
  case $opt in
    p) PORT="$OPTARG" ;;
    *) echo "Verwendung: $0 [-p <port>]"; exit 1 ;;
  esac
done

# Bereits laufende Instanz prüfen
if pgrep -f restic-gui-server.sh > /dev/null; then
  echo "Restic GUI läuft bereits."
  exit 0
fi

# Als Daemon starten
if [ -n "$PORT" ]; then
  nohup bash "$SERVER" -p "$PORT" >> "${SCRIPT_DIR}/restic-gui.log" 2>&1 &
else
  nohup bash "$SERVER" >> "${SCRIPT_DIR}/restic-gui.log" 2>&1 &
fi
echo $! > "$PIDFILE"
echo "Restic GUI gestartet (PID $!)"
