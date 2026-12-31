# Our installation

`compose.live.yml` builds the app from this repository and runs it with PostgreSQL, Valkey, the job worker and a mail catcher.

1. Make a `.env` with `SECRET_KEY_BASE` (`openssl rand -hex 64`), `ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY`,
   `ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY` and `ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT` (`openssl rand -hex 32` each).
2. `docker compose -f compose.live.yml up -d --build`
3. `docker compose -f compose.live.yml exec -e LALABASE_ADMIN_EMAIL=... -e LALABASE_ADMIN_PASSWORD=... web bin/rails lalabase:setup`
4. The app is on http://localhost:21000, its mail on http://localhost:21003.

## The sandbox

`outside/server.py` answers as the language model (chat and embeddings, always the same answer to the same question) and as the push
relay. A key that contains "wrong" is refused.
