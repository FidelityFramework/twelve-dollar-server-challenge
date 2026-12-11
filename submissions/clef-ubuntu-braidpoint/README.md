# Clef Native (`clef-ubuntu-braidpoint`)

Pure-Clef submission for the **$12 Server Challenge**, compiled directly from `.clef` source via **`clef 0.5.0-selfhost`** through **portable MLIR → LLVM IR → `llvm-as` → `ld.lld` (`--lto-O0`)** (zero `.NET`, zero `llc`, zero `opt`, zero `-O` on Clef IR, zero C glue) and statically linked against SHA-256-pinned **SQLite `3.54.1`**.

## Front-End Mode (Rule 9)

- **Direct (`0.0.0.0:80`)** — honors `HOST` and `PORT` environment variables verbatim (including `HOST=127.0.0.1 PORT=3000` under `test/run.sh`).

## Stack & Idiomatic Clef Architecture

- **Language / Compiler**: Clef (`clef 0.5.0-selfhost`, pure-Clef self-hosted toolchain, zero `-O` passes on Clef IR)
- **Data / JSON / SIMD Scanning**: Vendored **`Fidelity.Data`** (`deps/Fidelity.Data/{SpanScanner.clef, Json.clef}`) — Arena-backed `StructOfArrays` `JsonNodeSoA` parser with strict RFC 8259 UTF-16 surrogate-pair validation and PHG-inferred SIMD byte scanning (`fdFindByte1`, `fdSkipInlineWs`, `fdScanJsonPlainRun`)
- **Database Driver & Direct Read Engine**:
  - `bindings/Fidelity.SQLite` (`[<FidelityExtern>]` / `[<Abi>]` / `[<NullTerminated>]`) statically linked against SHA-256-pinned SQLite **`3.54.1`** (`build/sqlite/libsqlite3.a`, zero dynamic `libsqlite3.so` `DT_NEEDED`)
  - **Pure-Clef O(1) Direct-Indexed Page Cache (`src/PageCache.clef`, *vmcache* / *LeanStore* design)**: registers all 11 `sqlite3_pcache_methods2` callbacks via `sqlite3_config(SQLITE_CONFIG_PCACHE2, ...)` before `sqlite3_initialize()`, replacing SQLite's `pcache1Fetch` hash-table/LRU-relink path with a per-connection `MAP_ANONYMOUS | MAP_NORESERVE` direct page-pointer array + 7-instruction zero-call `xFetch` hit / 3-instruction `xUnpin` trampoline and second-chance clock eviction (100% Rule 5 compliant, fail-closed on install/self-test failure)
  - Direct SQLite B-tree page-cache reader (`src/BTree.clef`) for `GET /posts/:id` and `GET /feed`, plus direct B-tree existence probe + subquery-free `INSERT INTO likes VALUES (?1, ?2)` (`src/Database.clef`)
  - Background WAL checkpointer (`src/Checkpointer.clef`) with atomic `CK_EXITED` shutdown handshake
- **HTTP Transport (`src/IoUring.clef`, `src/Main.clef`, `src/Http.clef`)**:
  - Single-threaded Linux **`io_uring`** reactor (6 rings × 65k = **393,216 direct descriptor slots**, `IORING_OP_ACCEPT` multishot, provided buffer ring `PBUF_COUNT = 1024`, 16 × 512 KiB zero-allocation `TX` arena slabs)
  - **Adaptive `min_complete` + `EXT_ARG` single-syscall `submitAndWait`** (waits for `clamp(liveConns, 1, 256)` completions or `1 ms`, avoiding idle stalls at `c=1..64` while maximizing SQLite group-commit batching at `c=256+`)
  - **Single-pass SIMD HTTP/1.1 framing** (`fdFindByte1` `\n` scan + first-byte header dispatch + inline route classification + `memcpyRaw` HTTP 200/201 header stamping + single-pass `Fidelity.Data.Json` JWT payload traversal)
  - **Contiguous pipelined TX coalescing**: drains multiple pipelined HTTP/1.1 requests on a connection into adjacent bytes in the active `txArena` slab and emits one coalesced `IORING_OP_SEND` per batch while preserving strict FIFO ordering across queued writes
  - Strict HTTP/1.1 & HTTP/1.0 request-line version validation, `Expect: 100-continue`, direct B-tree existence probe + subquery-free `INSERT INTO likes`, and per-item isolated write-batch error handling
- **Memory Layout & Static Proof Guarantees (`src/Domain.clef`, `src/Crypto.clef`)**:
  - **Arena + CacheLine-aligned `StructOfArrays` (`View<int>`)** with statically verified `View.disjoint` invariants (`PipePoolSoA`, `HeldSendSoA`, `WriteQueueSoA`, `JsonNodeSoA`)
  - **`[<BitPacked>]` register-packed structs** (`RespSpan`, `TrimmedSlice`, `ReadTxResult`, `UringUserData`, `ConnMetaPacked`, `ConnSendPacked`, `ConnPendPacked`, `ConnPipePacked`, `EnobufsEntry`) — zero boxing, single-word loads/stores
  - **Zero-cost rodata literals & 8× unrolled SHA-256** (`sha256K`, `sha256Iv`, static `b64UrlLut`, `for ... in lo .. hi do` loops)
  - **Zero hot-path heap allocations** (`0` `memref.dealloc` on request paths; only 1 at `@clef_main` teardown)
  - **Formal verification (`clef compile --check-only --analysis --no-cache`)**:
    - **`423/423` contracts proved (`417 T2, 4 T3, 2 T4`)**, `0` violated, `0` refuted
    - **Tier-4 constant-time proof** (`prove equal32IsConstantTime`: `Trace.ensureSameBranches |> Trace.ensureSameMemoryAddresses`) on HMAC-SHA256 signature verification (`src/Crypto.clef`)
    - **`710/1131` obligations discharged**, **`13` PHG-inferred SIMD4 loops**

## Build & Verification

```bash
# Check all contracts & proofs (0 errors, 423/423 proved)
clef compile submissions/clef-ubuntu-braidpoint/ChallengeServer.fidproj --check-only --analysis --no-cache

# Build native ELF binary (pure Clef -> MLIR -> LLVM IR -> llvm-as -> ld.lld --lto-O0 + static libsqlite3.a)
bash submissions/clef-ubuntu-braidpoint/build.sh

# Official 42-check suite against a fresh copy of seed/feed.db
bash test/run.sh submissions/clef-ubuntu-braidpoint
```

- **Binary**: `bin/server` (`1.6 MiB`, statically linked SQLite `3.54.1`)
- **Official Suite (`test/test.sh`)**: **42 / 42 passed** (`0` failed)
- **Additional Regression Checks**: invalid HTTP version (`400`), `HTTP/1.0` close semantics, lone UTF-16 surrogate rejection (`400`), valid UTF-16 surrogate pair emoji round-trip (`201`), 16-deep pipelined `GET /posts/1` coalescing, pipelined `POST` + `GET` strict FIFO ordering, and `Expect: 100-continue`

## Verified 1-Core Head-to-Head vs. Leaderboard `#1` (`rust-iouring-kensac`, `-O3 native`)

Measured apples-to-apples on WSL2 Linux 6.18 against fresh copies of `seed/feed.db` (238 MiB, 50k users, 500k posts, 2M likes, `JWT_SECRET=twelve-dollar-challenge`), server pinned to core 0 (`taskset -c 0`), C keep-alive/pipelined load generators on cores 2–15 (`taskset -c 2-15`), `0` errors across all runs. Clef IR is linked at `--lto-O0` (zero `-O` optimization passes on Clef IR); `#1` Rust is built with Rust `1.94.0` `--release` + `-C target-cpu=native`:

| Metric (1 pinned core) | `#1` Rust (`rust-iouring-kensac`, `-O3`) | Clef (`--lto-O0` + `vmcache-pcache2`) | Delta |
|---|---:|---:|---|
| Binary size | `1.87 MiB` (`1,961,952 B`) | **`1.51 MiB` (`1,587,240 B`)** | **-19.1%** |
| Peak RSS (`VmHWM`, `c=512 mix` avg / suite peak) | `67.2 MiB` / `70.4 MiB` | **`44.8 MiB` / `45.8 MiB`** | **-33.3% / -34.9%** |
| `mix` (`c=64`, 2-round A-B-B-A avg) | `20,095 req/s` (max `23.0ms`) | **`30,447 req/s`** (max **`6.5ms`**) | **+51.5%**, **3.5× lower max** |
| `mix` (`c=256`, 3-round A-B-B-A-A-B avg) | `31,481 req/s` (`27.87 µs`, `u=1.78 µs`, max `81.3ms`) | **`30,553 req/s`** (`28.86 µs`, `u=2.29 µs`, max **`19.4ms`**) | **-2.9% req/s (+0.99 µs/req)**, **4.2× lower max** |
| `mix` (`c=512`, 3-round A-B-B-A-A-B avg) | `30,135 req/s` (`28.53 µs`, `u=1.70 µs`, max `177.0ms`) | **`29,504 req/s`** (`29.36 µs`, `u=2.16 µs`, max **`38.9ms`**) | **-2.1% req/s (+0.83 µs/req)**, **4.6× lower max** |
| Pipelined `GET /health` (`c=32, d=16`, 2-round avg) | `241,977 req/s` (`1.75 µs/req`) | **`504,309 req/s`** (`1.76 µs/req`) | **2.08×** |
| Pipelined `GET /posts/1` (`c=32, d=16`, 2-round avg) | `229,261 req/s` (`1.96 µs/req`) | **`413,435 req/s`** (`2.17 µs/req`) | **1.80×** |
| Pipelined `GET /feed` (`c=32, d=16`, 2-round avg) | `154,604 req/s` (`3.92 µs/req`) | **`185,737 req/s`** (peak **`195.6k`**) | **1.20× (+20.1%)** |
