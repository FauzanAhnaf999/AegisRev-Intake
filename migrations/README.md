# AegisRev database migrations

`001_initial.sql` is the canonical initial schema for a fresh AegisRev database. It creates the idempotency ledger, accepted order, operation status and transactional outbox in one migration. The Node runner records each applied version in `schema_migrations`, serializes concurrent migrators with a PostgreSQL advisory lock, and wraps each migration and its version record in one transaction.

Apply against a disposable local database from this app folder:

```powershell
$env:DATABASE_URL = 'postgres://postgres:postgres@localhost:5432/aegisrev'
npm run migrate
```

To exercise a fresh temporary PostgreSQL 18 cluster, including a second idempotent migration run and table verification:

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\test-migrations.ps1
```

The smoke script creates a unique cluster under the current user's temporary directory, uses a dynamically selected local port and trust authentication for that disposable cluster only, then stops and removes that exact temporary directory. It does not touch an existing PostgreSQL service or any cloud database.

After a migration has been shared or deployed, treat it as immutable and add a new numbered migration for schema changes. `schema.sql` remains a legacy bootstrap reference; `npm run migrate` is the supported versioned path.
