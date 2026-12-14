@echo off
chcp 936 >nul
setlocal
title F32 一键开 ADB
cd /d "%~dp0"

fltmc >nul 2>&1
if errorlevel 1 (
    echo.
    echo   需要管理员权限（要临时放行防火墙 UDP 69 端口）
    echo   马上会弹出 UAC 授权窗口，请点“是”
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -Verb RunAs" 2>nul
    if errorlevel 1 (
        echo.
        echo   提权没有成功。请右键点本文件，选“以管理员身份运行”。
        pause
    )
    exit /b
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0adb_on.ps1"
if errorlevel 1 (
    echo.
    pause
)
