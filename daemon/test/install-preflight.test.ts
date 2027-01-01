import { spawnSync } from 'node:child_process';
import { chmodSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { afterEach, beforeEach, describe, expect, it } from 'vitest';

// Intent: install.sh builds the Mac app, or its preflight stops with the exact
// fix; --skip-app keeps working with the command-line tools alone.
// The stand-ins answer as the real tools do on each kind of Mac.
const INSTALL = resolve(__dirname, '../../bin/install.sh');

const CLT_REFUSAL =
  "xcode-select: error: tool 'xcodebuild' requires Xcode, but active developer directory '/Library/Developer/CommandLineTools' is a command line tools instance";

let bin: string;

function standIn(name: string, body: string): void {
  writeFileSync(join(bin, name), `#!/bin/sh\n${body}\n`);
  chmodSync(join(bin, name), 0o755);
}

function mac(arch: 'arm64' | 'x86_64', appleSilicon: boolean): void {
  standIn('uname', `if [ "$1" = -m ]; then echo ${arch}; else echo Darwin; fi`);
  standIn('sysctl', appleSilicon ? 'echo 1' : 'exit 1');
}

function commandLineToolsOnly(): void {
  standIn('xcode-select', 'echo /Library/Developer/CommandLineTools');
  standIn('xcodebuild', `echo "${CLT_REFUSAL}" >&2; exit 1`);
}

function preflight(
  args: string[] = [],
  env: Record<string, string> = {},
): { status: number | null; output: string } {
  const run = spawnSync('/bin/sh', [INSTALL, '--check-only', ...args], {
    env: { HOME: bin, PATH: `${bin}:/usr/bin:/bin`, ...env },
    encoding: 'utf8',
  });
  return { status: run.status, output: run.stdout + run.stderr };
}

describe('install.sh preflight', () => {
  beforeEach(() => {
    bin = mkdtempSync(join(tmpdir(), 'dispatch-preflight-'));
    standIn('node', 'echo v22.24.0');
    standIn('npm', 'echo 10.9.4');
    standIn('jq', 'echo jq-1.7.1');
    standIn('launchctl', 'exit 0');
    standIn('curl', 'exit 0');
    mac('arm64', true);
    commandLineToolsOnly();
  });

  afterEach(() => {
    rmSync(bin, { recursive: true, force: true });
  });

  it('stops an app build that only has the command-line tools', () => {
    const { status, output } = preflight();
    expect(status).toBe(1);
    expect(output).toContain('needs full Xcode');
    expect(output).toMatch(/sudo xcode-select -s .*Contents\/Developer/);
  });

  it('says to clear DEVELOPER_DIR when that is what hides Xcode', () => {
    const { status, output } = preflight([], {
      DEVELOPER_DIR: '/Library/Developer/CommandLineTools',
    });
    expect(status).toBe(1);
    expect(output).toContain('unset DEVELOPER_DIR');
    expect(output).not.toContain('xcode-select -s');
  });

  it('passes --skip-app with the command-line tools alone', () => {
    expect(preflight(['--skip-app']).status).toBe(0);
  });

  it('passes an app build with full Xcode', () => {
    standIn('xcodebuild', '[ "$1" = -version ] && echo "Xcode 26.6"; exit 0');
    expect(preflight().status).toBe(0);
  });

  it('stops an app build whose Xcode license is not accepted', () => {
    standIn('xcodebuild', '[ "$1" = -version ] && { echo "Xcode 26.6"; exit 0; }; exit 69');
    const { status, output } = preflight();
    expect(status).toBe(1);
    expect(output).toContain('sudo xcodebuild -license accept');
  });

  it('stops an Intel Mac unless --skip-app is given', () => {
    mac('x86_64', false);
    const stopped = preflight();
    expect(stopped.status).toBe(1);
    expect(stopped.output).toContain('Apple Silicon only');
    expect(stopped.output).toContain('--skip-app');
    expect(preflight(['--skip-app']).status).toBe(0);
  });

  it('does not call a Rosetta shell on Apple Silicon an Intel Mac', () => {
    mac('x86_64', true);
    const { status, output } = preflight();
    expect(status).toBe(1);
    expect(output).toContain('arch -arm64 /bin/sh');
    expect(output).not.toContain('Intel');
  });
});
