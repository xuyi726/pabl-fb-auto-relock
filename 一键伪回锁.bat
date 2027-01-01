@echo off
setlocal EnableExtensions
chcp 65001 >nul 2>&1
title 原作者coolapk@WASD_Destroy 二改及封装自动化脚本coolapk@許憶 合作者:coolapk@小鑫不会玩机呀 此脚本已在github开源

set "SCRIPT_DIR=%~dp0"
set "PS_SCRIPT=%SCRIPT_DIR%scripts\pabl_auto_relock.ps1"

if not exist "%PS_SCRIPT%" (
    echo.
    echo [错误] 未找到核心脚本文件: "%PS_SCRIPT%"
    echo 请完整解压整个仓库压缩包后再双击运行，不要只单独拖出 .bat 文件！
    echo.
    pause
    exit /b 1
)

set "PS_EXE="
if exist "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" (
    set "PS_EXE=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
) else (
    where powershell.exe >nul 2>&1
    if not errorlevel 1 (
        set "PS_EXE=powershell.exe"
    ) else (
        where pwsh.exe >nul 2>&1
        if errorlevel 1 (
            echo.
            echo [错误] 当前 Windows 系统未检测到 PowerShell，无法运行脚本。
            echo.
            pause
            exit /b 1
        )
        set "PS_EXE=pwsh.exe"
    )
)

"%PS_EXE%" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%PS_SCRIPT%" %*
set "EXIT_CODE=%ERRORLEVEL%"

if not "%EXIT_CODE%"=="0" (
    echo.
    echo ========================================================================
    echo [脚本异常退出，错误码: %EXIT_CODE%]
    echo 如未到写盘阶段，您的手机分区未被任何修改，可放心排查原因后重试。
    echo 如在写盘或重启后遇到异常，请查看 backups 目录中的《失败救援指南.txt》。
    echo ========================================================================
    echo.
    pause
)

exit /b %EXIT_CODE%
