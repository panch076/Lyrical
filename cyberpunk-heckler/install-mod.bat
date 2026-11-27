@echo off
rem Copies the CET mod into your game folder (set game_dir in companion\config.toml first).
cd /d "%~dp0companion"
if not exist config.toml copy config.example.toml config.toml >nul
where py >nul 2>nul && (py -3 heckler.py --install) || (python heckler.py --install)
pause
