# Clef + Composer (`clef-ubuntu-braidpoint`)

Ubuntu submission for the **$12 Server Challenge** built with the **Clef** language, **Composer** (`opt` + `ld.lld` + `ArtifactProof` `elf-rocq`), and **`Fidelity.SQLite`** zero-copy BAREWire boundary contracts.

## Front-End Mode (Rule 9)
- **Direct (`0.0.0.0:80`)** — also honors `HOST=127.0.0.1` and `PORT=3000` when run by `test/run.sh` or behind Nginx.

## Stack & Versions
- **Language / Compiler**: Clef (`clef` / `Fidelity.PSG` Schema 61 / `Alex` / `Composer` `0.0.2`)
- **Database Driver / Binding**: `Fidelity.SQLite` (`0.1.0`) statically linked against SQLite `3.54.1` (`libsqlite3_challenge.a`)
- **HTTP Transport**: Direct non-blocking `epoll` HTTP/1.1 keep-alive server with demand-allocated buffers (zero per-connection heap buffers while idle) and LRU idle-connection retirement before `LimitNOFILE=65535`.

## Zero-Copy Memory-Safety Proofs & Optimizations
- **`ZeroCopyBufferExtent` (`copies = 0`)**: Lexical `Region.create` / `Region.alloc` / `ReadOnlyView.ofArray` buffers bound with `SQLITE_STATIC = 0` (`sqlite3_bind_blob`, `sqlite3_bind_text`) and verified live through `sqlite3_clear_bindings` / `sqlite3_finalize`.
- **`BorrowedResultViewScope`**: `sqlite3_column_blob` and `sqlite3_column_text` paired with `sqlite3_column_bytes` companion extent calls and consumed before `sqlite3_step` / `sqlite3_reset` / `sqlite3_finalize`.
- **`ResourceCleanup`**: `OwnedNullableReturn` acquisition/release protocol discharged as `unsat`.
- **`ArtifactProof` Receipt (`bin/artifact-receipt.json`)**: `Stage = "elf-rocq"`, cryptographically bound to `bin/server` (`ArtifactSha256`), with `271/271` source obligations discharged as `unsat` and `25/25` premise non-vacuity checks `sat`.
