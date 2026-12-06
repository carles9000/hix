@echo off
REM ------------------------------------------------------------------
REM  tests/wdo/bench/go_bench_msvc64.bat
REM
REM  WDO Unified Benchmark - MySQL / PG / SQLite3
REM
REM  Usage: go_bench_msvc64.bat [--cli] [--mode=ssl|plain|both]
REM
REM  Connection env vars (optional):
REM    WDO_MYSQL_HOST, WDO_MYSQL_USER, WDO_MYSQL_PWD, WDO_MYSQL_DB
REM    WDO_MYSQL_PORT, WDO_MYSQL_SSL_CA
REM    WDO_PG_HOST, WDO_PG_USER, WDO_PG_PWD, WDO_PG_DB, WDO_PG_PORT
REM
REM  Benchmark env vars (optional):
REM    BENCH_MODE=ssl|plain|both   (default: both)
REM    BENCH_THREADS=20
REM    BENCH_QUERIES=100
REM    BENCH_POOL=10
REM    BENCH_TIMEOUT_MS=15000
REM    BENCH_S3_KEY=bench-secret
REM ------------------------------------------------------------------

setlocal

set TESTNAME=test_wdo_bench

REM  Init MSVC64 environment
if exist "%ProgramFiles%\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvarsall.bat" (
   call "%ProgramFiles%\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvarsall.bat" amd64 >nul 2>&1
)

REM  Locate HIX root (3 levels up from tests/wdo/bench)
pushd %~dp0..\..\..
set hix=%CD%
popd
set hbdir=c:\harbour
set hbmsvc=%hbdir%\bin\win\msvc64

set include=%include%;%hbdir%\include;%hix%\src\include
set lib=%lib%;%hbdir%\lib

REM  Add all DLL directories to PATH (WDO drivers + HIX msvc64 runtime)
set path=%hix%\resources\dll\msvc64;%hix%\resources\wdo\mysql\dll;%hix%\resources\wdo\pg\dll;%hix%\resources\wdo\sqlite3\dll;c:\windows\system32;c:\windows;%hbmsvc%;%hbdir%;%path%

REM  WDO driver DLL folder hints (picked up by WDO's _WdoResolveDll)
set WDO_PATH_MYSQL=%hix%\resources\wdo\mysql\dll

if exist %TESTNAME%.exe del /f /q %TESTNAME%.exe

hbmk2 -comp=msvc64 %TESTNAME%.hbp
if errorlevel 1 (
   echo [ERROR] Compilacion fallida
   exit /b 1
)

if not exist %TESTNAME%.exe (
   echo [ERROR] El binario %TESTNAME%.exe no se genero
   endlocal
   exit /b 1
)

echo [RUN] .\%TESTNAME%.exe %1 %2 %3 %4 %5 %6 %7 %8 %9
.\%TESTNAME%.exe %1 %2 %3 %4 %5 %6 %7 %8 %9 > result.log
set RC=%ERRORLEVEL%
echo [EXIT] errorlevel=%RC% >> result.log
type result.log
echo [EXIT] errorlevel=%RC%

endlocal
exit /b %RC%
