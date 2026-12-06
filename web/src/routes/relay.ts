import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';
import { Router, type Request, type Response, type NextFunction } from 'express';
import rateLimit from 'express-rate-limit';
import multer from 'multer';
import { config, resolvePublicBaseUrl } from '../config';
import { generateDownloadToken, getArtifactInstallStatus, registerArtifact } from '../services/cleanup';
import { buildItmsServicesUrl } from '../services/manifest';

export const relayRouter = Router();

const relayLimiter = rateLimit({
  windowMs: 60 * 1000,
  max: 15,
  standardHeaders: true,
  legacyHeaders: false,
  message: {
    success: false,
    error: '中转安装请求过于频繁，请稍后再试。',
  },
});

/**
 * 恒定时间比较共享密钥，防止时序侧信道泄露与外部白嫖带宽
 */
function verifyAppSecret(req: Request, res: Response, next: NextFunction): void {
  if (!config.appSecret) {
    next();
    return;
  }

  const provided = (req.header('x-app-secret') || '').trim();
  const expectedBuf = Buffer.from(config.appSecret, 'utf8');
  const providedBuf = Buffer.from(provided, 'utf8');

  if (expectedBuf.length !== providedBuf.length || !crypto.timingSafeEqual(expectedBuf, providedBuf)) {
    res.status(401).json({
      success: false,
      error: '中转鉴权失败：X-App-Secret 密钥不正确，请在 App“设置”页面核对密钥。',
    });
    return;
  }

  next();
}

const relayUpload = multer({
  storage: multer.diskStorage({
    destination: async (req, _file, cb) => {
      try {
        const token = generateDownloadToken();
        const artifactDir = path.join(config.tempRootDir, 'artifacts', token);
        await fs.mkdir(artifactDir, { recursive: true });
        (req as { _relayToken?: string; _relayDir?: string })._relayToken = token;
        (req as { _relayToken?: string; _relayDir?: string })._relayDir = artifactDir;
        cb(null, artifactDir);
      } catch (err) {
        cb(err as Error, '');
      }
    },
    filename: (_req, _file, cb) => {
      cb(null, 'app.ipa');
    },
  }),
  limits: {
    fileSize: config.maxRelayIpaSizeBytes,
    files: 1,
    fields: 6,
  },
});

const relayStatusLimiter = rateLimit({
  windowMs: 60 * 1000,
  max: 120,
  standardHeaders: true,
  legacyHeaders: false,
  message: {
    success: false,
    error: '状态查询请求过于频繁，请稍后再试。',
  },
});

/**
 * GET /api/relay/:token/status
 * 查询 OTA 安装包是否已被 iOS 系统完整拉取（供客户端执行安装后自动清理 IPA）
 */
relayRouter.get('/relay/:token/status', relayStatusLimiter, verifyAppSecret, (req, res) => {
  const rawToken = req.params.token;
  const token = typeof rawToken === 'string' ? rawToken : '';
  const status = getArtifactInstallStatus(token);
  res.json({
    success: true,
    ...status,
  });
});

/**
 * POST /api/relay
 * 接收 iOS App 端已重签完成的 IPA，托管 15 分钟并返回 itms-services:// 安装链接
 */
relayRouter.post('/relay', relayLimiter, verifyAppSecret, relayUpload.single('ipa'), async (req, res) => {
  const token = (req as { _relayToken?: string })._relayToken;
  const artifactDir = (req as { _relayDir?: string })._relayDir;

  try {
    const ipaFile = req.file;
    const bundleId = typeof req.body?.bundleId === 'string' ? req.body.bundleId.trim() : '';
    const version = typeof req.body?.version === 'string' ? req.body.version.trim() : '';
    const title = typeof req.body?.title === 'string' ? req.body.title.trim() : '';

    if (!ipaFile || !token || !artifactDir) {
      if (artifactDir) {
        await fs.rm(artifactDir, { recursive: true, force: true }).catch(() => undefined);
      }
      res.status(400).json({
        success: false,
        error: '未收到有效的已签名 IPA 文件。',
      });
      return;
    }

    if (!bundleId || !version || !title) {
      await fs.rm(artifactDir, { recursive: true, force: true }).catch(() => undefined);
      res.status(400).json({
        success: false,
        error: '缺少必填元数据字段（bundleId / version / title）。',
      });
      return;
    }

    registerArtifact({
      token,
      ipaPath: ipaFile.path,
      artifactDir,
      bundleId,
      version,
      title,
    });

    const baseUrl = resolvePublicBaseUrl(req);
    const manifestUrl = `${baseUrl}/dl/${token}/manifest.plist`;
    const installUrl = buildItmsServicesUrl(manifestUrl);

    res.json({
      success: true,
      token,
      installUrl,
      manifestUrl,
      expiresInSeconds: Math.floor(config.tokenTtlMs / 1000),
    });
  } catch (err) {
    if (artifactDir) {
      await fs.rm(artifactDir, { recursive: true, force: true }).catch(() => undefined);
    }
    console.error('[POST /api/relay] 异常:', err instanceof Error ? err.message : 'Unknown error');
    res.status(500).json({
      success: false,
      error: '生成 OTA 中转安装链接失败，请稍后重试。',
    });
  }
});
