# WDO — Performance Benchmark

Driver comparison under identical conditions: **MySQL**, **PostgreSQL** and **SQLite3** (plain and SQLCipher).

> Setup: 10 threads · 100 queries/thread · 1 000 ops/workload  
> Environment: loopback 127.0.0.1 · Windows 10 Pro · MSVC64  
> Tool: `tests/wdo/bench/test_wdo_bench.prg`

---

## Results (q/s = queries per second)

| Workload | MySQL plain | MySQL SSL | PG plain | SQLite3 plain | SQLite3 cipher |
|---|---:|---:|---:|---:|---:|
| W1 SELECT 1 | 35,714 | 8,928 | 29,411 | 22,727 | 23,255 |
| W2 INSERT raw | 4,219 | 1,443 | 15,151 | 14,705 | 10,309 |
| W3 Prep.SELECT | 15,873 | 3,875 | 14,492 | 25,000 | 25,000 |
| W4 Prep.INSERT | 4,310 | 1,098 | 10,526 | 12,820 | 8,771 |
| W5 Txn.INSERT | 4,405 | 1,285 | 10,989 | 333,333 | 200,000 |

> PG-SSL not available in this test environment (local server without SSL configured).

---

## The five workloads

### W1 · SELECT 1 — round-trip latency

Measures protocol cost only: query → result set → Free(). No disk I/O.

- **MySQL** leads in pure reads (35 K q/s) due to its optimised binary protocol.  
- **PG** is comparable (29 K).  
- **SQLite3** pays the singleton mutex overhead (22 K).

### W2 · INSERT raw — write without prepared statement

Each call does parse + plan + execute. Measures write cost without plan reuse.

- **MySQL** drops sharply (4 K q/s): each INSERT flushes to the redo log (strict mode).  
- **PG** (15 K) and **SQLite3 WAL+NORMAL** (15 K) defer fsync → much faster.

### W3 · Prepared SELECT — Prepare + Execute + Free per call

Reflects the common framework pattern where statements are re-prepared each request.

- **MySQL and PG**: 14–16 K — Prepare over the network is the bottleneck.  
- **SQLite3**: 25 K — Prepare is local, no round-trip.

### W4 · Prepared INSERT — Prepare + BindParam + Execute + Free

Same as W3 but with writes. Bind parameters are the safe pattern to prevent SQL injection.

- **MySQL** (4 K) and **PG** (10 K): limited by the write flush.  
- **SQLite3**: 13 K (WAL absorbs INSERTs, checkpoint deferred).

### W5 · Transaction INSERT — BEGIN + INSERT + COMMIT

Measures the full transactional cost.

- **MySQL** (4 K) and **PG** (11 K): COMMIT flushes explicitly to the transaction log.  
- **SQLite3 WAL+NORMAL**: **333 K q/s** — no fsync on COMMIT, write to WAL buffer; checkpoint deferred. This is the workload where SQLite3 outperforms client-server engines by a wide margin.

---

## SSL overhead — MySQL

| Workload | plain | SSL | Cost |
|---|---:|---:|:---:|
| W1 SELECT 1 | 35,714 | 8,928 | −75 % |
| W2 INSERT | 4,219 | 1,443 | −66 % |
| W3 Prep.SEL | 15,873 | 3,875 | −76 % |
| W4 Prep.INS | 4,310 | 1,098 | −75 % |
| W5 Txn.INS | 4,405 | 1,285 | −71 % |

SSL adds ~4× latency on loopback. In production with real network latency the relative difference shrinks because the network round-trip already dominates the cost.

---

## Encryption overhead — SQLCipher

| Workload | plain | cipher | Cost |
|---|---:|---:|:---:|
| W1 SELECT 1 | 22,727 | 23,255 | ≈ 0 % |
| W2 INSERT | 14,705 | 10,309 | −30 % |
| W3 Prep.SEL | 25,000 | 25,000 | 0 % |
| W4 Prep.INS | 12,820 | 8,771 | −32 % |
| W5 Txn.INS | 333,333 | 200,000 | −40 % |

SELECTs are barely affected by encryption (data served from the decrypted page cache). Writes pay 30–40 % for re-encrypting WAL pages on each COMMIT.

---

## Conclusions

!!! success "SQLite3 — high-frequency local transactions"
    **333 K q/s on W5** thanks to WAL+NORMAL (no fsync). Ideal for session storage, local queues, or embedded high-frequency databases.

!!! tip "PG — write-heavy workloads on local network"
    PG beats MySQL on INSERTs (15 K vs 4 K) due to its deferred WAL model. Best client-server choice for write-intensive loads.

!!! info "MySQL — pure read workloads"
    MySQL leads in simple SELECTs (35 K q/s) and read-heavy patterns.

- **SSL on MySQL** costs ~4× on loopback; in production with real latency the relative impact is lower.
- **SQLCipher** adds ~30–40 % on writes; reads without disk I/O are practically free.

---

## Reproduce the benchmark

```bat
cd tests\wdo\bench
go_bench_msvc64.bat --cli --mode=both
```

Optional environment variables:

| Variable | Default | Description |
|---|---|---|
| `BENCH_THREADS` | `10` | Concurrent threads |
| `BENCH_QUERIES` | `100` | Queries per thread |
| `BENCH_POOL` | `5` | Pool size |
| `BENCH_MODE` | `both` | `ssl` / `plain` / `both` |
| `WDO_MYSQL_HOST/USER/PWD/DB/PORT` | `127.0.0.1/root/…/wdo_bench/3306` | MySQL connection |
| `WDO_MYSQL_SSL_CA` | — | Path to CA cert for SSL |
| `WDO_PG_HOST/USER/PWD/DB/PORT` | `127.0.0.1/postgres/…/wdo_bench/5432` | PG connection |
