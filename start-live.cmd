@echo off
title Apple Music Next-Gen Lyric Studio (Live SMTC)
cd /d "%~dp0"
echo Starting SMTC & Auto-Lyrics Bridge (port 5174)...
start "SMTC Bridge" /min node server\bridge.mjs
echo Starting Vite WebGL2 Studio (port 5173)...
npx vite --host --port 5173
