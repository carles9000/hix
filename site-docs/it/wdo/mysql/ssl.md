# WDO MySQL — SSL/TLS

## 1. Server (`my.ini`)

Aggiungi sotto `[mysqld]` e riavvia MySQL:

```ini
ssl-ca=C:/percorso/certs/ca.pem
ssl-cert=C:/percorso/certs/server-cert.pem
ssl-key=C:/percorso/certs/server-key.pem
```

Per generare i certificati usa lo script incluso:

```bat
cd tests\wdo\mysql
make_ssl_certs.bat
```

Consulta `tests/wdo/mysql/README_ssl.md` per i passi completi.

## 2. Pool dichiarativo (`config.json`)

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
      "ssl_ca":           "C:/percorso/certs/ca.pem"
    }
  }
}
```

## 3. Pool programmatico

```harbour
WDO_InitPoolMySqlEx( "MYSQL", { ;
   "host"     => "127.0.0.1", ;
   "user"     => "root",      ;
   "pwd"      => "...",       ;
   "db"       => "myapp",     ;
   "driver"   => "MARIADB",   ;
   "ssl_mode" => "require",   ;
   "ssl_ca"   => "C:/percorso/certs/ca.pem" } )
```

## 4. Connessione diretta

```harbour
oConn := WDO_MySql():New( cHost, cUser, cPwd, cDb, nPort, .F., NIL, "MARIADB" )
oConn:cSslMode := "require"
oConn:cSslCa   := "C:/percorso/certs/ca.pem"   // solo con verify-ca
oConn:Open()
```

## Parametri SSL

| Parametro | Descrizione |
|---|---|
| `ssl_mode` | `require` — cifrato senza verifica CA; `verify-ca` — verifica la CA |
| `ssl_ca` | Percorso a `ca.pem` (obbligatorio con `verify-ca`) |
| `ssl_cert` | Certificato client (opzionale) |
| `ssl_key` | Chiave privata client (opzionale) |
| `ssl_capath` | Directory dei file CA (opzionale) |
| `ssl_cipher` | Lista di cifrari consentiti (opzionale) |

!!! warning "Driver MARIADB obbligatorio con OpenSSL 3.x"
    `libmysql64.dll` (MySQL Connector/C 6.1) non supporta certificati generati
    con OpenSSL 3.x. Se il server è XAMPP/MariaDB, usa sempre `"driver": "mariadb"`.
