@echo off
setlocal EnableExtensions
chcp 65001 >nul 2>&1
title 原作者coolapk@WASD_Destroy 二改及封装自动化脚本coolapk@許憶 合作者:coolapk@小鑫不会玩机呀 此脚本已在github开源

call "%~dp0一键伪回锁.bat" -Restore %*
exit /b %ERRORLEVEL%
