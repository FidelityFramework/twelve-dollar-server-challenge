# Clef Native (`clef-ubuntu-braidpoint`)

Pure-Clef submission for the **$12 Server Challenge**, compiled directly from `.clef` source via **`clef 0.5.0-selfhost`** through **portable MLIR → LLVM IR → `llvm-as` → `ld.lld` (`--lto-O0`)** (zero `.NET`, zero `llc`, zero `opt`, zero `-O` on Clef IR, zero C glue) and statically linked against SHA-256-pinned **SQLite `3.54.1`**.

## Front-End Mode (Rule 9)

- **Direct (`0.0.0.0:80`)** — honors `HOST` and `PORT` environment variables verbatim (including `HOST=127.0.0.1 PORT=3000` under `test/run.sh`).

## Stack & Idiomatic Clef Architecture

- **Language / Compiler**: Clef (`clef 0.5.0-selfhost`, pure-Clef self-hosted toolchain, zero `-O` passes on Clef IR)
- **Data / JSON / SIMD Scanning**: Vendored **`Fidelity.Data`** (`deps/Fidelity.Data/{SpanScanner.clef, Json.clef}`) — Arena-backed `StructOfArrays` `JsonNodeSoA` parser with strict RFC 8259 UTF-16 surrogate-pair validation and PHG-inferred SIMD byte scanning (`fdFindByte1`, `fdSkipInlineWs`, `fdScanJsonPlainRun`)
- **Database Driver & Direct Read Engine**:
  - `bindings/Fidelity.SQLite` (`[<FidelityExtern>]` / `[<Abi>]` / `[<NullTerminated>]`) statically linked against SHA-256-pinned SQLite **`3.54.1`** (`build/sqlite/libsqlite3.a`, zero dynamic `libsqlite3.so` `DT_NEEDED`)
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
    - **`707/1128` obligations discharged**, **`13` PHG-inferred SIMD4 loops**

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

| Metric (1 pinned core) | `#1` Rust (`rust-iouring-kensac`, `-O3`) | Clef (`--lto-O0`) | Delta |
|---|---:|---:|---|
| Binary size | `1.9 MiB` | **`1.6 MiB`** | **-16%** |
| Peak RSS (`VmHWM`, `c=512 mix`) | `65.2 MiB` | **`36.2 MiB`** | **-44.5%** |
| `mix` (`c=64`, 10 s) | `17,681 req/s` (max `253ms`) | **`29,570 req/s`** (max `7.5ms`) | **+67.2%**, **34× lower max** |
| `mix` (`c=256`, 3-round A-B-B-A avg) | `30,364 req/s` (`28.25 µs`, `u=2.28 µs`, max `119ms`) | **`30,134 req/s`** (`28.83 µs`, **`u=2.26 µs`**, max `19.2ms`) | **-0.8% req/s (beats Rust on user CPU)**, **6.2× lower max** |
| `mix` (`c=512`, 3-round A-B-B-A avg) | `29,927 req/s` (`28.39 µs`, `u=1.90 µs`, max `223ms`) | **`29,588 req/s`** (`28.71 µs`, `u=2.20 µs`, max `38.9ms`) | **-1.1% req/s (+0.32 µs/req)**, **5.7× lower max** |
| Pipelined `GET /health` (`c=32, d=16`) | `232,440 req/s` (`1.85 µs/req`) | **`504,173 req/s`** (`1.73 µs/req`) | **2.17×** |
| Pipelined `GET /posts/1` (`c=32, d=16`) | `216,000 req/s` (`2.14 µs/req`) | **`414,683 req/s`** (`2.11 µs/req`) | **1.92×** |
| Pipelined `GET /feed` (`c=32, d=16`) | `134,904 req/s` (`4.65 µs/req`) | **`150,809 req/s`** (`5.96 µs/req`) | **1.12×** |
