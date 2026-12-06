# WDO — Benchmark delle prestazioni

Confronto dei tre driver WDO in condizioni identiche: **MySQL**, **PostgreSQL** e **SQLite3** (plain e SQLCipher).

> Configurazione: 10 thread · 100 query/thread · 1 000 op/workload  
> Ambiente: loopback 127.0.0.1 · Windows 10 Pro · MSVC64  
> Strumento: `tests/wdo/bench/test_wdo_bench.prg`

---

## Risultati (q/s = query al secondo)

| Workload | MySQL plain | MySQL SSL | PG plain | SQLite3 plain | SQLite3 cipher |
|---|---:|---:|---:|---:|---:|
| W1 SELECT 1 | 35.714 | 8.928 | 29.411 | 22.727 | 23.255 |
| W2 INSERT raw | 4.219 | 1.443 | 15.151 | 14.705 | 10.309 |
| W3 Prep.SELECT | 15.873 | 3.875 | 14.492 | 25.000 | 25.000 |
| W4 Prep.INSERT | 4.310 | 1.098 | 10.526 | 12.820 | 8.771 |
| W5 Txn.INSERT | 4.405 | 1.285 | 10.989 | 333.333 | 200.000 |

> PG-SSL non disponibile in questo ambiente di test (server locale senza SSL configurato).

---

## I cinque workload

### W1 · SELECT 1 — latenza di round-trip

Misura solo il costo del protocollo: query → result set → Free(). Nessun I/O su disco.

- **MySQL** guida nelle letture pure (35 K q/s) grazie al suo protocollo binario ottimizzato.  
- **PG** è comparabile (29 K).  
- **SQLite3** paga l'overhead del mutex singleton (22 K).

### W2 · INSERT raw — scrittura senza prepared statement

Ogni chiamata esegue parse + plan + execute. Misura il costo di scrittura senza riutilizzo del piano.

- **MySQL** crolla (4 K q/s): ogni INSERT fa flush al redo log (strict mode).  
- **PG** (15 K) e **SQLite3 WAL+NORMAL** (15 K) differiscono l'fsync → molto più veloci.

### W3 · Prepared SELECT — Prepare + Execute + Free per chiamata

Riflette il pattern comune nei framework che ri-preparano ad ogni request.

- **MySQL e PG**: 14–16 K — il costo di Prepare sulla rete è il collo di bottiglia.  
- **SQLite3**: 25 K — Prepare è locale, nessun round-trip.

### W4 · Prepared INSERT — Prepare + BindParam + Execute + Free

Come W3 ma con scritture. I parametri bind sono il pattern sicuro per prevenire SQL injection.

- **MySQL** (4 K) e **PG** (10 K): limitati dal flush di scrittura.  
- **SQLite3**: 13 K (WAL assorbe gli INSERT, checkpoint differito).

### W5 · Transaction INSERT — BEGIN + INSERT + COMMIT

Misura il costo transazionale completo.

- **MySQL** (4 K) e **PG** (11 K): il COMMIT fa flush esplicito al log delle transazioni.  
- **SQLite3 WAL+NORMAL**: **333 K q/s** — nessun fsync al COMMIT, scrittura nel WAL buffer; checkpoint differito. È il workload dove SQLite3 supera di gran lunga i motori client-server.

---

## Impatto SSL — MySQL

| Workload | plain | SSL | Costo |
|---|---:|---:|:---:|
| W1 SELECT 1 | 35.714 | 8.928 | −75 % |
| W2 INSERT | 4.219 | 1.443 | −66 % |
| W3 Prep.SEL | 15.873 | 3.875 | −76 % |
| W4 Prep.INS | 4.310 | 1.098 | −75 % |
| W5 Txn.INS | 4.405 | 1.285 | −71 % |

SSL aggiunge ~4× di latenza su loopback. In produzione con latenza di rete reale la differenza relativa si riduce perché il round-trip di rete già domina il costo.

---

## Impatto della crittografia — SQLCipher

| Workload | plain | cipher | Costo |
|---|---:|---:|:---:|
| W1 SELECT 1 | 22.727 | 23.255 | ≈ 0 % |
| W2 INSERT | 14.705 | 10.309 | −30 % |
| W3 Prep.SEL | 25.000 | 25.000 | 0 % |
| W4 Prep.INS | 12.820 | 8.771 | −32 % |
| W5 Txn.INS | 333.333 | 200.000 | −40 % |

I SELECT sono quasi insensibili alla crittografia (dati serviti dalla cache delle pagine decifrate). Le scritture pagano il 30–40 % per la ri-cifratura delle pagine WAL ad ogni COMMIT.

---

## Conclusioni

!!! success "SQLite3 — transazioni locali ad alta frequenza"
    **333 K q/s in W5** grazie a WAL+NORMAL (nessun fsync). Ideale per storage sessioni, code locali o database embedded ad alta frequenza.

!!! tip "PG — carichi di scrittura intensiva su rete locale"
    PG supera MySQL negli INSERT (15 K vs 4 K) grazie al suo modello WAL differito. Miglior scelta client-server per carichi di scrittura.

!!! info "MySQL — carichi di lettura pura"
    MySQL guida nei SELECT semplici (35 K q/s) e nei pattern di lettura intensiva.

- **SSL su MySQL** costa ~4× su loopback; in produzione con latenza reale l'impatto relativo è minore.
- **SQLCipher** aggiunge ~30–40 % sulle scritture; le letture senza I/O su disco sono praticamente gratuite.

---

## Riprodurre il benchmark

```bat
cd tests\wdo\bench
go_bench_msvc64.bat --cli --mode=both
```

Variabili d'ambiente opzionali:

| Variabile | Default | Descrizione |
|---|---|---|
| `BENCH_THREADS` | `10` | Thread concorrenti |
| `BENCH_QUERIES` | `100` | Query per thread |
| `BENCH_POOL` | `5` | Dimensione del pool |
| `BENCH_MODE` | `both` | `ssl` / `plain` / `both` |
| `WDO_MYSQL_HOST/USER/PWD/DB/PORT` | `127.0.0.1/root/…/wdo_bench/3306` | Connessione MySQL |
| `WDO_MYSQL_SSL_CA` | — | Percorso al CA cert per SSL |
| `WDO_PG_HOST/USER/PWD/DB/PORT` | `127.0.0.1/postgres/…/wdo_bench/5432` | Connessione PG |
