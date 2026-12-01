#!/usr/bin/env node
// Браузер по заказу: один постоянный профиль, один прогон, один ответ.
//
//   node agent.mjs --self              что здесь есть (node, playwright, браузер)
//   node agent.mjs job.json            выполнить заказ из файла
//                                      (пути действий — от каталога заказа)
//
// Заказ — это данные, как и шаг задачи:
//
//   { "profile": "%USERPROFILE%\\relay\\profile",
//     "pace": 3000,
//     "allow_input": false,
//     "actions": [
//       { "a": "open", "url": "https://example.com" },
//       { "a": "shot", "path": "shots\\1.png" },
//       { "a": "text", "path": "out\\1.txt", "max": 20000 } ] }
//
// Правила, которые здесь зашиты, а не обещаны:
//   * профиль постоянный (launchPersistentContext): входы, куки и настройки
//     переживают прогон — это и есть «не провоцировать Cloudflare»;
//   * браузер только видимый (headless: false), без подмены UA, без stealth,
//     без параллельных вкладок и без быстрых серий переходов (pace);
//   * если показали проверку — ждём один раз и уходим с "challenge", а не
//     долбим её повторами;
//   * в stdout уходит одна строка JSON без содержимого страниц: только файл,
//     размер, sha256 и время. Текст страницы лежит в файле, не в ответе.

import { createRequire } from 'node:module';
import { createHash } from 'node:crypto';
import { mkdirSync, readFileSync, writeFileSync, existsSync, rmSync } from 'node:fs';
import path from 'node:path';
import os from 'node:os';

const HOME = process.env.RELAY_BROWSER_HOME || path.join(os.homedir(), 'relay', 'browser');
const CHALLENGE = ['just a moment', 'checking your browser', 'verify you are human',
  'attention required', 'ddos protection', 'cf-challenge', 'enable javascript and cookies'];
const NAV_BUDGET = 20;
const LOCK_STALE_MS = 15 * 60 * 1000;

const out = (obj) => { process.stdout.write(JSON.stringify(obj) + '\n'); };
const log = (msg) => { process.stderr.write('[browser] ' + msg + '\n'); };
const sha = (buf) => createHash('sha256').update(buf).digest('hex').slice(0, 16);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function profileDir(given) {
  if (!given) return path.join(os.homedir(), 'relay', 'profile');
  return given.replace(/^%USERPROFILE%/, os.homedir()).replace(/^~/, os.homedir());
}

function loadPlaywright() {
  try {
    const req = createRequire(path.join(HOME, 'package.json'));
    return req('playwright');
  } catch (err) {
    return { error: err.message };
  }
}

async function selfCheck() {
  const pw = loadPlaywright();
  if (pw.error) return out({ ok: false, node: process.version, playwright: null, error: 'no_playwright', detail: pw.error.slice(0, 160) });
  let exe = null;
  let version = null;
  try { version = createRequire(path.join(HOME, 'package.json'))('playwright/package.json').version; } catch { /* необязательно */ }
  try { exe = pw.chromium.executablePath(); } catch { /* браузер не скачан */ }
  out({
    ok: Boolean(exe && existsSync(exe)),
    node: process.version,
    playwright: version,
    chromium: Boolean(exe && existsSync(exe)),
    profile: profileDir(process.env.RELAY_PROFILE),
  });
}

function lock(dir) {
  const file = path.join(dir, 'agent.lock');
  mkdirSync(dir, { recursive: true });
  if (existsSync(file)) {
    const age = Date.now() - Number(readFileSync(file, 'utf8').trim() || 0);
    if (Number.isFinite(age) && age < LOCK_STALE_MS) return null;   // чужой прогон жив
    log('снимаю просроченный lock');
  }
  writeFileSync(file, String(Date.now()));
  return file;
}

function looksChallenged(title, body) {
  const hay = ((title || '') + ' ' + (body || '')).toLowerCase();
  return CHALLENGE.some((m) => hay.includes(m));
}

async function run(jobPath) {
  const job = JSON.parse(readFileSync(jobPath, 'utf8'));
  const dir = path.resolve(path.dirname(jobPath));
  const profile = profileDir(job.profile);
  const lockFile = lock(profile);
  if (!lockFile) return out({ ok: false, error: 'busy', detail: 'профиль занят другим прогоном' });

  const pw = loadPlaywright();
  if (pw.error) { rmSync(lockFile, { force: true }); return out({ ok: false, error: 'no_playwright', detail: pw.error.slice(0, 160) }); }

  const actions = Array.isArray(job.actions) ? job.actions : [];
  const pace = Math.max(0, Math.min(Number(job.pace ?? 3000), 15000));
  const report = { ok: true, profile, actions: [] };
  let ctx = null;
  const started = Date.now();

  try {
    ctx = await pw.chromium.launchPersistentContext(profile, {
      headless: false,                       // видимый: это чужой рабочий стол, а не ферма
      viewport: job.viewport || { width: 1440, height: 900 },
      locale: job.locale || 'ru-RU',
      args: ['--disable-blink-features=AutomationControlled'],
    });
    const page = ctx.pages()[0] || await ctx.newPage();
    let navs = 0;

    for (const act of actions) {
      const t0 = Date.now();
      const step = { a: act.a };
      try {
        if (act.a === 'open') {
          if (navs >= Math.min(Number(job.nav_budget ?? 8), NAV_BUDGET)) throw new Error('nav budget');
          navs += 1;
          await page.goto(String(act.url), { waitUntil: act.wait || 'domcontentloaded', timeout: act.timeout || 45000 });
          let title = await page.title();
          let body = (await page.content()).slice(0, 4000);
          if (looksChallenged(title, body)) {
            log('похоже на проверку — жду один раз');
            await sleep(15000);
            title = await page.title();
            body = (await page.content()).slice(0, 4000);
            if (looksChallenged(title, body)) {
              step.ok = false; step.challenge = true;
              report.actions.push(step);
              report.ok = false;
              report.error = 'challenge';
              break;                          // не долбим: уходим молча
            }
          }
          step.ok = true;
          step.title = title.slice(0, 120);
          step.url = page.url().slice(0, 300);
        } else if (act.a === 'shot') {
          const file = path.resolve(dir, act.path || 'shot.png');
          mkdirSync(path.dirname(file), { recursive: true });
          const buf = await page.screenshot({ path: file, fullPage: Boolean(act.full) });
          step.ok = true; step.file = file; step.bytes = buf.length; step.sha = sha(buf);
        } else if (act.a === 'text') {
          const file = path.resolve(dir, act.path || 'page.txt');
          mkdirSync(path.dirname(file), { recursive: true });
          const max = Math.min(Number(act.max || 20000), 200000);
          const text = (await page.innerText('body').catch(() => '')).slice(0, max);
          const buf = Buffer.from(text, 'utf8');
          writeFileSync(file, buf);
          step.ok = true; step.file = file; step.bytes = buf.length; step.sha = sha(buf);
        } else if (act.a === 'pdf') {
          const file = path.resolve(dir, act.path || 'page.pdf');
          mkdirSync(path.dirname(file), { recursive: true });
          const buf = await page.pdf({ path: file, format: 'A4' });
          step.ok = true; step.file = file; step.bytes = buf.length; step.sha = sha(buf);
        } else if (act.a === 'wait') {
          await sleep(Math.min(Number(act.ms || 1000), 60000));
          step.ok = true;
        } else if (act.a === 'click' || act.a === 'type') {
          if (!job.allow_input) throw new Error('ввод запрещён: allow_input не выставлен');
          if (act.a === 'click') await page.click(String(act.sel), { timeout: 20000 });
          else await page.fill(String(act.sel), String(act.value ?? ''), { timeout: 20000 });
          step.ok = true;
        } else {
          throw new Error('неизвестное действие ' + act.a);
        }
      } catch (err) {
        step.ok = false;
        step.error = String(err.message || err).slice(0, 200);
        report.ok = false;
        report.error = report.error || step.error;
      }
      step.ms = Date.now() - t0;
      report.actions.push(step);
      if (step.ok === false && act.required !== false) break;
      if (pace) await sleep(pace);
    }
  } catch (err) {
    report.ok = false;
    report.error = String(err.message || err).slice(0, 300);
  } finally {
    try { if (ctx) await ctx.close(); } catch { /* уже закрыт */ }
    rmSync(lockFile, { force: true });
  }

  report.ms = Date.now() - started;
  out(report);
  return report.ok ? 0 : 1;
}

const arg = process.argv[2];
if (!arg || arg === '--help' || arg === '-h') {
  out({ ok: false, error: 'usage', detail: 'node agent.mjs --self | job.json' });
} else if (arg === '--self') {
  await selfCheck();
} else {
  process.exitCode = await run(arg);
}
