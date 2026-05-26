#!/bin/bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIDFILE="${SCRIPT_DIR}/restic-gui.pid"

pkill -f restic-gui-server.sh && echo "Restic GUI beendet." || echo "Kein laufender Prozess gefunden."
rm -f "$PIDFILE"

read -p "Weiter mit Enter..."
