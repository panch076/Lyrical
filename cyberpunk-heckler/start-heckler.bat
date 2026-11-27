@echo off
rem Double-click to start the HECKLR companion. Leave the window open while you play.
cd /d "%~dp0companion"
where py >nul 2>nul && (py -3 heckler.py %*) || (python heckler.py %*)
pause
