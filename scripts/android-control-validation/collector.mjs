#!/usr/bin/env node
/**
 * Flyn Android 有控输入测试页本地回环采集服务（仅监听 127.0.0.1，零外部依赖，不执行 adb）。
 *
 * 用法（仅在用户明确授权并手动配置单会话 `adb reverse tcp:<port> tcp:<port>` 后使用）：
 *   node scripts/android-control-validation/collector.mjs --port 18765
 */
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const htmlPath = path.join(__dirname, 'touch-grid.html');

function parsePort(argv) {
  const idx = argv.indexOf('--port');
  if (idx >= 0 && argv[idx + 1]) {
    const parsed = Number.parseInt(argv[idx + 1], 10);
    if (Number.isInteger(parsed) && parsed > 0 && parsed <= 65535) {
      return parsed;
    }
  }
  return 18765;
}

const port = parsePort(process.argv.slice(2));
const htmlContent = fs.readFileSync(htmlPath, 'utf8');

let events = [];
let lastHeartbeat = null;
let lastHeartbeatAt = 0;

function readJsonBody(req) {
  return new Promise((resolve, reject) => {
    let raw = '';
    req.setEncoding('utf8');
    req.on('data', (chunk) => {
      raw += chunk;
      if (raw.length > 256 * 1024) {
        reject(new Error('payload too large'));
        req.destroy();
      }
    });
    req.on('end', () => {
      try {
        resolve(raw ? JSON.parse(raw) : {});
      } catch (err) {
        reject(err);
      }
    });
    req.on('error', reject);
  });
}

function sendJson(res, statusCode, payload) {
  const body = JSON.stringify(payload);
  res.writeHead(statusCode, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store'
  });
  res.end(body);
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url || '/', `http://127.0.0.1:${port}`);

  if (req.method === 'GET' && (url.pathname === '/' || url.pathname === '/touch-grid.html')) {
    res.writeHead(200, {
      'Content-Type': 'text/html; charset=utf-8',
      'Cache-Control': 'no-store'
    });
    res.end(htmlContent);
    return;
  }

  if (req.method === 'POST' && url.pathname === '/api/heartbeat') {
    try {
      const body = await readJsonBody(req);
      lastHeartbeat = body;
      lastHeartbeatAt = Date.now();
      sendJson(res, 200, { ok: true });
    } catch {
      sendJson(res, 400, { ok: false, error: 'invalid json' });
    }
    return;
  }

  if (req.method === 'POST' && url.pathname === '/api/event') {
    try {
      const body = await readJsonBody(req);
      events.push({
        receivedAtMs: Date.now(),
        ...body
      });
      if (events.length > 5000) {
        events = events.slice(-5000);
      }
      sendJson(res, 200, { ok: true, count: events.length });
    } catch {
      sendJson(res, 400, { ok: false, error: 'invalid json' });
    }
    return;
  }

  if (req.method === 'GET' && url.pathname === '/api/status') {
    const ageMs = lastHeartbeatAt > 0 ? Date.now() - lastHeartbeatAt : null;
    const isFresh = ageMs !== null && ageMs <= 5000;
    const isVisible = Boolean(lastHeartbeat?.viewport?.visible);
    sendJson(res, 200, {
      ok: true,
      ready: isFresh && isVisible && lastHeartbeat?.pageTag === 'FLYN-ANDROID-CONTROL-TEST-V1',
      visible: isVisible,
      heartbeatAgeMs: ageMs,
      pageTag: lastHeartbeat?.pageTag ?? null,
      viewport: lastHeartbeat?.viewport ?? null,
      eventCount: events.length
    });
    return;
  }

  if (req.method === 'GET' && url.pathname === '/api/events') {
    const since = Number.parseInt(url.searchParams.get('since') || '0', 10) || 0;
    sendJson(res, 200, {
      ok: true,
      count: events.length,
      events: events.filter((e) => (e.seq || 0) > since)
    });
    return;
  }

  if (req.method === 'POST' && url.pathname === '/api/reset') {
    events = [];
    sendJson(res, 200, { ok: true, count: 0 });
    return;
  }

  sendJson(res, 404, { ok: false, error: 'not found' });
});

server.listen(port, '127.0.0.1', () => {
  console.log(`[FLYN_CONTROL_COLLECTOR] listening on http://127.0.0.1:${port}/`);
  console.log(`[FLYN_CONTROL_COLLECTOR] status endpoint: http://127.0.0.1:${port}/api/status`);
});
