import crypto from 'node:crypto';
import fs from 'node:fs';
import { Router, type Request } from 'express';
import rateLimit from 'express-rate-limit';
import { config } from '../config';
import {
  ensureLatestMotherIpaReady,
  getMotherReleaseStatus,
  syncLatestReleaseFromGitHub,
} from '../services/releaseSync';

export const releaseRouter = Router();

/**
 * 限制手动同步检查频率（单 IP 每分钟最多 4 次）
 */
const releaseSyncLimiter = rateLimit({
  windowMs: 60 * 1000,
  max: 4,
  standardHeaders: true,
  legacyHeaders: false,
  message: {
    success: false,
    error: '版本同步请求过于频繁，请稍后再试。',
  },
});

const MIN_PUBLIC_CHECK_COOLDOWN_MS = 15_000;
let lastPublicManualCheckAt = 0;

/**
 * 校验请求是否携带合法的管理密钥 X-App-Secret
 */
function hasValidAppSecret(req: Request): boolean {
  if (!config.appSecret) {
    return false;
  }
  const provided = (req.header('x-app-secret') || '').trim();
  const expectedBuf = Buffer.from(config.appSecret, 'utf8');
  const providedBuf = Buffer.from(provided, 'utf8');
  return expectedBuf.length === providedBuf.length && crypto.timingSafeEqual(expectedBuf, providedBuf);
}

/**
 * 校验 GitHub Release Webhook 的 HMAC-SHA256 签名（若已配置 GITHUB_WEBHOOK_SECRET）
 */
function verifyGitHubWebhookSignature(req: Request): boolean {
  if (!config.githubWebhookSecret) {
    return false;
  }
  const sigHeader = (req.header('x-hub-signature-256') || '').trim();
  const rawBody = (req as { rawBody?: Buffer }).rawBody;
  if (!sigHeader.startsWith('sha256=') || !rawBody) {
    return false;
  }

  const expectedHex = crypto
    .createHmac('sha256', config.githubWebhookSecret)
    .update(rawBody)
    .digest('hex');
  const expectedSig = `sha256=${expectedHex}`;

  const expectedBuf = Buffer.from(expectedSig, 'utf8');
  const providedBuf = Buffer.from(sigHeader, 'utf8');
  return expectedBuf.length === providedBuf.length && crypto.timingSafeEqual(expectedBuf, providedBuf);
}

/**
 * GET /api/release
 * 获取当前服务器上最新未签名母包的版本与自动同步状态
 */
releaseRouter.get('/release', (_req, res) => {
  res.set('Cache-Control', 'no-store');
  res.json({
    success: true,
    release: getMotherReleaseStatus(),
  });
});

/**
 * GET /api/release/latest.ipa
 * 直接从本服务器下载最新版本的未签名母包（始终只保留并提供唯一最新版，支持 HTTP Range 断点续传）
 */
releaseRouter.get('/release/latest.ipa', async (_req, res) => {
  const { ipaPath, version } = await ensureLatestMotherIpaReady();
  if (!fs.existsSync(ipaPath)) {
    res.status(503).json({
      success: false,
      error: '服务器尚未就绪未签名母包，请确认 GitHub Releases 已发布 .ipa 附件后再试。',
    });
    return;
  }

  const safeVersion = version.replace(/[^A-Za-z0-9._-]/g, '') || 'latest';
  const downloadFileName = `SwiftSigner-v${safeVersion}-unsigned.ipa`;

  res.sendFile(
    ipaPath,
    {
      acceptRanges: true,
      cacheControl: false,
      headers: {
        'Content-Type': 'application/octet-stream',
        'Content-Disposition': `attachment; filename="${downloadFileName}"`,
        'Cache-Control': 'no-store, no-cache, must-revalidate',
      },
    },
    (err) => {
      if (err && !res.headersSent) {
        res.status(404).end();
      }
    }
  );
});

/**
 * POST /api/release/sync
 * 立即向 GitHub Releases 检查并替换最新母包（支持前端手动刷新与 GitHub Webhook 实时推送）
 */
releaseRouter.post('/release/sync', releaseSyncLimiter, async (req, res) => {
  if (!config.githubAutoSync) {
    res.status(400).json({
      success: false,
      error: '服务端已禁用 GitHub Release 自动同步 (GITHUB_AUTO_SYNC=false)。',
      release: getMotherReleaseStatus(),
    });
    return;
  }

  const ghEvent = (req.header('x-github-event') || '').trim().toLowerCase();
  if (ghEvent) {
    if (config.githubWebhookSecret && !verifyGitHubWebhookSignature(req)) {
      res.status(401).json({
        success: false,
        error: 'GitHub Webhook 签名校验失败。',
      });
      return;
    }

    if (ghEvent === 'ping') {
      res.json({ success: true, message: 'pong', release: getMotherReleaseStatus() });
      return;
    }

    const action = typeof req.body?.action === 'string' ? req.body.action : '';
    if (ghEvent !== 'release' || (action && !['published', 'released', 'edited'].includes(action))) {
      res.json({ success: true, skipped: true, release: getMotherReleaseStatus() });
      return;
    }

    const result = await syncLatestReleaseFromGitHub({ forceCheck: true });
    res.json({
      success: true,
      updated: result.updated,
      previousVersion: result.previousVersion,
      release: result.status,
    });
    return;
  }

  const isPrivileged = hasValidAppSecret(req);
  const now = Date.now();
  const currentStatus = getMotherReleaseStatus();

  // 无特权密钥的公开刷新采用 15 秒最小冷却保护，避免消耗 GitHub API 配额
  if (!isPrivileged && currentStatus.ready && now - lastPublicManualCheckAt < MIN_PUBLIC_CHECK_COOLDOWN_MS) {
    res.json({
      success: true,
      updated: false,
      cached: true,
      release: currentStatus,
    });
    return;
  }

  lastPublicManualCheckAt = now;
  const result = await syncLatestReleaseFromGitHub({ forceCheck: isPrivileged || !currentStatus.ready });
  res.json({
    success: true,
    updated: result.updated,
    previousVersion: result.previousVersion,
    release: result.status,
  });
});
