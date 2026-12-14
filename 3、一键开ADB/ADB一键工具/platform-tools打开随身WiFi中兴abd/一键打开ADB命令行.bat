@echo off
chcp 936 >nul
title ADB 命令行 - platform-tools 37.0.1
cd /d "%~dp0"
set "PATH=%~dp0;%PATH%"

echo ============================================================
echo   ADB 一键启动
echo   工具目录：%~dp0
echo ============================================================
echo.

where adb >nul 2>nul
if errorlevel 1 (
    echo [错误] 本目录下找不到 adb.exe，脚本可能被移动或删除了。
    echo.
    pause
    exit /b 1
)

adb start-server

echo ---- 已连接设备 ----
set "DEVFILE=%TEMP%\adb_devices_%RANDOM%.txt"
adb devices > "%DEVFILE%" 2>&1
type "%DEVFILE%"
findstr /r /c:"device$" "%DEVFILE%" >nul
if errorlevel 1 (
    echo.
    echo [提示] 没有检测到在线设备。请检查：USB 线插好、设备已开启 ADB、手机上点"允许调试"。
) else (
    echo.
    echo [OK] 设备已连接，可以开始敲命令了。
)
del "%DEVFILE%" >nul 2>nul

echo.
echo 常用命令：
echo    adb shell              进入设备命令行
echo    adb shell ls /         看设备根目录
echo    adb shell getprop      看系统属性
echo    adb devices            重新列出设备
echo    adb reboot             重启设备
echo    exit                   关闭本窗口
echo.
echo ============================================================
echo.

cmd /k