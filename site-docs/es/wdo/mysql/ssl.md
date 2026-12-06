# WDO MySQL — SSL/TLS

## 1. Servidor (`my.ini`)

Añade bajo `[mysqld]` y reinicia MySQL:

```ini
ssl-ca=C:/ruta/certs/ca.pem
ssl-cert=C:/ruta/certs/server-cert.pem
ssl-key=C:/ruta/certs/server-key.pem
```

Para generar los certificados usa el script incluido:

```bat
cd tests\wdo\mysql
make_ssl_certs.bat
```

Consulta `tests/wdo/mysql/README_ssl.md` para los pasos completos.

## 2. Pool declarativo (`config.json`)

```json
{
  "databases": {
    "mysql": {
      "driver":           "mariadb",
      "host":             "127.0.0.1",
      "user":             "root",
      "pwd":              "...",
      "db":               "myapp",
      "ssl_mode":         "require",
      "ssl_ca":           "C:/ruta/certs/ca.pem"
    }
  }
}
```

## 3. Pool programático

```harbour
WDO_InitPoolMySqlEx( "MYSQL", { ;
   "host"     => "127.0.0.1", ;
   "user"     => "root",      ;
   "pwd"      => "...",       ;
   "db"       => "myapp",     ;
   "driver"   => "MARIADB",   ;
   "ssl_mode" => "require",   ;
   "ssl_ca"   => "C:/ruta/certs/ca.pem" } )
```

## 4. Conexión directa

```harbour
oConn := WDO_MySql():New( cHost, cUser, cPwd, cDb, nPort, .F., NIL, "MARIADB" )
oConn:cSslMode := "require"
oConn:cSslCa   := "C:/ruta/certs/ca.pem"   // solo si ssl_mode=verify-ca
oConn:Open()
```

## Parámetros SSL

| Parámetro | Descripción |
|---|---|
| `ssl_mode` | `require` — cifrado sin verificar CA; `verify-ca` — verifica la CA |
| `ssl_ca` | Ruta al fichero `ca.pem` (obligatorio con `verify-ca`) |
| `ssl_cert` | Certificado cliente (opcional) |
| `ssl_key` | Clave privada cliente (opcional) |
| `ssl_capath` | Directorio de CAs (opcional) |
| `ssl_cipher` | Lista de cifrados permitidos (opcional) |

!!! warning "Driver MARIADB obligatorio con OpenSSL 3.x"
    `libmysql64.dll` (MySQL Connector/C 6.1) no soporta certificados generados
    con OpenSSL 3.x. Si el servidor es XAMPP/MariaDB, usa siempre `"driver": "mariadb"`.
