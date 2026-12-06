import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';
import { Router } from 'express';
import rateLimit from 'express-rate-limit';
import multer from 'multer';
import { config, resolvePublicBaseUrl } from '../config';
import { generateDownloadToken, registerArtifact } from '../services/cleanup';
import { buildItmsServicesUrl } from '../services/manifest';
import { parseAndValidateProvision, ProvisionValidationError } from '../services/provision';
import { runZSignOnMotherIpa, ZSignExecutionError } from '../services/zsignRunner';

export const signRouter = Router();

/**
 * 针对 /api/sign 的单 IP 速率限制（每分钟最多 5 次，防止暴力枚举密码或消耗服务器算力）
 */
const signLimiter = rateLimit({
  windowMs: 60 * 1000,
  max: 5,
  standardHeaders: true,
  legacyHeaders: false,
  message: {
    success: false,
    error: '签名请求过于频繁，请等待 1 分钟后再试。',
  },
});

const certUpload = multer({
  storage: multer.diskStorage({
    destination: async (req, _file, cb) => {
      try {
        let reqUploadDir = (req as { _certUploadDir?: string })._certUploadDir;
        if (!reqUploadDir) {
          reqUploadDir = path.join(config.tempRootDir, 'uploads', `sign_${crypto.randomUUID()}`);
          (req as { _certUploadDir?: string })._certUploadDir = reqUploadDir;
        }
        await fs.mkdir(reqUploadDir, { recursive: true });
        cb(null, reqUploadDir);
      } catch (err) {
        cb(err as Error, '');
      }
    },
    filename: (_req, file, cb) => {
      const ext = path.extname(file.originalname).toLowerCase();
      cb(null, `${file.fieldname}_${crypto.randomUUID()}${ext}`);
    },
  }),
  limits: {
    fileSize: config.maxCertFileSizeBytes,
    files: 2,
    fields: 5,
  },
});

/**
 * POST /api/sign
 * 用户上传 .p12 + .mobileprovision + password，服务端现场重签 SwiftSigner 母包并返回 itms-services 安装链接
 */
signRouter.post(
  '/sign',
  signLimiter,
  certUpload.fields([
    { name: 'p12', maxCount: 1 },
    { name: 'provision', maxCount: 1 },
  ]),
  async (req, res) => {
    const cleanUploadedCerts = async (): Promise<void> => {
      const dir = (req as { _certUploadDir?: string })._certUploadDir;
      if (dir) {
        (req as { _certUploadDir?: string })._certUploadDir = undefined;
        await fs.rm(dir, { recursive: true, force: true }).catch(() => undefined);
      }
    };

    try {
      const files = (req.files || {}) as Record<string, Express.Multer.File[]>;
      const p12File = files.p12?.[0];
      const provisionFile = files.provision?.[0];

      if (!p12File || !provisionFile) {
        await cleanUploadedCerts();
        res.status(400).json({
          success: false,
          error: '请同时上传 .p12 证书文件与 .mobileprovision 描述文件。',
        });
        return;
      }

      const p12Ext = path.extname(p12File.originalname).toLowerCase();
      const provExt = path.extname(provisionFile.originalname).toLowerCase();

      if (p12Ext !== '.p12' && p12Ext !== '.pfx') {
        await cleanUploadedCerts();
        res.status(400).json({
          success: false,
          error: '证书文件扩展名无效，请上传 .p12 格式证书。',
        });
        return;
      }

      if (provExt !== '.mobileprovision' && provExt !== '.provisionprofile') {
        await cleanUploadedCerts();
        res.status(400).json({
          success: false,
          error: '描述文件扩展名无效，请上传 .mobileprovision 格式文件。',
        });
        return;
      }

      const password = typeof req.body?.password === 'string' ? req.body.password : '';
      const customNameRaw = typeof req.body?.customName === 'string' ? req.body.customName.trim() : '';
      const appTitle = customNameRaw.slice(0, 40) || config.defaultAppTitle;

      // 1. 解析并校验 .mobileprovision 是否过期、识别通配符或显式 Bundle ID
      const provInfo = await parseAndValidateProvision(provisionFile.path);
      const targetBundleId = provInfo.isWildcard
        ? config.defaultBundleId
        : provInfo.explicitBundleId || config.defaultBundleId;

      // 2. 创建临时签名产物输出目录
      const token = generateDownloadToken();
      const artifactDir = path.join(config.tempRootDir, 'artifacts', token);
      await fs.mkdir(artifactDir, { recursive: true });
      const outputIpaPath = path.join(artifactDir, 'app.ipa');

      try {
        // 3. 调用 zsign CLI 现场重签母包
        await runZSignOnMotherIpa({
          p12Path: p12File.path,
          password,
          provisionPath: provisionFile.path,
          inputIpaPath: config.motherIpaPath,
          outputIpaPath,
          targetBundleId,
          customAppName: customNameRaw ? appTitle : undefined,
        });
      } catch (signErr) {
        await fs.rm(artifactDir, { recursive: true, force: true }).catch(() => undefined);
        throw signErr;
      }

      // 重签完成后，在向客户端返回响应前立即擦除原始证书目录
      await cleanUploadedCerts();

      // 4. 注册 15 分钟有效期的临时下载 Token
      registerArtifact({
        token,
        ipaPath: outputIpaPath,
        artifactDir,
        bundleId: targetBundleId,
        version: config.defaultAppVersion,
        title: appTitle,
      });

      const baseUrl = resolvePublicBaseUrl(req);
      const manifestUrl = `${baseUrl}/dl/${token}/manifest.plist`;
      const installUrl = buildItmsServicesUrl(manifestUrl);

      res.json({
        success: true,
        token,
        installUrl,
        manifestUrl,
        certInfo: {
          teamName: provInfo.teamName,
          expirationDate: provInfo.expirationDate.toISOString(),
          remainingDays: provInfo.remainingDays,
          bundleId: targetBundleId,
          isWildcard: provInfo.isWildcard,
        },
        expiresInSeconds: Math.floor(config.tokenTtlMs / 1000),
      });
    } catch (err) {
      await cleanUploadedCerts();
      if (err instanceof ProvisionValidationError || err instanceof ZSignExecutionError) {
        res.status(err.statusCode).json({
          success: false,
          error: err.message,
        });
        return;
      }
      console.error('[POST /api/sign] 未预期异常:', err instanceof Error ? err.message : 'Unknown error');
      res.status(500).json({
        success: false,
        error: '服务器内部处理失败，请稍后重试。',
      });
    } finally {
      // 隐私安全兜底：确保任何提前中断路径也不会残留证书文件
      await cleanUploadedCerts();
    }
  }
);
