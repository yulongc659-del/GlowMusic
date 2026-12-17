#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

echo "[0/2] Cleaning stale Glow Music listeners on ports 5173 / 5174..."
for port in 5173 5174; do
  PIDS=$(lsof -ti tcp:"$port" 2>/dev/null || true)
  for pid in $PIDS; do
    CMD=$(ps -p "$pid" -o command= 2>/dev/null || true)
    if [[ "$CMD" == *"server/bridge.mjs"* || "$CMD" == *"vite"* ]]; then
      kill "$pid" 2>/dev/null || true
    elif [ -n "$CMD" ]; then
      echo "[warn] Port $port is in use by another process (PID $pid: $CMD); skipping force kill."
    fi
  done
done
sleep 0.5

if [ ! -d "node_modules" ]; then
  echo "[setup] node_modules not found, running npm install..."
  npm install
fi

echo "[1/2] Starting macOS Music.app & Multi-Source Lyrics Bridge (http://127.0.0.1:5174)..."
node server/bridge.mjs &
BRIDGE_PID=$!

cleanup() {
  echo ""
  echo "[shutdown] Stopping bridge (PID $BRIDGE_PID)..."
  kill "$BRIDGE_PID" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

sleep 1.5

echo "[2/2] Starting Vite WebGL2 Studio (http://localhost:5173)..."
open "http://localhost:5173/" >/dev/null 2>&1 || true
npx vite --host --port 5173 --strictPort
