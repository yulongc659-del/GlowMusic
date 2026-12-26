@echo off
chcp 65001 >nul
title Apple Music Next-Gen Lyric Studio (Live SMTC)
cd /d "%~dp0"
echo [0/2] Cleaning stale Glow Music listeners on ports 5173 / 5174...
powershell -NoProfile -Command "$pids = Get-NetTCPConnection -LocalPort 5173,5174 -State Listen -ErrorAction SilentlyContinue | Select-Object -ExpandProperty OwningProcess -Unique; foreach ($p in $pids) { if ($p -gt 4) { $proc = Get-CimInstance Win32_Process -Filter \"ProcessId=$p\" -ErrorAction SilentlyContinue; if ($proc -and ($proc.CommandLine -like '*server*bridge.mjs*' -or $proc.CommandLine -like '*vite*')) { Stop-Process -Id $p -Force -ErrorAction SilentlyContinue } elseif ($proc) { Write-Host \"[warn] Port listener PID $p is not Glow Music ($($proc.Name)); skipping kill.\" } } }; Get-CimInstance Win32_Process -Filter \"Name='powershell.exe'\" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -like '*smtc-worker.ps1*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }"
timeout /t 1 /nobreak >nul
echo [1/2] Starting SMTC, Core Audio & Auto-Lyrics Bridge (http://127.0.0.1:5174)...
start "AM Lyric Bridge" /min node server\bridge.mjs
timeout /t 2 /nobreak >nul
echo [2/2] Starting Vite WebGL2 Studio (http://localhost:5173)...
start "" http://localhost:5173/
npx vite --host 127.0.0.1 --port 5173 --strictPort
