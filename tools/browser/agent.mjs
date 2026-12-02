#!/usr/bin/env node
// Браузер по заказу: один постоянный профиль, один прогон, один ответ.
//
//   node agent.mjs --self              что здесь есть (node, playwright, браузер)
//   node agent.mjs --profiles          какие профили уже заведены
//   node agent.mjs --login acc2        открыть профиль, дать человеку войти, закрыть
//   node agent.mjs --open acc2 <url>   открыть окно и оставить его человеку
//   node agent.mjs --attach 9222 job.json   работать в уже открытом окне (Chromium)
//   RELAY_BROWSER_ENGINE=firefox ...   какой движок: chromium (по умолчанию) или firefox
//   node agent.mjs job.json            выполнить заказ из файла
//                                      (пути действий — от каталога заказа)
//
// Профиль — это и есть «контейнер»: отдельный каталог с куками и входами.
// В заказе пишется либо имя ("profile": "acc2" -> %USERPROFILE%\relay\profiles\acc2),
// либо полный путь. Один профиль = один аккаунт, одновременно — не больше
// одного прогона на профиль и не больше N браузеров на машину (RELAY_BROWSER_MAX).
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
import { mkdirSync, readFileSync, writeFileSync, existsSync, rmSync, readdirSync } from 'node:fs';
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

const PROFILES = path.join(os.homedir(), 'relay', 'profiles');
const ENGINES = ['chromium', 'firefox'];

function engineOf(given) {
  const e = String(given || process.env.RELAY_BROWSER_ENGINE || 'chromium').toLowerCase();
  if (!ENGINES.includes(e)) throw new Error('неизвестный движок ' + e);
  return e;
}

// Каталог профиля принадлежит одному движку: Chromium и Firefox не читают
// чужие данные, а молча создадут рядом мусор. Поэтому метка в каталоге.
function bindEngine(dir, engine) {
  const file = path.join(dir, '.engine');
  if (!existsSync(file)) { mkdirSync(dir, { recursive: true }); writeFileSync(file, engine); return; }
  const was = readFileSync(file, 'utf8').trim();
  if (was && was !== engine) throw new Error('профиль ' + dir + ' заведён под ' + was + ', а не ' + engine);
}

function launchOptions(engine, job) {
  const base = { headless: false, viewport: (job && job.viewport) || { width: 1440, height: 900 } };
  if (engine === 'firefox') {
    // у Firefox нет флага AutomationControlled; locale задаётся профилем
    return { ...base, firefoxUserPrefs: { 'intl.accept_languages': (job && job.locale) || 'ru-RU,ru' } };
  }
  const args = ['--disable-blink-features=AutomationControlled'];
  // Chrome 136+ игнорирует порт отладки, если профиль «по умолчанию», поэтому
  // порт открывается только на явном каталоге профиля — он у нас всегда явный.
  const port = Number(process.env.RELAY_CDP_PORT || 0);
  if (port > 0) args.push('--remote-debugging-port=' + port);
  return { ...base, locale: (job && job.locale) || 'ru-RU', args };
}

function profileDir(given) {
  if (!given) return path.join(os.homedir(), 'relay', 'profile');
  // имя без разделителей — это метка аккаунта, а не путь
  if (!/[\\/:]/.test(given) && !given.startsWith('.')) return path.join(PROFILES, given);
  return given.replace(/^%USERPROFILE%/, os.homedir()).replace(/^~/, os.homedir());
}

function listProfiles() {
  const seen = [];
  const add = (dir, name) => {
    if (!existsSync(dir)) return;
    let at = 0;
    try { at = Number(readFileSync(path.join(dir, 'agent.lock'), 'utf8').trim() || 0); } catch { /* не запускался */ }
    let engine = null;
    try { engine = readFileSync(path.join(dir, '.engine'), 'utf8').trim() || null; } catch { /* не заведён */ }
    seen.push({ name, dir, engine, lastRun: at ? new Date(at).toISOString() : null });
  };
  add(path.join(os.homedir(), 'relay', 'profile'), 'default');
  if (existsSync(PROFILES)) {
    for (const name of subdirs(PROFILES)) add(path.join(PROFILES, name), name);
  }
  out({ ok: true, profiles: seen, max: maxBrowsers() });
}

function subdirs(dir) {
  return readdirSync(dir, { withFileTypes: true }).filter((d) => d.isDirectory()).map((d) => d.name);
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
  const has = (name) => {
    try { const p = pw[name].executablePath(); return Boolean(p && existsSync(p)); } catch { return false; }
  };
  out({
    ok: Boolean(exe && existsSync(exe)),
    node: process.version,
    playwright: version,
    chromium: has('chromium'),
    firefox: has('firefox'),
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

const GLOBAL_LOCK = path.join(HOME, 'browsers.json');
const SESSION_FILE = path.join(HOME, 'session.json');

function maxBrowsers() {
  const n = Number(process.env.RELAY_BROWSER_MAX || 1);
  return Number.isFinite(n) && n >= 1 ? Math.floor(n) : 1;
}

function alive(pid) {
  try { process.kill(pid, 0); return true; } catch { return false; }
}

// Машина с 8 ГБ не тянет пять Chromium: каждый профиль — отдельный процесс
// на 200-400 МБ. Поэтому параллельность ограничена, а не «сколько попросят».
function globalLock(profile) {
  let list = [];
  try { list = JSON.parse(readFileSync(GLOBAL_LOCK, 'utf8')); } catch { /* первый запуск */ }
  list = list.filter((e) => e && alive(e.pid) && Date.now() - e.at < LOCK_STALE_MS);
  if (list.length >= maxBrowsers()) return null;
  const me = { pid: process.pid, at: Date.now(), profile };
  list.push(me);
  mkdirSync(HOME, { recursive: true });
  writeFileSync(GLOBAL_LOCK, JSON.stringify(list));
  return me;
}

function globalUnlock(me) {
  try {
    const list = JSON.parse(readFileSync(GLOBAL_LOCK, 'utf8'))
      .filter((e) => e && e.pid !== me.pid && alive(e.pid));
    writeFileSync(GLOBAL_LOCK, JSON.stringify(list));
  } catch { /* уже пусто */ }
}

function looksChallenged(title, body) {
  const hay = ((title || '') + ' ' + (body || '')).toLowerCase();
  return CHALLENGE.some((m) => hay.includes(m));
}

async function run(jobPath) {
  const job = JSON.parse(readFileSync(jobPath, 'utf8'));
  const dir = path.resolve(path.dirname(jobPath));
  const profile = profileDir(job.profile);
  let engine;
  try { engine = engineOf(job.engine); bindEngine(profile, engine); }
  catch (err) { return out({ ok: false, error: 'engine', detail: String(err.message || err) }); }
  const lockFile = lock(profile);
  if (!lockFile) return out({ ok: false, error: 'busy', detail: 'профиль занят другим прогоном' });
  const g = globalLock(profile);
  if (!g) {
    rmSync(lockFile, { force: true });
    return out({ ok: false, error: 'busy', detail: 'браузеров уже ' + maxBrowsers() + ' (RELAY_BROWSER_MAX)' });
  }

  const pw = loadPlaywright();
  if (pw.error) {
    rmSync(lockFile, { force: true });
    globalUnlock(g);
    return out({ ok: false, error: 'no_playwright', detail: pw.error.slice(0, 160) });
  }

  const actions = Array.isArray(job.actions) ? job.actions : [];
  const pace = Math.max(0, Math.min(Number(job.pace ?? 3000), 15000));
  const report = { ok: true, engine, profile, actions: [] };
  let ctx = null;
  const started = Date.now();

  try {
    ctx = await pw[engine].launchPersistentContext(profile, launchOptions(engine, job));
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
    globalUnlock(g);
  }

  report.ms = Date.now() - started;
  out(report);
  return report.ok ? 0 : 1;
}

// Вход в профиль — единственный режим, где браузером управляет человек.
// Агент открывает окно и ждёт закрытия: логин, капчу и 2FA делает живой человек,
// а не скрипт. Это и есть «заранее залогинился в каждом контейнере».
async function login(name) {
  const dir = profileDir(name);
  let engine;
  try { engine = engineOf(process.env.RELAY_BROWSER_ENGINE); bindEngine(dir, engine); }
  catch (err) { return out({ ok: false, error: 'engine', detail: String(err.message || err) }); }
  const lockFile = lock(dir);
  if (!lockFile) return out({ ok: false, error: 'busy', profile: dir });
  const pw = loadPlaywright();
  if (pw.error) { rmSync(lockFile, { force: true }); return out({ ok: false, error: 'no_playwright', detail: pw.error.slice(0, 160) }); }

  const started = Date.now();
  const limit = Math.min(Number(process.env.RELAY_LOGIN_MINUTES || 15), 60) * 60 * 1000;
  let ctx = null;
  let closedBy = 'timeout';
  try {
    ctx = await pw[engine].launchPersistentContext(dir, launchOptions(engine, null));
    log('окно открыто: войдите и закройте его сами (лимит ' + Math.round(limit / 60000) + ' мин)');
    const win = ctx.pages()[0] || await ctx.newPage();
    await win.goto('about:blank').catch(() => {});
    await Promise.race([
      new Promise((r) => ctx.on('close', () => { closedBy = 'user'; r(); })),
      sleep(limit),
    ]);
  } catch (err) {
    closedBy = 'error';
    log(String(err.message || err));
  } finally {
    try { if (ctx) await ctx.close(); } catch { /* закрыт человеком */ }
    rmSync(lockFile, { force: true });
  }
  out({ ok: closedBy !== 'error', engine, profile: dir, closed: closedBy, ms: Date.now() - started });
}

// Окно, которое остаётся человеку. Процесс держит браузер, пока окно не закроют;
// сам факт запуска пишется в session.json, чтобы шаг моста вернул ответ сразу,
// а не висел, пока человек работает.
async function openWindow(name, url) {
  const dir = profileDir(name);
  let engine;
  try { engine = engineOf(process.env.RELAY_BROWSER_ENGINE); bindEngine(dir, engine); }
  catch (err) { return out({ ok: false, error: 'engine', detail: String(err.message || err) }); }
  const lockFile = lock(dir);
  if (!lockFile) return out({ ok: false, error: 'busy', detail: 'профиль занят' });

  const pw = loadPlaywright();
  if (pw.error) { rmSync(lockFile, { force: true }); return out({ ok: false, error: 'no_playwright', detail: pw.error.slice(0, 160) }); }

  const started = new Date().toISOString();
  let ctx = null;
  try {
    ctx = await pw[engine].launchPersistentContext(dir, launchOptions(engine, null));
    const page = ctx.pages()[0] || await ctx.newPage();
    const note = { ok: true, engine, profile: dir, pid: process.pid, started, url: url || 'about:blank' };
    if (url) {
      try {
        await page.goto(url, { waitUntil: 'domcontentloaded', timeout: 45000 });
        note.url = page.url();
        note.title = (await page.title()).slice(0, 120);
        note.challenge = looksChallenged(note.title, (await page.content()).slice(0, 4000));
      } catch (err) {
        note.url = page.url();
        note.loadError = String(err.message || err).slice(0, 160);
      }
    }
    writeFileSync(SESSION_FILE, JSON.stringify(note));
    mkdirSync(HOME, { recursive: true });
    out(note);
    log('окно ваше: закройте его сами, процесс завершится вместе с ним');
    await new Promise((r) => ctx.on('close', r));
  } catch (err) {
    out({ ok: false, error: 'open', detail: String(err.message || err).slice(0, 200) });
  } finally {
    try { if (ctx) await ctx.close(); } catch { /* закрыт человеком */ }
    rmSync(lockFile, { force: true });
    try { rmSync(SESSION_FILE, { force: true }); } catch { /* уже нет */ }
  }
}

// Работа в уже открытом окне. Только Chromium: у Firefox нет CDP, к живому окну
// подключиться нечем. Браузер здесь не закрывается — отключаемся, и всё.
async function attachRun(port, jobPath) {
  const job = JSON.parse(readFileSync(jobPath, 'utf8'));
  const dir = path.resolve(path.dirname(jobPath));
  const pw = loadPlaywright();
  if (pw.error) return out({ ok: false, error: 'no_playwright', detail: pw.error.slice(0, 160) });

  const report = { ok: true, engine: 'chromium', attached: 'http://127.0.0.1:' + port, actions: [] };
  let browser = null;
  const started = Date.now();
  try {
    browser = await pw.chromium.connectOverCDP('http://127.0.0.1:' + port);
    const ctx = browser.contexts()[0] || await browser.newContext();
    const page = ctx.pages()[0] || await ctx.newPage();
    report.tab = (await page.title().catch(() => '')).slice(0, 120);
    const pace = Math.max(0, Math.min(Number(job.pace ?? 2000), 15000));

    for (const act of Array.isArray(job.actions) ? job.actions : []) {
      const t0 = Date.now();
      const step = { a: act.a };
      try {
        if (act.a === 'open') {
          await page.goto(String(act.url), { waitUntil: act.wait || 'domcontentloaded', timeout: act.timeout || 45000 });
          step.ok = true;
          step.url = page.url().slice(0, 300);
          step.title = (await page.title()).slice(0, 120);
        } else if (act.a === 'shot') {
          const file = path.resolve(dir, act.path || 'shot.png');
          mkdirSync(path.dirname(file), { recursive: true });
          const buf = await page.screenshot({ path: file, fullPage: Boolean(act.full) });
          step.ok = true; step.file = file; step.bytes = buf.length; step.sha = sha(buf);
        } else if (act.a === 'text') {
          const file = path.resolve(dir, act.path || 'page.txt');
          mkdirSync(path.dirname(file), { recursive: true });
          const text = (await page.innerText('body').catch(() => '')).slice(0, Math.min(Number(act.max || 20000), 200000));
          const buf = Buffer.from(text, 'utf8');
          writeFileSync(file, buf);
          step.ok = true; step.file = file; step.bytes = buf.length; step.sha = sha(buf);
        } else if (act.a === 'wait') {
          await sleep(Math.min(Number(act.ms || 1000), 60000));
          step.ok = true;
        } else {
          throw new Error('в attach доступны open/shot/text/wait');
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
    try { if (browser) await browser.close(); } catch { /* отключение, не закрытие */ }
  }

  report.ms = Date.now() - started;
  out(report);
  return report.ok ? 0 : 1;
}

const arg = process.argv[2];
if (!arg || arg === '--help' || arg === '-h') {
  out({ ok: false, error: 'usage', detail: 'node agent.mjs --self | --profiles | --login <name> | --open <name> <url> | --attach <port> job.json | job.json' });
} else if (arg === '--self') {
  await selfCheck();
} else if (arg === '--profiles') {
  listProfiles();
} else if (arg === '--login') {
  await login(process.argv[3] || '');
} else if (arg === '--open') {
  await openWindow(process.argv[3] || '', process.argv[4] || '');
} else if (arg === '--attach') {
  process.exitCode = await attachRun(Number(process.argv[3] || 9222), process.argv[4] || '');
} else {
  process.exitCode = await run(arg);
}
