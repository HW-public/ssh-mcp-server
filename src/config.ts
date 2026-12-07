import { existsSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { config as loadEnv } from 'dotenv';
import type { SSHHostConfig } from './ssh/types.js';

export interface Config {
  /** Name used when a tool is called without an explicit `host`. */
  defaultHostName?: string;
  /** All statically configured hosts, in .env declaration order. */
  hosts: SSHHostConfig[];
}

// Load .env found next to (or above) this file, so the bundled single-file
// release works regardless of the current working directory. Real environment
// variables always win over .env (dotenv default: no override).
function loadDotEnvUpwards(): void {
  let dir = path.dirname(fileURLToPath(import.meta.url));
  for (;;) {
    const candidate = path.join(dir, '.env');
    if (existsSync(candidate)) {
      loadEnv({ path: candidate });
      return;
    }
    const parent = path.dirname(dir);
    if (parent === dir) break;
    dir = parent;
  }
  loadEnv();
}

loadDotEnvUpwards();

/**
 * Reads one host from an env prefix, e.g. "SSH_DEFAULT" or "SSH_HOST_1".
 * Returns undefined when <prefix>_HOST is not set.
 */
function readHost(prefix: string, fallbackName?: string): SSHHostConfig | undefined {
  const host = process.env[`${prefix}_HOST`];
  if (!host) return undefined;

  const name = process.env[`${prefix}_NAME`] || fallbackName;
  if (!name) {
    throw new Error(`${prefix}_NAME is required (or set SSH_DEFAULT_NAME as fallback)`);
  }

  const user = process.env[`${prefix}_USER`];
  if (!user) {
    throw new Error(`${prefix}_USER is required when ${prefix}_HOST is set`);
  }

  const rawPort = process.env[`${prefix}_PORT`] || '22';
  const port = Number(rawPort);
  if (!Number.isInteger(port) || port <= 0 || port > 65535) {
    throw new Error(`Invalid ${prefix}_PORT: ${rawPort}`);
  }

  const privateKeyPath = process.env[`${prefix}_PRIVATE_KEY_PATH`];
  if (privateKeyPath && !existsSync(privateKeyPath)) {
    throw new Error(`Private key not found: ${privateKeyPath}`);
  }

  return {
    name,
    host,
    port,
    user,
    password: process.env[`${prefix}_PASSWORD`] || undefined,
    privateKeyPath: privateKeyPath || undefined,
    passphrase: process.env[`${prefix}_PASSPHRASE`] || undefined,
  };
}

export function loadConfig(): Config {
  const hosts: SSHHostConfig[] = [];

  // 1) Numbered hosts: SSH_HOST_1_*, SSH_HOST_2_*, ... (any contiguous count).
  for (let i = 1; ; i++) {
    const parsed = readHost(`SSH_HOST_${i}`);
    if (!parsed) break;
    hosts.push(parsed);
  }

  // 2) Legacy single default host: SSH_DEFAULT_*.
  const defaultHost = readHost('SSH_DEFAULT', process.env.SSH_DEFAULT_NAME || 'default');
  if (defaultHost) {
    hosts.push(defaultHost);
  }

  // Reject duplicate names early — a silent overwrite in the registry would
  // make one machine unreachable with no explanation.
  const seen = new Set<string>();
  for (const h of hosts) {
    if (seen.has(h.name)) {
      throw new Error(`Duplicate host name '${h.name}' in configuration`);
    }
    seen.add(h.name);
  }

  // Default target for calls without an explicit `host`: the legacy default
  // host if configured, otherwise the first numbered host.
  const defaultHostName =
    defaultHost?.name ?? hosts[0]?.name;

  return { defaultHostName, hosts };
}
