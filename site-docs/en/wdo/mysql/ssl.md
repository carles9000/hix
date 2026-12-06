# WDO MySQL — SSL/TLS

## 1. Server (`my.ini`)

Add under `[mysqld]` and restart MySQL:

```ini
ssl-ca=C:/path/certs/ca.pem
ssl-cert=C:/path/certs/server-cert.pem
ssl-key=C:/path/certs/server-key.pem
```

To generate the certificates use the included script:

```bat
cd tests\wdo\mysql
make_ssl_certs.bat
```

See `tests/wdo/mysql/README_ssl.md` for the full steps.

## 2. Declarative pool (`config.json`)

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
      "ssl_ca":           "C:/path/certs/ca.pem"
    }
  }
}
```

## 3. Programmatic pool

```harbour
WDO_InitPoolMySqlEx( "MYSQL", { ;
   "host"     => "127.0.0.1", ;
   "user"     => "root",      ;
   "pwd"      => "...",       ;
   "db"       => "myapp",     ;
   "driver"   => "MARIADB",   ;
   "ssl_mode" => "require",   ;
   "ssl_ca"   => "C:/path/certs/ca.pem" } )
```

## 4. Direct connection

```harbour
oConn := WDO_MySql():New( cHost, cUser, cPwd, cDb, nPort, .F., NIL, "MARIADB" )
oConn:cSslMode := "require"
oConn:cSslCa   := "C:/path/certs/ca.pem"   // only needed for verify-ca
oConn:Open()
```

## SSL parameters

| Parameter | Description |
|---|---|
| `ssl_mode` | `require` — encrypted, no CA verification; `verify-ca` — verifies the CA |
| `ssl_ca` | Path to `ca.pem` (required with `verify-ca`) |
| `ssl_cert` | Client certificate (optional) |
| `ssl_key` | Client private key (optional) |
| `ssl_capath` | Directory of CA files (optional) |
| `ssl_cipher` | Allowed cipher list (optional) |

!!! warning "MARIADB driver required with OpenSSL 3.x"
    `libmysql64.dll` (MySQL Connector/C 6.1) does not support certificates
    generated with OpenSSL 3.x. If the server is XAMPP/MariaDB, always use
    `"driver": "mariadb"`.
