#!/usr/bin/env node
/**
 * Versioned Whole-Folder 4-Cloud-Drive Uploader & Verifier for Agent MCP via Edge CDP (:9222).
 *
 * Rules:
 *   1. NEVER delete or overwrite previous releases in `Agent MCP/`.
 *   2. Stage the 18 formal release packages (excluding `SHA256SUMS.txt`) locally under a single
 *      version folder: `cloud_drive_upload/<tag>/release/<tag>/{windows,macos,linux,android}/<arch>/`.
 *   3. Upload the entire `<tag>/` folder directly into `Agent MCP/` in one shot
 *      (native drag-and-drop via CDP `Input.dispatchDragEvent` or native `<input webkitdirectory>`).
 *   4. Hard-refresh verify all 18 persisted files inside `Agent MCP/<tag>/`.
 *
 * Usage:
 *   node scripts/upload_cloud_drives.cjs --tag v3.5.11 --drives quark,baidu,uc,139
 *   node scripts/upload_cloud_drives.cjs --status --refresh --tag v3.5.11 --drives quark,baidu,uc,139
 */

const fs = require('fs');
const path = require('path');
const http = require('http');

const CDP_HOST = process.env.CDP_HOST || '127.0.0.1';
const CDP_PORT = Number(process.env.CDP_PORT || 9222);
const EXPECTED_OS_DIRS = ['windows', 'macos', 'linux', 'android'];

const DRIVES = [
  {
    key: 'quark',
    name: '夸克网盘 (Quark)',
    matchUrl: (u) => u.includes('pan.quark.cn'),
    targetUrl: 'https://pan.quark.cn/list#/list/all/c848ce6b47214b9aa0815dd76f557477-Agent%20MCP',
    folderFid: 'c848ce6b47214b9aa0815dd76f557477',
    hoverUploadMenu: true,
    dirSelector: 'input#ListHeader-list-doc[webkitdirectory], input[type="file"][webkitdirectory]',
  },
  {
    key: 'baidu',
    name: '百度网盘 (Baidu)',
    matchUrl: (u) => u.includes('pan.baidu.com'),
    targetUrl: 'https://pan.baidu.com/disk/main#/index?category=all&path=%2FAgent%20MCP',
    dirSelector: 'input[type="file"][name="html5uploader"][webkitdirectory], input[type="file"][webkitdirectory]',
  },
  {
    key: 'uc',
    name: 'UC网盘 (UC)',
    matchUrl: (u) => u.includes('drive.uc.cn'),
    targetUrl: 'https://drive.uc.cn/list#/list/all/14f5cdfeba414f45993cee00feb5ee7e-Agent%20MCP',
    folderFid: '14f5cdfeba414f45993cee00feb5ee7e',
    hoverUploadMenu: true,
    dirSelector: 'input#ListHeader-list-doc[webkitdirectory], input[type="file"][webkitdirectory]',
  },
  {
    key: '139',
    name: '中国移动云盘 (139)',
    matchUrl: (u) => u.includes('yun.139.com/w/'),
    targetUrl: 'https://yun.139.com/w/#/index',
    dirSelector: 'input#UploadFileBtn02[webkitdirectory], input[type="file"][webkitdirectory]',
  },
];

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function getJson(urlPath) {
  return new Promise((resolve, reject) => {
    const req = http.get({ host: CDP_HOST, port: CDP_PORT, path: urlPath, timeout: 8000 }, (res) => {
      let data = '';
      res.on('data', (chunk) => (data += chunk));
      res.on('end', () => {
        try {
          resolve(JSON.parse(data));
        } catch (err) {
          reject(new Error(`Invalid JSON from ${urlPath}: ${data.slice(0, 200)}`));
        }
      });
    });
    req.on('error', reject);
    req.on('timeout', () => req.destroy(new Error(`Timeout connecting to ${CDP_HOST}:${CDP_PORT}${urlPath}`)));
  });
}

class CdpClient {
  constructor(wsUrl) {
    this.wsUrl = wsUrl;
    this.ws = null;
    this.seq = 0;
    this.pending = new Map();
    this.listeners = new Map();
  }

  async connect() {
    const WS = globalThis.WebSocket;
    if (!WS) throw new Error('Node global WebSocket unavailable (requires Node 21+).');
    await new Promise((resolve, reject) => {
      const ws = new WS(this.wsUrl);
      this.ws = ws;
      const timer = setTimeout(() => reject(new Error(`WS connect timeout: ${this.wsUrl}`)), 8000);
      ws.addEventListener('open', () => {
        clearTimeout(timer);
        resolve();
      });
      ws.addEventListener('error', (ev) => {
        clearTimeout(timer);
        reject(new Error(`WS error on ${this.wsUrl}: ${ev.message || 'unknown'}`));
      });
      ws.addEventListener('message', (ev) => {
        const raw = typeof ev.data === 'string' ? ev.data : Buffer.from(ev.data).toString('utf8');
        let msg;
        try {
          msg = JSON.parse(raw);
        } catch {
          return;
        }
        if (msg.id && this.pending.has(msg.id)) {
          const { resolve: res, reject: rej, timer: t } = this.pending.get(msg.id);
          clearTimeout(t);
          this.pending.delete(msg.id);
          if (msg.error) rej(new Error(`CDP error (${msg.error.code}): ${msg.error.message}`));
          else res(msg.result);
        } else if (msg.method && this.listeners.has(msg.method)) {
          for (const cb of this.listeners.get(msg.method)) cb(msg.params || {});
        }
      });
    });
  }

  on(method, cb) {
    if (!this.listeners.has(method)) this.listeners.set(method, []);
    this.listeners.get(method).push(cb);
  }

  send(method, params = {}, timeoutMs = 20000) {
    return new Promise((resolve, reject) => {
      const id = ++this.seq;
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`CDP timeout on ${method}`));
      }, timeoutMs);
      this.pending.set(id, { resolve, reject, timer });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
  }

  close() {
    if (this.ws) {
      try {
        this.ws.close();
      } catch {}
    }
  }
}

function ensureVersionFolder(stageDir, tag) {
  const versionDir = path.join(stageDir, 'release', tag);
  if (fs.existsSync(versionDir)) return versionDir;
  const structuredDir = path.join(stageDir, 'structured');
  if (!fs.existsSync(structuredDir)) {
    throw new Error(`Neither ${versionDir} nor ${structuredDir} exists.`);
  }
  fs.mkdirSync(path.dirname(versionDir), { recursive: true });
  fs.cpSync(structuredDir, versionDir, { recursive: true });
  return versionDir;
}

async function openNewDriveTab(targetUrl) {
  const ver = await getJson('/json/version');
  const browserCdp = new CdpClient(ver.webSocketDebuggerUrl);
  try {
    await browserCdp.connect();
    const { targetId } = await browserCdp.send('Target.createTarget', { url: targetUrl });
    await sleep(4500);
    const refreshed = await getJson('/json');
    return refreshed.find((t) => t.targetId === targetId || t.id === targetId) || null;
  } finally {
    browserCdp.close();
  }
}

async function get139Breadcrumb(cdp) {
  const res = await cdp.send('Runtime.evaluate', {
    returnByValue: true,
    expression: `(() => {
      const root = document.querySelector('.document_title');
      if (!root) return [];
      return Array.from(root.querySelectorAll('.document_title_item_text, .document_title_item_text_all'))
        .filter(el => el.getBoundingClientRect().width > 0)
        .map(el => (el.getAttribute('title') || el.textContent || '').trim())
        .filter(Boolean)
        .filter((v, i, a) => i === 0 || v !== a[i - 1]);
    })()`,
  });
  return (res.result && res.result.value) || [];
}

async function click139Folder(cdp, folderName) {
  for (let attempt = 0; attempt < 8; attempt++) {
    const crumbs = await get139Breadcrumb(cdp);
    if (crumbs[crumbs.length - 1] === folderName) return true;
    const hit = await cdp.send('Runtime.evaluate', {
      returnByValue: true,
      expression: `(() => {
        const el = Array.from(document.querySelectorAll('span, a, div, p')).find(e => {
          if (e.closest('.document_title') || e.children.length !== 0) return false;
          if ((e.textContent || '').trim() !== ${JSON.stringify(folderName)}) return false;
          const r = e.getBoundingClientRect();
          return r.width > 0 && r.height > 0 && r.left > 180 && r.left < 750 && r.top > 155;
        });
        if (!el) return false;
        el.dispatchEvent(new MouseEvent('dblclick', { bubbles: true, cancelable: true }));
        return true;
      })()`,
    });
    if (!hit.result || !hit.result.value) {
      await sleep(500);
      continue;
    }
    for (let w = 0; w < 6; w++) {
      await sleep(500);
      const after = await get139Breadcrumb(cdp);
      if (after[after.length - 1] === folderName) {
        await sleep(500);
        return true;
      }
    }
  }
  return false;
}

async function enter139AgentMcpFolder(cdp) {
  const crumbs = await get139Breadcrumb(cdp);
  if (crumbs.length === 2 && crumbs[0] === '全部' && crumbs[1] === 'Agent MCP') return true;
  if (crumbs.includes('Agent MCP')) {
    await cdp.send('Runtime.evaluate', {
      expression: `(() => {
        const el = Array.from(document.querySelectorAll('.document_title .document_title_item_text, .document_title .document_title_item_text_all'))
          .find(e => e.getBoundingClientRect().width > 0 && (e.getAttribute('title') || e.textContent || '').trim() === 'Agent MCP');
        if (el) el.click();
      })()`,
    });
    await sleep(1200);
    const after = await get139Breadcrumb(cdp);
    if (after.length === 2 && after[1] === 'Agent MCP') return true;
  }
  return await click139Folder(cdp, 'Agent MCP');
}

async function dragDropVersionFolder(cdp, versionDir) {
  await cdp.send('Page.bringToFront');
  const boxRes = await cdp.send('Runtime.evaluate', {
    returnByValue: true,
    expression: `({ x: Math.round(window.innerWidth * 0.55), y: Math.round(window.innerHeight * 0.55) })`,
  });
  const pt = (boxRes.result && boxRes.result.value) || { x: 640, y: 420 };
  const data = { items: [], files: [versionDir], dragOperationsMask: 1 };
  await cdp.send('Input.dispatchDragEvent', { type: 'dragEnter', x: pt.x, y: pt.y, data });
  await sleep(250);
  await cdp.send('Input.dispatchDragEvent', { type: 'dragOver', x: pt.x, y: pt.y, data });
  await sleep(250);
  await cdp.send('Input.dispatchDragEvent', { type: 'drop', x: pt.x, y: pt.y, data });
  await sleep(2000);
  return `dragDropFolder(${path.basename(versionDir)})`;
}

async function uploadWholeVersionFolder(cdp, drive, versionDir, methodPref = 'auto') {
  await cdp.send('DOM.enable');
  await cdp.send('Page.enable');
  await cdp.send('Runtime.enable');

  if (methodPref === 'drop') {
    return await dragDropVersionFolder(cdp, versionDir);
  }

  if (drive.hoverUploadMenu) {
    await cdp.send('Runtime.evaluate', {
      expression: `(() => {
        const btn = document.querySelector('.upload-btn') || Array.from(document.querySelectorAll('button')).find(b => (b.innerText || '').includes('上传'));
        if (btn) {
          btn.dispatchEvent(new MouseEvent('mouseover', { bubbles: true }));
          btn.dispatchEvent(new MouseEvent('mouseenter', { bubbles: true }));
          if (btn.parentElement) btn.parentElement.dispatchEvent(new MouseEvent('mouseover', { bubbles: true }));
        }
      })()`,
    });
    await sleep(600);
  }

  if (drive.dirSelector && methodPref !== 'drop') {
    const res = await cdp.send('Runtime.evaluate', {
      returnByValue: false,
      expression: `document.querySelector(${JSON.stringify(drive.dirSelector)})`,
    });
    if (res.result && res.result.objectId) {
      await cdp.send('DOM.setFileInputFiles', {
        objectId: res.result.objectId,
        files: [versionDir],
      });
      await sleep(2500);
      return `webkitdirectory(${drive.dirSelector}, ${path.basename(versionDir)}/)`;
    }
  }

  return await dragDropVersionFolder(cdp, versionDir);
}

async function fetchRecursiveTree(cdp, drive, tag = null) {
  if (drive.key === 'quark' || drive.key === 'uc') {
    const apiBase = drive.key === 'quark'
      ? 'https://drive-pc.quark.cn/1/clouddrive/file/sort?pr=ucpro&fr=pc'
      : 'https://pc-api.uc.cn/1/clouddrive/file/sort?pr=UCBrowser&fr=pc';
    const expr = `(async () => {
      async function walk(fid, prefix) {
        const r = await fetch('${apiBase}&pdir_fid=' + fid + '&_page=1&_size=100&_fetch_total=1', { credentials: 'include' });
        const j = await r.json();
        const list = (j.data && j.data.list) || [];
        const files = [];
        const topEntries = prefix === '' ? list.map(x => ({ name: x.file_name, dir: !!x.dir, fid: x.fid })) : [];
        for (const item of list) {
          const rel = prefix ? prefix + '/' + item.file_name : item.file_name;
          if (item.dir) {
            const sub = await walk(item.fid, rel);
            files.push(...sub.files);
          } else {
            files.push(rel);
          }
        }
        return { topEntries, files };
      }
      return await walk('${drive.folderFid}', '');
    })()`;
    const r = await cdp.send('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true }, 30000);
    return (r.result && r.result.value) || { topEntries: [], files: [] };
  }

  if (drive.key === 'baidu') {
    const expr = `(async () => {
      async function walk(dirPath, prefix) {
        const r = await fetch('/api/list?dir=' + encodeURIComponent(dirPath) + '&num=100&page=1&order=name&web=1', { credentials: 'include' });
        const j = await r.json();
        const list = j.list || [];
        const files = [];
        const topEntries = prefix === '' ? list.map(x => ({ name: x.server_filename, dir: x.isdir === 1, path: x.path })) : [];
        for (const item of list) {
          const rel = prefix ? prefix + '/' + item.server_filename : item.server_filename;
          if (item.isdir === 1) {
            const sub = await walk(item.path, rel);
            files.push(...sub.files);
          } else {
            files.push(rel);
          }
        }
        return { topEntries, files };
      }
      return await walk('/Agent MCP', '');
    })()`;
    const r = await cdp.send('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true }, 30000);
    return (r.result && r.result.value) || { topEntries: [], files: [] };
  }

  if (drive.key === '139') {
    await enter139AgentMcpFolder(cdp);
    const listEntries = async () => {
      const res = await cdp.send('Runtime.evaluate', {
        returnByValue: true,
        expression: `(() => {
          const osSet = new Set(['windows', 'macos', 'linux', 'android', 'x64', 'arm64', 'arm64-v8a', 'armeabi-v7a', 'x86_64', 'universal']);
          const versionRe = /^v\\d+\\.\\d+\\.\\d+(?:[-+][\\w.-]+)?$/;
          const dirs = new Set();
          const files = new Set();
          for (const e of document.querySelectorAll('span, a, div')) {
            if (e.closest('.document_title') || e.children.length !== 0) continue;
            const r = e.getBoundingClientRect();
            if (r.width <= 0 || r.height <= 0 || r.left <= 180 || r.left >= 750 || r.top <= 155) continue;
            const t = (e.textContent || '').trim();
            if (!t) continue;
            if (osSet.has(t) || versionRe.test(t)) dirs.add(t);
            else if (/^AgentMCP-[\\w.-]+$|^SHA256SUMS\\.txt$/.test(t)) files.add(t);
          }
          return { dirs: Array.from(dirs).sort(), files: Array.from(files).sort() };
        })()`,
      });
      return (res.result && res.result.value) || { dirs: [], files: [] };
    };
    const topTbl = await listEntries();
    const topEntries = [
      ...topTbl.dirs.map((d) => ({ name: d, dir: true })),
      ...topTbl.files.map((f) => ({ name: f, dir: false })),
    ];
    const allFiles = [...topTbl.files];
    if (tag && topTbl.dirs.includes(tag)) {
      if (await click139Folder(cdp, tag)) {
        const tagTbl = await listEntries();
        for (const osName of tagTbl.dirs.filter((d) => EXPECTED_OS_DIRS.includes(d))) {
          if (!(await click139Folder(cdp, osName))) continue;
          const osTbl = await listEntries();
          for (const archName of osTbl.dirs) {
            if (!(await click139Folder(cdp, archName))) continue;
            const archTbl = await listEntries();
            for (const lf of archTbl.files) allFiles.push(`${tag}/${osName}/${archName}/${lf}`);
            await cdp.send('Runtime.evaluate', {
              expression: `(() => {
                const el = Array.from(document.querySelectorAll('.document_title .document_title_item_text, .document_title .document_title_item_text_all'))
                  .find(e => e.getBoundingClientRect().width > 0 && (e.getAttribute('title') || e.textContent || '').trim() === ${JSON.stringify(osName)});
                if (el) el.click();
              })()`,
            });
            await sleep(900);
          }
          await cdp.send('Runtime.evaluate', {
            expression: `(() => {
              const el = Array.from(document.querySelectorAll('.document_title .document_title_item_text, .document_title .document_title_item_text_all'))
                .find(e => e.getBoundingClientRect().width > 0 && (e.getAttribute('title') || e.textContent || '').trim() === ${JSON.stringify(tag)});
              if (el) el.click();
            })()`,
          });
          await sleep(900);
        }
        await enter139AgentMcpFolder(cdp);
      }
    }
    return { topEntries, files: allFiles.sort() };
  }

  return { topEntries: [], files: [] };
}

function parseArgs(argv) {
  const opts = { status: false, refresh: false, method: 'auto', tag: null, drives: null };
  for (let i = 2; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--status') opts.status = true;
    else if (a === '--refresh') opts.refresh = true;
    else if (a === '--method' && argv[i + 1]) opts.method = argv[++i];
    else if (a === '--tag' && argv[i + 1]) opts.tag = argv[++i];
    else if (a === '--drives' && argv[i + 1]) opts.drives = argv[++i].split(',').map((s) => s.trim());
  }
  return opts;
}

async function main() {
  const opts = parseArgs(process.argv);
  if (!opts.tag) throw new Error('Missing required --tag <version> (e.g. --tag v3.5.11)');

  const repoRoot = path.resolve(__dirname, '..');
  const stageDir = path.join(repoRoot, 'cloud_drive_upload', opts.tag);
  const versionDir = opts.status ? null : ensureVersionFolder(stageDir, opts.tag);
  if (versionDir) {
    console.log(`[Stage] Whole version folder ready: ${versionDir}`);
  }

  const targets = await getJson('/json');
  const pages = targets.filter((t) => t.type === 'page' && t.webSocketDebuggerUrl);
  const activeDrives = opts.drives ? DRIVES.filter((d) => opts.drives.includes(d.key)) : DRIVES;

  for (const drive of activeDrives) {
    let page = pages.find((p) => drive.matchUrl(p.url || ''));
    if (!page && drive.targetUrl) {
      console.log(`\n[${drive.key}] Opening tab -> ${drive.targetUrl}`);
      page = await openNewDriveTab(drive.targetUrl);
    }
    if (!page) {
      console.log(`\n[${drive.key}] ${drive.name}: TAB NOT FOUND`);
      continue;
    }

    const cdp = new CdpClient(page.webSocketDebuggerUrl);
    try {
      await cdp.connect();
      await cdp.send('Page.bringToFront');
      await sleep(400);
      await cdp.send('Page.enable');
      await cdp.send('Runtime.enable');

      if (opts.refresh) {
        await cdp.send('Page.reload', { ignoreCache: true });
        await sleep(4000);
      }

      if (drive.key === '139') {
        await enter139AgentMcpFolder(cdp);
      } else {
        const curHref = await cdp.send('Runtime.evaluate', { returnByValue: true, expression: 'location.href' });
        const u = (curHref.result && curHref.result.value) || '';
        if (!decodeURIComponent(u).includes('Agent MCP') && drive.targetUrl) {
          await cdp.send('Page.navigate', { url: drive.targetUrl });
          await sleep(3800);
        }
      }

      if (opts.status) {
        const tree = await fetchRecursiveTree(cdp, drive, opts.tag);
        const tagPrefix = `${opts.tag}/`;
        const tagFiles = tree.files.filter((f) => f.startsWith(tagPrefix));
        console.log(`\n[${drive.key}] ${drive.name}`);
        console.log(`  Top-level entries (${tree.topEntries.length}): ${tree.topEntries.map((e) => (e.dir ? e.name + '/' : e.name)).join(', ') || '(none)'}`);
        console.log(`  Files (total=${tree.files.length}, ${opts.tag}=${tagFiles.length}):`);
        for (const f of tagFiles) console.log(`    - ${f}`);
        continue;
      }

      const methodUsed = await uploadWholeVersionFolder(cdp, drive, versionDir, opts.method);
      console.log(`\n[${drive.key}] ${drive.name}: UPLOAD TRIGGERED via ${methodUsed}`);
    } finally {
      cdp.close();
    }
  }
}

main().catch((err) => {
  console.error('FATAL:', err.message || err);
  process.exit(1);
});
