# WDO — Benchmark de rendimiento

Comparativa de los tres drivers WDO en condiciones idénticas: **MySQL**, **PostgreSQL** y **SQLite3** (plain y SQLCipher).

> Configuración: 10 hilos · 100 queries/hilo · 1 000 ops/workload  
> Entorno: loopback 127.0.0.1 · Windows 10 Pro · MSVC64  
> Herramienta: `tests/wdo/bench/test_wdo_bench.prg`

---

## Resultados (q/s = queries por segundo)

| Workload | MySQL plain | MySQL SSL | PG plain | SQLite3 plain | SQLite3 cipher |
|---|---:|---:|---:|---:|---:|
| W1 SELECT 1 | 35 714 | 8 928 | 29 411 | 22 727 | 23 255 |
| W2 INSERT raw | 4 219 | 1 443 | 15 151 | 14 705 | 10 309 |
| W3 Prep.SELECT | 15 873 | 3 875 | 14 492 | 25 000 | 25 000 |
| W4 Prep.INSERT | 4 310 | 1 098 | 10 526 | 12 820 | 8 771 |
| W5 Txn.INSERT | 4 405 | 1 285 | 10 989 | 333 333 | 200 000 |

> PG-SSL no disponible en este banco de pruebas (servidor local sin SSL activado).

---

## Los cinco workloads

### W1 · SELECT 1 — latencia de round-trip

Mide únicamente el coste del protocolo: query → result set → Free(). Sin I/O de disco.

- **MySQL** lidera en lectura pura (35 K q/s) por su protocolo binario optimizado.  
- **PG** es comparable (29 K).  
- **SQLite3** paga el overhead del mutex singleton (22 K).

### W2 · INSERT raw — escritura sin prepared statement

Cada llamada hace parse + plan + execute. Mide el coste de escritura sin reutilización de plan.

- **MySQL** cae bruscamente (4 K q/s): cada INSERT hace flush al redo log (modo estricto).  
- **PG** (15 K) y **SQLite3 WAL+NORMAL** (15 K) difieren el fsync → mucho más rápido.

### W3 · Prepared SELECT — Prepare + Execute + Free por llamada

Refleja el caso habitual en frameworks que repreparan en cada request.

- **MySQL y PG**: 14–16 K — el coste de Prepare sobre red domina.  
- **SQLite3**: 25 K — Prepare es local, sin round-trip.

### W4 · Prepared INSERT — Prepare + BindParam + Execute + Free

Como W3 pero con escritura. El patrón de bind es la forma segura de evitar SQL injection.

- **MySQL** (4 K) y **PG** (10 K): limitados por el flush de escritura.  
- **SQLite3**: 13 K (WAL absorbe los INSERTs, checkpoint diferido).

### W5 · Transaction INSERT — BEGIN + INSERT + COMMIT

Mide el coste transaccional completo.

- **MySQL** (4 K) y **PG** (11 K): el COMMIT hace flush explícito al log de transacciones.  
- **SQLite3 WAL+NORMAL**: **333 K q/s** — sin fsync en COMMIT, escritura en WAL buffer; el checkpoint se difiere. Es el workload donde SQLite3 supera con diferencia a los motores cliente-servidor.

---

## Impacto del SSL — MySQL

| Workload | plain | SSL | Coste |
|---|---:|---:|:---:|
| W1 SELECT 1 | 35 714 | 8 928 | −75 % |
| W2 INSERT | 4 219 | 1 443 | −66 % |
| W3 Prep.SEL | 15 873 | 3 875 | −76 % |
| W4 Prep.INS | 4 310 | 1 098 | −75 % |
| W5 Txn.INS | 4 405 | 1 285 | −71 % |

SSL añade ~4× de latencia sobre loopback. En producción con red real la diferencia se reduce porque el round-trip de red ya domina el coste.

---

## Impacto del cifrado — SQLCipher

| Workload | plain | cipher | Coste |
|---|---:|---:|:---:|
| W1 SELECT 1 | 22 727 | 23 255 | ≈ 0 % |
| W2 INSERT | 14 705 | 10 309 | −30 % |
| W3 Prep.SEL | 25 000 | 25 000 | 0 % |
| W4 Prep.INS | 12 820 | 8 771 | −32 % |
| W5 Txn.INS | 333 333 | 200 000 | −40 % |

Los SELECTs son casi insensibles al cifrado (datos en caché de páginas descifradas). Las escrituras pagan un 30–40 % por el re-cifrado de páginas WAL en cada COMMIT.

---

## Conclusiones

!!! success "SQLite3 — transacciones locales de alta frecuencia"
    **333 K q/s en W5** gracias a WAL+NORMAL (sin fsync). Idóneo para datos de sesión, colas locales o bases de datos embebidas.

!!! tip "PG — escritura intensiva sobre red local"
    PG supera a MySQL en INSERTs (15 K vs 4 K) por su modelo de WAL diferido. Mejor opción cliente-servidor para cargas de escritura.

!!! info "MySQL — lectura pura"
    MySQL destaca en SELECTs simples (35 K q/s) y workloads de lectura pura.

- **SSL en MySQL** cuesta ~4× sobre loopback; en producción con latencia real el impacto relativo es menor.
- **SQLCipher** añade ~30–40 % de coste en escrituras; lecturas sin I/O son prácticamente gratuitas.

---

## Reproducir el benchmark

```bat
cd tests\wdo\bench
go_bench_msvc64.bat --cli --mode=both
```

Variables de entorno opcionales:

| Variable | Default | Descripción |
|---|---|---|
| `BENCH_THREADS` | `10` | Hilos concurrentes |
| `BENCH_QUERIES` | `100` | Queries por hilo |
| `BENCH_POOL` | `5` | Tamaño del pool |
| `BENCH_MODE` | `both` | `ssl` / `plain` / `both` |
| `WDO_MYSQL_HOST/USER/PWD/DB/PORT` | `127.0.0.1/root/…/wdo_bench/3306` | Conexión MySQL |
| `WDO_MYSQL_SSL_CA` | — | Ruta al CA cert para SSL |
| `WDO_PG_HOST/USER/PWD/DB/PORT` | `127.0.0.1/postgres/…/wdo_bench/5432` | Conexión PG |
