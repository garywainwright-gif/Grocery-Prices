@echo off
title Grocery Price Finder
cd /d "%~dp0"
echo Starting Grocery Price Finder...
echo Use the browser page that opens (http://127.0.0.1:8788/...)
echo Do not open grocery-prices.html from the Desktop.
echo Leave this window open.
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0grocery-serve.ps1"
echo.
echo Helper stopped.
pause
