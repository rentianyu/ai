@echo off
setlocal EnableExtensions EnableDelayedExpansion
title Windows NTP Server Switch v1.0.0

rem ==================================================================
rem  Windows NTP 时间服务器开关
rem  作者：小贝塔   版本：1.0.0   许可证：MIT
rem
rem  双击运行（会自动申请管理员权限）：
rem    1 开启 NTP 服务器   2 关闭   3 刷新状态   0 退出
rem  也可以在命令行直接指定动作：
rem    ntp-server.bat status | enable | disable
rem ==================================================================

rem 切换控制台代码页到 936，保证本文件内的 GBK 中文正常显示；退出时还原
for /f "tokens=2 delims=:" %%a in ('chcp') do set "OLDCP=%%a"
set "OLDCP=%OLDCP: =%"
chcp 936 >nul 2>&1

set "NTP_KEY=HKLM\SYSTEM\CurrentControlSet\Services\W32Time\TimeProviders\NtpServer"
set "CFG_KEY=HKLM\SYSTEM\CurrentControlSet\Services\W32Time\Config"
set "FW_NAME=NTP Server (UDP 123)"
set "UPSTREAM=ntp.aliyun.com,0x9 ntp.tencent.com,0x9"

rem ---------------- 参数解析（先去掉参数里可能残留的引号，避免 "a"=="b" 解析失败） ----------------
set "A1=%~1"
if defined A1 set A1=%A1:"=%
set "A2=%~2"
if defined A2 set A2=%A2:"=%
set "MODE=menu"
if /i "%A1%"=="status"  set "MODE=status"
if /i "%A1%"=="enable"  set "MODE=enable"
if /i "%A1%"=="on"      set "MODE=enable"
if /i "%A1%"=="disable" set "MODE=disable"
if /i "%A1%"=="off"     set "MODE=disable"
if /i "%A1%"=="-no-upstream" set "NO_UPSTREAM=1"
if /i "%A2%"=="-no-upstream" set "NO_UPSTREAM=1"

rem ---------------- 管理员权限检查（status 只读，不提权） ----------------
if /i "%MODE%"=="status" goto :after_admin
fltmc >nul 2>&1
if not errorlevel 1 goto :after_admin
echo 正在请求管理员权限，请在 UAC 窗口点「是」...
set "ARGV=%*"
if not defined ARGV goto :elevate_noargs
powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -ArgumentList '%ARGV%' -Verb RunAs"
exit /b
:elevate_noargs
powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
exit /b

:after_admin
if /i "%MODE%"=="status"  goto :do_status
if /i "%MODE%"=="enable"  goto :do_enable
if /i "%MODE%"=="disable" goto :do_disable

rem ---------------- 交互菜单 ----------------
:menu
echo.
echo Windows NTP Server Switch v1.0.0
call :read_state
call :show_state
echo.
echo   1  开启 NTP 服务器（让局域网设备来对时）
echo   2  关闭 NTP 服务器（恢复为普通客户端）
echo   3  刷新状态
echo   0  退出
echo.
set "CH="
set /p "CH=请输入 1/2/3/0: "
if "%CH%"=="1" goto :do_enable
if "%CH%"=="2" goto :do_disable
if "%CH%"=="3" goto :menu
if "%CH%"=="0" goto :end
echo 输入无效，请重新选择。
goto :menu

rem ==================================================================
rem  读取真实状态：注册表 + 服务 + 防火墙，不依赖任何状态文件
rem ==================================================================
:read_state
set "ENABLED=0"
set "ANNOUNCE=10"
set "SVC=STOPPED"
set "FW=0"
set "RV="

for /f "tokens=2,3" %%a in ('reg query "%NTP_KEY%" /v Enabled 2^>nul ^| findstr /i "REG_DWORD"') do set "RV=%%b"
if defined RV set /a ENABLED=RV >nul 2>&1

set "RV="
for /f "tokens=2,3" %%a in ('reg query "%CFG_KEY%" /v AnnounceFlags 2^>nul ^| findstr /i "REG_DWORD"') do set "RV=%%b"
if defined RV set /a ANNOUNCE=RV >nul 2>&1

set /a "ANN_BIT=ANNOUNCE & 1" >nul 2>&1
if not defined ANN_BIT set "ANN_BIT=0"

sc query w32time 2>nul | findstr /i "RUNNING" >nul 2>&1 && set "SVC=RUNNING"

netsh advfirewall firewall show rule name="%FW_NAME%" >nul 2>&1
if errorlevel 1 (set "FW=0") else (set "FW=1")

set "SERVING=0"
if "%ENABLED%"=="1" if "%ANN_BIT%"=="1" if "%SVC%"=="RUNNING" if "%FW%"=="1" set "SERVING=1"
exit /b 0

rem ==================================================================
rem  显示状态
rem ==================================================================
:show_state
set "M1=--"
if "%ENABLED%"=="1" set "M1=[OK]"
set "M2=--"
if "%ANN_BIT%"=="1" set "M2=[OK]"
set "M3=--"
if "%SVC%"=="RUNNING" set "M3=[OK]"
set "M4=--"
if "%FW%"=="1" set "M4=[OK]"

echo.
echo 当前配置
echo ----------------------------------------------------------------
echo   NtpServer\Enabled        : %ENABLED%          %M1%
echo   AnnounceFlags            : %ANNOUNCE%         %M2%
echo   W32Time service          : %SVC%   %M3%
echo   Firewall UDP/123 inbound : %FW%          %M4%
echo ----------------------------------------------------------------
if "%SERVING%"=="1" (
    echo   结论：本机正在对局域网提供 NTP 时间服务
) else (
    echo   结论：本机仅作为 NTP 客户端，未对外提供时间
)
exit /b 0

rem ==================================================================
rem  只查看状态
rem ==================================================================
:do_status
echo.
echo Windows NTP Server Switch v1.0.0
call :read_state
call :show_state
echo.
echo 提示：w32tm /query /status 查看时间源与层级详情
goto :end

rem ==================================================================
rem  开启
rem ==================================================================
:do_enable
echo.
echo == 开启 NTP 服务器 ==
call :read_state
echo 当前：NtpServer\Enabled=%ENABLED%   AnnounceFlags=%ANNOUNCE%   服务=%SVC%
echo.

echo [1/5] 写注册表：NtpServer\Enabled=1，AnnounceFlags=5
reg add "%NTP_KEY%" /v Enabled /t REG_DWORD /d 1 /f >nul 2>&1
if errorlevel 1 goto :fail_reg
reg add "%CFG_KEY%" /v AnnounceFlags /t REG_DWORD /d 5 /f >nul 2>&1
if errorlevel 1 goto :fail_reg
echo   [OK]

if defined NO_UPSTREAM goto :enable_upstream_skip
echo [2/5] 配置上游时间源：%UPSTREAM%
w32tm /config /manualpeerlist:"%UPSTREAM%" /syncfromflags:manual /reliable:yes /update >nul 2>&1
if errorlevel 1 (
    echo   [警告] w32tm /config 失败，上游时间源未更新
) else (
    echo   [OK]
)
goto :enable_restart
:enable_upstream_skip
echo [2/5] 保留现有上游时间源（未改动）

:enable_restart
echo [3/5] 重启 Windows Time 服务
net stop w32time >nul 2>&1
ping -n 3 127.0.0.1 >nul 2>&1
sc query w32time 2>nul | findstr /i "RUNNING" >nul 2>&1
if not errorlevel 1 goto :enable_svc_ok
net start w32time >nul 2>&1
if errorlevel 1 (
    echo   [警告] Windows Time 服务启动失败，请检查服务状态
) else (
    echo   [OK]
)
goto :enable_resync
:enable_svc_ok
echo   [OK]

:enable_resync
echo [4/5] 强制与上游对时
w32tm /resync /force >nul 2>&1
if errorlevel 1 (
    echo   [警告] 对时失败：本机可能访问不到 UDP 123，对外提供的时间可能漂移
) else (
    echo   [OK]
)

echo [5/5] 防火墙放行入站 UDP 123
netsh advfirewall firewall delete rule name="%FW_NAME%" >nul 2>&1
netsh advfirewall firewall add rule name="%FW_NAME%" dir=in action=allow protocol=UDP localport=123 profile=any >nul 2>&1
if errorlevel 1 (
    echo   [失败] 添加防火墙规则失败
    goto :fail
)
echo   [OK]

call :read_state
call :show_state
if not "%SERVING%"=="1" goto :enable_incomplete
call :show_client_hint
echo.
echo NTP 服务器已开启。
goto :end

:enable_incomplete
echo.
echo 配置已写入，但状态检查仍显示「未提供服务」，请检查上面标 -- 的项。
goto :end

rem ==================================================================
rem  关闭
rem ==================================================================
:do_disable
echo.
echo == 关闭 NTP 服务器 ==
call :read_state
echo 当前：NtpServer\Enabled=%ENABLED%   AnnounceFlags=%ANNOUNCE%   服务=%SVC%
echo.

echo [1/3] 写注册表：NtpServer\Enabled=0，AnnounceFlags=10
reg add "%NTP_KEY%" /v Enabled /t REG_DWORD /d 0 /f >nul 2>&1
if errorlevel 1 goto :fail_reg
reg add "%CFG_KEY%" /v AnnounceFlags /t REG_DWORD /d 10 /f >nul 2>&1
if errorlevel 1 goto :fail_reg
echo   [OK]

echo [2/3] 删除 NTP 防火墙规则
netsh advfirewall firewall delete rule name="%FW_NAME%" >nul 2>&1
echo   [OK]

echo [3/3] 重启 Windows Time 服务
net stop w32time >nul 2>&1
ping -n 3 127.0.0.1 >nul 2>&1
sc query w32time 2>nul | findstr /i "RUNNING" >nul 2>&1
if not errorlevel 1 goto :disable_svc_ok
net start w32time >nul 2>&1
if errorlevel 1 (
    echo   [警告] Windows Time 服务启动失败
) else (
    echo   [OK]
)
goto :disable_done
:disable_svc_ok
echo   [OK]

:disable_done
call :read_state
call :show_state
if "%SERVING%"=="0" (
    echo.
    echo NTP 服务器已关闭，本机恢复为普通时间客户端（仍会向外对时）。
) else (
    echo.
    echo 状态检查仍显示「正在提供服务」，请检查上面标 [OK] 的项。
)
goto :end

rem ==================================================================
rem  辅助：打印客户端接入命令
rem ==================================================================
:show_client_hint
set "MYIP="
for /f "tokens=2 delims=:" %%a in ('ipconfig ^| findstr /i "IPv4"') do (
    if not defined MYIP (
        set "T=%%a"
        set "T=!T: =!"
        if /i not "!T:~0,7!"=="169.254" if /i not "!T:~0,3!"=="127" set "MYIP=!T!"
    )
)
echo.
echo 局域网客户端可执行（在客户端上运行）：
if defined MYIP (
    echo   本机 IP：!MYIP!
    echo   w32tm /config /manualpeerlist:"!MYIP!,0x9" /syncfromflags:manual /reliable:no /update
) else (
    echo   w32tm /config /manualpeerlist:"本机IP,0x9" /syncfromflags:manual /reliable:no /update
)
echo   然后执行：w32tm /resync
echo.
echo 本机自检：w32tm /stripchart /computer:127.0.0.1
exit /b 0

rem ==================================================================
rem  失败与退出
rem ==================================================================
:fail_reg
echo   [失败] 写注册表失败，请确认本脚本以管理员身份运行。
:fail
echo.
echo 操作未完成。
goto :end

:end
if defined OLDCP chcp %OLDCP% >nul 2>&1
if /i "%MODE%"=="status" goto :end_silent
echo.
echo 按任意键退出...
pause >nul
:end_silent
endlocal
exit /b 0
