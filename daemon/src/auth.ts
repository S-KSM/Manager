/**
 * Who may call the daemon. The loopback bind keeps other computers out; the
 * Host/Origin checks stop a web page in this Mac's browser from reaching it
 * (DNS rebinding, cross-site WebSockets); the token stops other accounts on the
 * same Mac.
 */
import { randomBytes, timingSafeEqual } from 'node:crypto';
import { chmodSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import type { IncomingHttpHeaders } from 'node:http';
import { join } from 'node:path';

export const BIND_ADDRESS = '127.0.0.1';

const TOKEN_PATTERN = /^[0-9a-f]{64}$/;
const LOCAL_HOST = /^(127\.0\.0\.1|localhost|\[::1\])(:\d{1,5})?$/i;
const LOCAL_ORIGIN = /^https?:\/\/(127\.0\.0\.1|localhost|\[::1\])(:\d{1,5})?$/i;

/** The hook scripts and the macOS app read this same path. */
export function tokenPath(home: string): string {
  return join(home, 'token');
}

export function readToken(home: string): string | null {
  try {
    const token = readFileSync(tokenPath(home), 'utf8').trim();
    return TOKEN_PATTERN.test(token) ? token : null;
  } catch {
    return null;
  }
}

/** Keeps an existing token so clients survive daemon restarts. */
export function loadOrCreateToken(home: string): string {
  mkdirSync(home, { recursive: true });
  const path = tokenPath(home);
  const existing = readToken(home);
  if (existing) {
    chmodSync(path, 0o600);
    return existing;
  }
  const token = randomBytes(32).toString('hex');
  // Written beside the target and renamed, so a reader never sees half a token.
  const pending = `${path}.${process.pid}.tmp`;
  writeFileSync(pending, `${token}\n`, { mode: 0o600, flag: 'wx' });
  renameSync(pending, path);
  return token;
}

export type Refusal = { status: 401 | 403; error: string };

/** Returns why a request must be refused, or null to let it through. */
export function refuseRequest(
  headers: IncomingHttpHeaders,
  token: string,
  opts: { tokenRequired: boolean },
): Refusal | null {
  if (!LOCAL_HOST.test(headers.host ?? '')) {
    return { status: 403, error: 'forbidden: Host is not local' };
  }
  if (headers.origin !== undefined && !LOCAL_ORIGIN.test(headers.origin)) {
    return { status: 403, error: 'forbidden: Origin is not local' };
  }
  if (!opts.tokenRequired) return null;
  const given = Buffer.from(headers.authorization ?? '');
  const expected = Buffer.from(`Bearer ${token}`);
  if (given.length !== expected.length || !timingSafeEqual(given, expected)) {
    return { status: 401, error: 'unauthorized: send the token from the Dispatch state folder' };
  }
  return null;
}
