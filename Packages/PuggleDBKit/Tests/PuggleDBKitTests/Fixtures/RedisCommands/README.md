# Redis command replies

Replies real servers gave, byte for byte, which the command catalog tests read. Each was captured from a fresh
Docker container of the official image named, with nothing loaded beyond what the image ships.

| File | Server | Command | Protocol |
|---|---|---|---|
| `redis-8-command-docs.resp3` | Redis 8.12.0 (`redis:8`, with search, JSON, time series, probabilistic types and vector sets) | `COMMAND DOCS` | RESP3 (after `HELLO 3`) |
| `redis-8-command.resp` | Redis 8.12.0 | `COMMAND` | RESP2 |
| `redis-7.2-command-docs.resp` | Redis 7.2.17 (`redis:7.2-alpine`) | `COMMAND DOCS` | RESP2 |
| `redis-7.2-command.resp` | Redis 7.2.17 | `COMMAND` | RESP2 |
| `redis-6.2-command.resp` | Redis 6.2.24 (`redis:6.2-alpine`) | `COMMAND` | RESP2 |
| `redis-5-command.resp` | Redis 5.0.14 (`redis:5-alpine`) | `COMMAND` | RESP2 |

Redis 6.2 and 5 have no `COMMAND DOCS`; PuggleDB uses its own grammar for them.
