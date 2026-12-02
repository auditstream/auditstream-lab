# v0.1.0 baseline

The starting point of the gauntlet's upgrade check ([`scripts/upgrade-check.sh`](../../scripts/upgrade-check.sh)): an Auditstream installation as the published v0.1.0 CLI set it up.

| File | What it is |
| --- | --- |
| `schema.sql` | The application tables, `public.invoice` and `public.line_item` (the lab's tables). Written by hand. |
| `migrations/20261202014450_auditstream.sql` | The migration that the v0.1.0 CLI generated for those tables. Do not edit. |
| `auditstream.toml` | The configuration file that the v0.1.0 CLI wrote next to it. Do not edit. |

The upgrade check copies `auditstream.toml` and `migrations/` to `.tmp/upgrade/`, so the migration that the candidate CLI writes there never touches these files.

## How they were generated

With the `x86_64-unknown-linux-gnu` binary of the GitHub Release [`auditstream-v0.1.0`](https://github.com/auditstream/auditstream/releases/tag/auditstream-v0.1.0) (`auditstream 0.1.0`, binary SHA-256 `f2c61f6de30098a82f1eb96d2aeeaad31d876b4dfcaa0a8411435dbb2ab03b39`), downloaded and checked against the release checksum by `scripts/common.sh`, against a database that had only `schema.sql` applied:

```sh
docker compose up -d --wait
CLI="$(AUDITSTREAM_VERSION=0.1.0 bash -c 'source scripts/common.sh && resolve_auditstream_bin')"
SERVER_URL="postgresql://postgres:postgres_dev_password@127.0.0.1:5432"
psql "$SERVER_URL/postgres" -c "CREATE DATABASE fixture_gen"
psql "$SERVER_URL/fixture_gen" -v ON_ERROR_STOP=1 -f fixtures/v0.1.0/schema.sql
cd fixtures/v0.1.0
"$CLI" --database-url "$SERVER_URL/fixture_gen" init --migrations sql --out migrations \
  --table public.invoice --table public.line_item --exclude public.invoice.password_hash
```

The SHA-256 of the migration is `03086d0ee59b2dfb8a960f9c92e9a1c11a04989cfdd843a90753998ea8fbf8ae`. The output does not depend on the database name or the PostgreSQL version: generating it again gives the same file under a new timestamp. It creates its monthly partitions when it is applied, so it does not go stale.

v0.1.0 had no `--app-role`: its migration grants nothing to application roles. The upgrade check grants `app_user` what a v0.1.0 installation needed by hand, and passes `--app-role app_user` to the candidate's `init`. Apart from the manifest's `app_roles` and those three grants, the migration is the same as the engine's own pin, `crates/auditstream-pg/tests/it/fixtures/v0.1.0/plain_sql.sql`.
