#!/usr/bin/env node
/* QuotaIsland v1.5 — 本机会话凭据只读导入器
 *
 * 用途：从 WorkBuddy / WorkBuddy AI 桌面客户端持久化的登录会话中，
 *       解密出当前账户的 access token 与 uid，交给看板直连服务端计费接口。
 * 约束：
 *   - 必须由定制 Electron 以 ELECTRON_RUN_AS_NODE=1 运行（无窗口、无 Dock 图标）。
 *   - 构建密钥只从 process._linkedBinding('electron_browser_workbuddy_storage')
 *     的 loggerGet() 读取，不硬编码、不写文件。
 *   - 解密后的 token 只出现在 stdout 的 JSON 里，由调用方在内存中接收；
 *     不写磁盘、不进 stderr、不进日志、不作为命令行参数。
 *   - 全程只读，不修改客户端任何登录态，不调用任何写接口。
 *
 * 输出（stdout，单行 JSON）：
 *   {"ok":true,"keyId":"...","items":{"intl":{"token":"...","uid":"...",
 *    "expiresAt":1823062346469,"modified":1794045779764},"cn":{...}}}
 *   或 {"ok":false,"error":"..."}
 */
'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');

const HOME = os.homedir();
const AUTH_DIR = path.join(HOME, 'Library', 'Application Support',
                           'CodeBuddyExtension', 'Data', 'Public', 'auth');
const JOBS = [
  { key: 'intl', file: 'workbuddy-desktop-ai.info' },
  { key: 'cn',   file: 'workbuddy-desktop.info' },
];

function fail(msg) {
  process.stdout.write(JSON.stringify({ ok: false, error: String(msg).slice(0, 260) }) + '\n');
  process.exit(1);
}

let binding;
try {
  binding = process._linkedBinding('electron_browser_workbuddy_storage');
  if (!binding || typeof binding.loggerGet !== 'function') throw new Error('binding 缺少 loggerGet');
} catch (e) {
  fail('无法读取客户端构建密钥（需要用定制 Electron 以 ELECTRON_RUN_AS_NODE=1 启动）：' + e.message);
}

let d;
try {
  d = require(path.join(__dirname, 'lib', 'wb-at-rest.cjs'));
  d.s();
} catch (e) {
  fail('加载解密运行时失败：' + e.message);
}

const caps = d.T(binding.loggerGet());
if (!caps || caps.symmetric.status !== 'available') {
  fail('构建密钥不可用：' + (caps && caps.symmetric.category || 'unknown'));
}

let crypto;
try {
  crypto = new d.v(caps.symmetric.value);
} catch (e) {
  fail('初始化字段解码器失败：' + e.message);
}

function openField(wrapper) {
  if (!wrapper || wrapper.$wbEncrypted !== 1 || typeof wrapper.envelope !== 'string') {
    throw new Error('会话字段格式不符');
  }
  const buf = Buffer.from(wrapper.envelope, 'base64');
  if (buf.toString('base64') !== wrapper.envelope) throw new Error('信封不是规范 base64');
  return crypto.open(d.E(buf), { framing: 'field' }).toString('utf8');
}

const items = {};
const errors = [];
for (const job of JOBS) {
  try {
    const file = path.join(AUTH_DIR, job.file);
    const stat = fs.statSync(file);
    const root = JSON.parse(fs.readFileSync(file, 'utf8'));
    const token = openField(root.auth && root.auth.accessToken);
    const uid = root.account && root.account.uid;
    if (!token || token.length < 32 || !uid || uid.length < 8) {
      throw new Error('解出的凭据不完整');
    }
    items[job.key] = {
      token,
      uid,
      expiresAt: root.auth.expiresAt || 0,
      modified: Math.round(stat.mtimeMs),
    };
  } catch (e) {
    errors.push(job.key + ': ' + e.message);
  }
}

if (!Object.keys(items).length) fail('两端会话均无法解密：' + errors.join(' | '));

const result = { ok: true, keyId: caps.symmetric.value.keyId, items };
if (errors.length) result.partial = errors;
process.stdout.write(JSON.stringify(result) + '\n');
