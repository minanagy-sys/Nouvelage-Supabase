/**
 * Create the configured database (if missing) and apply the base schema,
 * admin schema and seed. Idempotent: everything is IF NOT EXISTS /
 * INSERT IGNORE, so re-running is safe.
 *
 * The schema files deliberately name no database — this script selects the
 * configured DB_NAME before applying anything, so pointing a deployment at
 * a staging database actually lands there.
 */
import fs from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import mysql from 'mysql2/promise';
import { config } from '../src/config.js';

const dbDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../db');

async function main() {
  const connection = await mysql.createConnection({
    host: config.db.host,
    port: config.db.port,
    user: config.db.user,
    password: config.db.password,
    multipleStatements: true,
  });

  try {
    // A managed MySQL — RDS, DigitalOcean, or a container whose MYSQL_DATABASE
    // already made it — grants the app user rights on ONE database and refuses
    // CREATE DATABASE even with IF NOT EXISTS. That refusal is only fatal if
    // the database is then missing, so judge by whether USE succeeds.
    try {
      await connection.query(
        `CREATE DATABASE IF NOT EXISTS \`${config.db.database}\`
         DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci`,
      );
    } catch (error) {
      const denied = ['ER_DBACCESS_DENIED_ERROR', 'ER_SPECIFIC_ACCESS_DENIED_ERROR', 'ER_ACCESS_DENIED_ERROR'];
      if (!denied.includes(error.code)) throw error;
      console.log(
        `[setup-db] not allowed to create databases — expecting '${config.db.database}' to exist already`,
      );
    }

    await connection.query(`USE \`${config.db.database}\``);

    for (const file of ['schema.sql', 'admin-schema.sql', 'seed.sql']) {
      const sql = await fs.readFile(path.join(dbDir, file), 'utf8');
      await connection.query(sql);
      console.log(`[setup-db] applied ${file}`);
    }

    console.log(`[setup-db] done — database '${config.db.database}' is ready`);
  } finally {
    await connection.end();
  }
}

main().catch((error) => {
  console.error(`[setup-db] failed: ${error.sqlMessage ?? error.message}`);
  process.exit(1);
});
