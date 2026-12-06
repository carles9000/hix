@echo off
REM make_ssl_certs.bat — genera cadena PKI para tests MySQL SSL
REM Resultado en certs\: ca.pem, server-cert.pem, server-key.pem,
REM                       client-cert.pem, client-key.pem

setlocal
cd /d "%~dp0"

REM --- Detectar OpenSSL ---
set OPENSSL=

where openssl >nul 2>&1
if not errorlevel 1 set OPENSSL=openssl

if "%OPENSSL%"=="" if exist "C:\xampp\apache\bin\openssl.exe"              set "OPENSSL=C:\xampp\apache\bin\openssl.exe"
if "%OPENSSL%"=="" if exist "C:\OpenSSL-Win64\bin\openssl.exe"             set "OPENSSL=C:\OpenSSL-Win64\bin\openssl.exe"
if "%OPENSSL%"=="" if exist "C:\Program Files\OpenSSL-Win64\bin\openssl.exe" set "OPENSSL=C:\Program Files\OpenSSL-Win64\bin\openssl.exe"

if "%OPENSSL%"=="" (
    echo.
    echo ERROR: openssl.exe no encontrado.
    echo Instala XAMPP o OpenSSL para Windows y vuelve a ejecutar.
    echo.
    pause
    exit /b 1
)

echo OpenSSL: %OPENSSL%
"%OPENSSL%" version
echo.

REM --- Crear directorio ---
if not exist certs mkdir certs
cd certs

REM --- Limpiar generaciones anteriores ---
if exist ca.pem          del /f /q ca.pem
if exist ca-key.pem      del /f /q ca-key.pem
if exist server-cert.pem del /f /q server-cert.pem
if exist server-key.pem  del /f /q server-key.pem
if exist client-cert.pem del /f /q client-cert.pem
if exist client-key.pem  del /f /q client-key.pem
if exist server-req.pem  del /f /q server-req.pem
if exist client-req.pem  del /f /q client-req.pem

echo [1/5] CA key + CA cert (autofirmado, 10 anyos)...
"%OPENSSL%" genrsa -out ca-key.pem 2048
if errorlevel 1 goto :error
"%OPENSSL%" req -new -x509 -nodes -days 3650 -key ca-key.pem -out ca.pem -subj "/CN=HIX-MySQL-Test-CA/O=HIX/C=ES"
if errorlevel 1 goto :error

echo [2/5] Server key...
"%OPENSSL%" genrsa -out server-key.pem 2048
if errorlevel 1 goto :error

echo [3/5] Server cert firmado por CA...
"%OPENSSL%" req -new -key server-key.pem -out server-req.pem -subj "/CN=MySQL-Server/O=HIX/C=ES"
if errorlevel 1 goto :error
"%OPENSSL%" x509 -req -in server-req.pem -days 3650 -CA ca.pem -CAkey ca-key.pem -CAcreateserial -out server-cert.pem
if errorlevel 1 goto :error
del /f /q server-req.pem

echo [4/5] Client key...
"%OPENSSL%" genrsa -out client-key.pem 2048
if errorlevel 1 goto :error

echo [5/5] Client cert firmado por CA...
"%OPENSSL%" req -new -key client-key.pem -out client-req.pem -subj "/CN=MySQL-Client/O=HIX/C=ES"
if errorlevel 1 goto :error
"%OPENSSL%" x509 -req -in client-req.pem -days 3650 -CA ca.pem -CAkey ca-key.pem -CAcreateserial -out client-cert.pem
if errorlevel 1 goto :error
del /f /q client-req.pem
if exist ca.srl del /f /q ca.srl

echo.
echo Certificados generados en %~dp0certs\
dir /b
echo.
echo Siguiente: ver README_ssl.md (Paso 2 - editar my.ini)
pause
goto :end

:error
echo.
echo ERROR en la generacion (errorlevel=%errorlevel%)
pause
exit /b 1

:end
endlocal
