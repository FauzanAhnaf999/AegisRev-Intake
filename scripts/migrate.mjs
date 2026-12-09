import { readdir, readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import path from "node:path";
import pg from "pg";

const { Client } = pg;
const databaseUrl = process.env.DATABASE_URL;
if (!databaseUrl) {
  console.error("DATABASE_URL is required");
  process.exit(1);
}

const root = path.dirname(fileURLToPath(import.meta.url));
const migrationsDir = path.join(root, "..", "migrations");
const migrations = (await readdir(migrationsDir))
  .filter((name) => /^\d{3}_[a-z0-9_]+\.sql$/.test(name))
  .sort();
const client = new Client({ connectionString: databaseUrl });

try {
  await client.connect();
  await client.query("SELECT pg_advisory_lock(74201931)");
  await client.query(`CREATE TABLE IF NOT EXISTS schema_migrations (
    version text PRIMARY KEY,
    applied_at timestamptz NOT NULL DEFAULT now()
  )`);
  const applied = new Set((await client.query("SELECT version FROM schema_migrations")).rows.map((r) => r.version));

  for (const filename of migrations) {
    const version = filename.slice(0, 3);
    if (applied.has(version)) continue;
    const sql = await readFile(path.join(migrationsDir, filename), "utf8");
    await client.query("BEGIN");
    try {
      await client.query(sql);
      await client.query("INSERT INTO schema_migrations(version) VALUES ($1)", [version]);
      await client.query("COMMIT");
      console.log(`applied ${filename}`);
    } catch (error) {
      await client.query("ROLLBACK");
      throw error;
    }
  }
  console.log(`schema current (${migrations.length} migration${migrations.length === 1 ? "" : "s"})`);
} catch (error) {
  console.error("migration failed:", error instanceof Error ? error.message : "unknown error");
  process.exitCode = 1;
} finally {
  try { await client.query("SELECT pg_advisory_unlock(74201931)"); } catch {}
  await client.end().catch(() => {});
}
