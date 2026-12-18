// Builds build/<platform>/ with everything the server needs: app/, runtime/, config/ and service/.
// Every download is checked against the SHA-256 pinned in versions.json.
// Usage: node scripts/build.mjs [--platform win32-x64|linux-x64|linux-arm64] [--app <folder>]
//   --app: uses a local copy of KodeWeb Explorer instead of the release (development)
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const versions = JSON.parse(fs.readFileSync(path.join(root, 'versions.json'), 'utf8'));

function arg(name) {
  const i = process.argv.indexOf(`--${name}`);
  return i === -1 ? null : process.argv[i + 1];
}

const platform = arg('platform') ?? `${process.platform}-${process.arch}`;
const isWindows = platform === 'win32-x64';
const franken = versions.frankenphp[platform];
if (!franken) throw new Error(`Plataforma não suportada: ${platform}`);

const out = path.join(root, 'build', platform);
const cache = path.join(root, 'build', 'cache');

const sha256 = (file) => createHash('sha256').update(fs.readFileSync(file)).digest('hex');

async function download({ url, sha256: expected }) {
  const file = path.join(cache, `${expected.slice(0, 12)}-${path.basename(new URL(url).pathname)}`);
  if (fs.existsSync(file) && sha256(file) === expected) return file;
  console.log(`Baixando ${url}`);
  const res = await fetch(url, { headers: { 'User-Agent': 'kodeweb-explorer-server-build' } });
  if (!res.ok) throw new Error(`Falha ao baixar ${url}: HTTP ${res.status}`);
  fs.mkdirSync(cache, { recursive: true });
  fs.writeFileSync(file, Buffer.from(await res.arrayBuffer()));
  const actual = sha256(file);
  if (actual !== expected) {
    fs.rmSync(file);
    throw new Error(`Hash diferente do esperado em ${url}\n  esperado: ${expected}\n  recebido: ${actual}`);
  }
  return file;
}

function unzip(zip, dest) {
  fs.mkdirSync(dest, { recursive: true });
  if (process.platform === 'win32') {
    // System tar (bsdtar) reads zip files; the one from Git Bash doesn't
    execFileSync(path.join(process.env.SystemRoot, 'System32', 'tar.exe'), ['-xf', zip, '-C', dest], { stdio: 'inherit' });
  } else {
    execFileSync('unzip', ['-q', '-o', zip, '-d', dest], { stdio: 'inherit' });
  }
}

// Local data and repository files never go into the package
const APP_SKIP = new Set(['.git', '.github', '.gitignore', '.dockerignore', '.env', '.key', 'data', 'Dockerfile', 'docker-compose.yml']);

async function buildApp() {
  const dest = path.join(out, 'app');
  const local = arg('app');
  if (local) {
    const src = path.resolve(local);
    fs.cpSync(src, dest, { recursive: true, filter: (f) => !APP_SKIP.has(path.relative(src, f)) });
  } else {
    unzip(await download(versions.explorer), dest);
    for (const name of APP_SKIP) fs.rmSync(path.join(dest, name), { recursive: true, force: true });
  }
  if (!fs.existsSync(path.join(dest, 'request_lib.php'))) {
    throw new Error('O servidor precisa do KodeWeb Explorer v2.10.0-ex ou mais novo.');
  }
}

async function buildRuntime() {
  const dest = path.join(out, 'runtime');
  const file = await download(franken);
  if (!isWindows) {
    fs.mkdirSync(dest, { recursive: true });
    fs.copyFileSync(file, path.join(dest, 'frankenphp'));
    fs.chmodSync(path.join(dest, 'frankenphp'), 0o755);
    return;
  }
  unzip(file, dest);
  // Development files and other PHP front ends that the server doesn't use
  for (const name of ['dev', 'deplister.exe', 'php-cgi.exe', 'php-win.exe', 'phpdbg.exe', 'php8phpdbg.dll', 'php8apache2_4.dll', 'php8embed.lib']) {
    fs.rmSync(path.join(dest, name), { recursive: true, force: true });
  }
}

fs.rmSync(out, { recursive: true, force: true });
fs.mkdirSync(out, { recursive: true });
await buildApp();
await buildRuntime();
fs.cpSync(path.join(root, 'config'), path.join(out, 'config'), { recursive: true });
if (isWindows) {
  fs.mkdirSync(path.join(out, 'service'), { recursive: true });
  fs.copyFileSync(await download(versions.winsw), path.join(out, 'service', 'KodeWebExplorer.exe'));
  fs.copyFileSync(path.join(root, 'windows', 'server.ps1'), path.join(out, 'server.ps1'));
  fs.copyFileSync(path.join(root, 'windows', 'update.ps1'), path.join(out, 'update.ps1'));
} else {
  for (const name of ['server.sh', 'update.sh']) {
    fs.copyFileSync(path.join(root, 'linux', name), path.join(out, name));
    fs.chmodSync(path.join(out, name), 0o755);
  }
}
// Version of the package, read by update.ps1 / update.sh to compare with the latest release
fs.writeFileSync(path.join(out, 'VERSION'), JSON.parse(fs.readFileSync(path.join(root, 'package.json'), 'utf8')).version + '\n');
console.log(`Pronto: ${out}`);
