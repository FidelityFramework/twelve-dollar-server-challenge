# Clef Native (`clef-ubuntu-braidpoint`)

First-pass pure-Clef submission for the **$12 Server Challenge**, compiled directly from `.clef` source via **`clef 0.5.0-selfhost`** through **LLVM → LLD** (zero `.NET`, zero `llc`, zero `opt`, zero `-O` on Clef IR, zero C glue) and statically linked against pinned **SQLite `3.50.4`** through Farscape-derived pure-NTU bindings (`bindings/Fidelity.SQLite/`).

## Front-End Mode (Rule 9)

- **Direct (`0.0.0.0:80`)** — honors `HOST` and `PORT` environment variables verbatim (including `HOST=127.0.0.1 PORT=3000` under `test/run.sh` or behind Nginx).

## Stack & Versions

- **Language / Compiler**: Clef (`clef 0.5.0-selfhost`, pure-Clef self-hosted toolchain: `.clef` → portable MLIR → LLVM IR → `llvm-as` → `ld.lld`; zero `.NET`, zero `llc`, zero `-O` on Clef IR)
- **Database Driver / Binding**: `Fidelity.SQLite` (`0.2.0`, `bindings/Fidelity.SQLite/`, derived from Farscape v2 LP64 SQLite overlays) statically linked against SHA-256-pinned SQLite **`3.50.4`** (`build/sqlite/libsqlite3.a`, zero dynamic `libsqlite3.so` `DT_NEEDED`)
- **HTTP Transport**: Single-threaded, non-blocking Linux `epoll` HTTP/1.1 keep-alive server with zero-copy `writev()` scatter-gather (`src/Main.clef`, `src/PosixHost.clef`)
- **JSON & Crypto**: Zero-allocation RFC 8259 JSON validator/decoder/serializer (`src/Json.clef`) and pure-Clef SHA-256 + precomputed-midstate HS256 JWT verifier (`src/Crypto.clef`)

## Zero-Copy Architecture & Design

1. **Zero-Copy `GET /posts/:id` Directly from SQLite's Page Cache (`writev`)**:
   - `sqlite3_column_text` returns NUL-terminated borrowed pointers into SQLite's in-memory page cache.
   - A single SIMD `strcspn` check verifies zero quotes, backslashes, or control bytes `< 0x20`; on the fast path, `writev(fd, iov, 7)` streams HTTP header + static JSON keys + SQLite's borrowed `body`, `created_at`, and `author` pointers directly from SQLite's page cache into the kernel TCP buffer **with zero user-space copies** before calling `sqlite3_reset`.
   - Only if a post contains characters needing JSON escaping (or on a partial write) does it escape/spill the remainder before `sqlite3_reset`.
2. **1-Copy `GET /feed` + Contiguous-ID Fast Range Scan + Zero `respBody` Copy**:
   - Replaces 20 correlated like-count subqueries with a covering-index walk (`S_FEED_IDS`) followed (when contiguous) by one `likes` index range scan (`S_LIKE_RANGE`) and one `posts JOIN users` primary-key range scan (`S_FEED_RANGE`), with exact fallback to `S_FEED`.
   - Streams borrowed SQLite columns directly into `tx[128..]` in a single direct copy (zero `colBuf` on clean rows, zero `respBody` buffer), stamps the exact HTTP/1.1 header backwards ending at `tx[128]`, and transmits from `txBase + hdrStart`.
3. **100% Octet-Array Promotion (`memref<?xi8>`, `memref.dealloc = 0`)**:
   - Word-typed tables live in `ServerState` (`< 20` parameters per function, well within `OCT_MAX_PARAMS = 32`); every byte buffer stays strictly within `[0, 255]` and promotes to packed `memref<?xi8>` with zero temporary pack/unpack allocations (`memref.dealloc count: 0` in `server.mlir`).
4. **Zero-Buffer Idle Keep-Alive Connections & Batch Group Commit (Rules 5 & 6)**:
   - Idle sockets retain only flat fd-indexed integer metadata (`MAX_FD = 65536`) and allocate **0 bytes** of read/write buffer while idle; partial-read (`pendPtr`) and partial-write (`wbufPtr`, capped at `256 KiB` with `memmove` compaction) buffers are allocated on demand and freed immediately upon draining.
   - Single-process SQLite pragmas: `locking_mode=EXCLUSIVE`, `journal_mode=WAL`, `synchronous=NORMAL`, `temp_store=MEMORY`, `cache_size=-65536` (64 MiB), `mmap_size=0` (retains parsed B-tree headers in SQLite's page cache without WAL-index re-parsing), `wal_autocheckpoint=10000`.
   - Lazy per-`epoll_wait`-batch `BEGIN`/`COMMIT` group commit holds write and post-write responses in `wbuf` and flushes them **only after `COMMIT = SQLITE_DONE`** (rolling back and closing held connections if `COMMIT` fails).
   - `POST /posts` binds trimmed UTF-8 `body` with `SQLITE_STATIC` (zero copy into SQLite); `POST /posts/:id/like` runs a single `INSERT INTO likes ... SELECT ?1, id FROM posts WHERE id = ?2 ON CONFLICT DO NOTHING` and checks `sqlite3_changes64`.
   - Precomputed HMAC-SHA256 `ipad`/`opad` midstates from `JWT_SECRET`; every JWT signature and `exp` is verified fresh on every request (constant-time 32-byte compare; zero token/query/response caching).

## Build & Verification

```bash
# Build native ELF binary (pure Clef -> MLIR -> LLVM IR -> llvm-as -> ld.lld + static libsqlite3.a)
bash submissions/clef-ubuntu-braidpoint/build.sh

# Official 42-check suite against a fresh copy of seed/feed.db
bash test/run.sh submissions/clef-ubuntu-braidpoint
```

- **Binary**: `bin/server` (`1.4 MiB`, `DT_NEEDED`: `libm.so.6`, `libc.so.6` only — zero `libsqlite3.so`, zero `.NET`, zero `llc`, zero `-O` on Clef IR)
- **Official Suite (`test/run.sh`)**: **42 / 42 passed** (`0` failed)
- **Additional Regression & Stress Checks**: `1,200× >32 KiB` half-closed (`SHUT_WR`) pipelining, byte-fragmented POSTs, `Expect: 100-continue`, UTF-16 surrogate pairs & escaped body round-trips across both `GET /posts/:id` and `GET /feed`, lone-surrogate `400`, empty `:id` `404`, oversized headers `400`, and `10,000` simultaneous keep-alive sockets (`0` FD leaks).

> **Note on `install.sh` / CI**: `clef 0.5.0-selfhost` is currently a local pre-release native binary. `install.sh` installs Ubuntu 24.04 LLVM/MLIR/LLD/clang dependencies and supports optional `CLEF_TARBALL_URL` (+ `CLEF_TARBALL_SHA256`) provisioning.

## First-Pass Performance Baseline (1 Pinned Core, Zero `-O` on Clef IR)

Measured on a fresh copy of `seed/feed.db` (50k users, 500k posts, 2M likes, 249 MB) with the server **pinned to a single CPU core (`taskset -c 0`)** and load generators on separate cores (`taskset -c 2-15`) on AMD Ryzen AI Max+ 395:

| Benchmark (1 pinned core) | Throughput | Errors | p50 | p95 | p99 | Max |
|---|---:|---:|---:|---:|---:|---:|
| `ab -k -n 50000 -c 64 GET /health` | **481,329 req/s** | 0 | <1 ms | <1 ms | <1 ms | 1 ms |
| `ab -k -n 50000 -c 64 GET /posts/1` (zero-copy `writev`) | **305,554 req/s** | 0 | <1 ms | <1 ms | <1 ms | 1 ms |
| `ab -k -n 50000 -c 64 GET /feed` (1-copy + range scan) | **92,498 req/s** | 0 | <1 ms | 1 ms | 1 ms | 1 ms |
| Mixed `bench/load.js` mix (saturated, 64 conns, 15 s, **2.41M reqs**) | **160,327 req/s** | 0 (0.00%) | **0.394 ms** | **0.591 ms** | **0.747 ms** | 2.890 ms |
| Simulated `bench/load.js` VUs (10,000 concurrent keep-alive sockets, 20 s) | **709.7 req/s** (23,929 reqs) | 0 (0.00%) | 0.052 ms | 0.203 ms | 0.724 ms | 14.109 ms |

- **Cold startup to `/health` 200**: `5 ms`
- **RSS**: `6.9 MiB` idle → **`32.4 MiB` peak (`VmHWM`, `RssAnon: 29.1 MiB`)** across 2.58M requests, 22,193 durable post inserts, 167,782 likes, and 10,000 simultaneous keep-alive sockets (`10` open FDs after disconnect).
- **Apples-to-apples 1-core comparison**: On the exact same pinned core and 15 s mixed saturated workload, `c-epoll-patrickryankenneth` (#37 on the leaderboard — 8-ring `io_uring`, direct SQLite B-tree cursors, group commit, SSE2, `clang -O3 -march=x86-64-v3`) measured **`157,350 req/s`** (`avg 0.405 ms`, `p95 0.680 ms`, `p99 0.780 ms`). This pure-Clef server (**LLVM → LLD, zero `-O` on Clef IR, pure `epoll`, standard SQLite API**) beats it on throughput (**`160,327 req/s`**), avg (`0.397 ms`), p95 (`0.591 ms`), and p99 (`0.747 ms`).
