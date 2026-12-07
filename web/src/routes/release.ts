import crypto from 'node:crypto';
import { Router, type Request } from 'express';
import rateLimit from 'express-rate-limit';
import { config } from '../config';
import {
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

  const now = Date.now();
  const currentStatus = getMotherReleaseStatus();

  // 公开手动刷新采用 15 秒最小冷却保护，避免消耗 GitHub API 配额
  if (currentStatus.ready && now - lastPublicManualCheckAt < MIN_PUBLIC_CHECK_COOLDOWN_MS) {
    res.json({
      success: true,
      updated: false,
      cached: true,
      release: currentStatus,
    });
    return;
  }

  lastPublicManualCheckAt = now;
  const result = await syncLatestReleaseFromGitHub({ forceCheck: !currentStatus.ready });
  res.json({
    success: true,
    updated: result.updated,
    previousVersion: result.previousVersion,
    release: result.status,
  });
});
