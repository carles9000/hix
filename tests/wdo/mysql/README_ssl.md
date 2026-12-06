# Configurar MySQL para SSL — Guía paso a paso

Permite ejecutar los tests SSL-05 y SSL-07 (`ssl_mode=verify-ca`)
que actualmente aparecen como SKIP por falta de CA cert.

---

## Requisitos

- MySQL/MariaDB corriendo (XAMPP u otro)
- OpenSSL disponible — XAMPP lo incluye en `C:\xampp\apache\bin\openssl.exe`.
  Alternativa: instalar [OpenSSL para Windows](https://slproweb.com/products/Win32OpenSSL.html) (Win64 Light es suficiente).

---

## Paso 1 — Generar los certificados

Desde este directorio:

```bat
make_ssl_certs.bat
```

Genera en `certs\`:

| Fichero | Para qué |
|---|---|
| `ca.pem` | CA cert — se pasa a MySQL y al test |
| `ca-key.pem` | CA private key — guardar, no compartir |
| `server-cert.pem` | Server cert — MySQL lo usa para identificarse |
| `server-key.pem` | Server private key — MySQL lo usa |
| `client-cert.pem` | Client cert — opcional, para `verify-full` |
| `client-key.pem` | Client key — opcional, para `verify-full` |

---

## Paso 2 — Configurar MySQL

Editar el `my.ini` de mysql activo. 

Buscar la sección `[mysqld]` y añadir las tres líneas SSL
usando la **ruta absoluta con barras** al directorio `certs\`:

```ini
[mysqld]
# ... configuración existente ...

# SSL/TLS — generado con make_ssl_certs.bat
ssl-ca=.../tests/wdo/mysql/certs/ca.pem
ssl-cert=.../tests/wdo/mysql/certs/server-cert.pem
ssl-key=.../tests/wdo/mysql/certs/server-key.pem
```

> **Nota**: ajustar la ruta si el proyecto está en una ubicación diferente.
> Usar siempre `/` (barra forward), no `\`, para evitar problemas de escape.

---

## Paso 3 — Reiniciar MySQL

**XAMPP**: panel de control → Stop MySQL → Start MySQL.

**Servicio Windows**:
```bat
net stop MySQL
net start MySQL
```

---

## Paso 4 — Verificar que SSL está activo

Conectar a MySQL y ejecutar:

```sql
SHOW VARIABLES LIKE 'ssl_%';
SHOW STATUS  LIKE 'Ssl_cipher';
```

Resultado esperado:

```
ssl_ca     | .../certs/ca.pem
ssl_cert   | .../certs/server-cert.pem
ssl_key    | .../certs/server-key.pem
Ssl_cipher | TLS_AES_256_GCM_SHA384   (o similar, no vacío)
```

Si `ssl_ca` sigue vacío o `Ssl_cipher` está vacío: revisar el `my.ini`
y los permisos del fichero (el proceso MySQL debe poder leer los `.pem`).

---

## Paso 5 — Ejecutar el test

```bat
go_mysql_msvc64.bat --cli
```

O con la variable de entorno para confirmar la ruta del CA:

```bat
set WDO_MYSQL_SSL_CA=.../tests\wdo\mysql\certs\ca.pem
go_mysql_msvc64.bat --cli
```
---

## Paso 6 (opcional) — verify-full con client cert

`verify-full` valida además el hostname del servidor.
Requiere que el `CN` del server cert coincida con el host de conexión.
El cert generado por `make_ssl_certs.bat` usa `CN=MySQL-Server`,
no `localhost`, así que `verify-full` fallará con un error de hostname.

Para activar `verify-full`:

1. Regenerar el server cert con `CN=localhost`:
   ```bat
   openssl req -new -key certs\server-key.pem -out tmp-req.pem -subj "/CN=localhost/O=HIX/C=ES"
   openssl x509 -req -in tmp-req.pem -days 3650 -CA certs\ca.pem -CAkey certs\ca-key.pem -CAcreateserial -out certs\server-cert.pem
   del tmp-req.pem
   ```
2. Reiniciar MySQL.
3. En el test, cambiar `ssl_mode` a `verify-full` y pasar también
   `ssl_cert` + `ssl_key` del cliente.

