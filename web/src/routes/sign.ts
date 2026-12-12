import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';
import { Router } from 'express';
import rateLimit from 'express-rate-limit';
import multer from 'multer';
import { config, resolvePublicBaseUrl } from '../config';
import { prepareMotherStage } from '../services/bootstrapInjector';
import { generateDownloadToken, registerArtifact } from '../services/cleanup';
import { buildItmsServicesUrl } from '../services/manifest';
import {
  parseAndValidateProvision, ProvisionValidationError, readSigningCertificate, validateTunnelProfiles,
} from '../services/provision';
import { ensureLatestMotherIpaReady } from '../services/releaseSync';
import { ensureMotherIpaExists, runZSignOnMotherIpa, ZSignExecutionError } from '../services/zsignRunner';

export const signRouter = Router();

/**
 * 针对 /api/sign 的单 IP 速率限制（每分钟最多 5 次）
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
    files: 3,
    fields: 8,
  },
});

/**
 * POST /api/sign
 * 上传 P12、密码及主应用描述文件后重签母包。使用虚拟定位时还需上传 VPN 扩展描述文件。
 */
signRouter.post(
  '/sign',
  signLimiter,
  certUpload.fields([
    { name: 'p12', maxCount: 1 },
    { name: 'provision', maxCount: 1 },
    { name: 'vpnProvision', maxCount: 1 },
  ]),
  async (req, res) => {
    let stageDir: string | undefined;

    const cleanSensitiveTempDirs = async (): Promise<void> => {
      const dir = (req as { _certUploadDir?: string })._certUploadDir;
      if (dir) {
        (req as { _certUploadDir?: string })._certUploadDir = undefined;
        await fs.rm(dir, { recursive: true, force: true }).catch(() => undefined);
      }
      if (stageDir) {
        const sDir = stageDir;
        stageDir = undefined;
        await fs.rm(sDir, { recursive: true, force: true }).catch(() => undefined);
      }
    };

    try {
      const files = (req.files || {}) as Record<string, Express.Multer.File[]>;
      const p12File = files.p12?.[0];
      const provisionFile = files.provision?.[0];
      const vpnProvisionFile = files.vpnProvision?.[0];

      if (!p12File || !provisionFile) {
        await cleanSensitiveTempDirs();
        res.status(400).json({
          success: false,
          error: '请同时上传 .p12 证书文件与 .mobileprovision 描述文件。',
        });
        return;
      }

      const p12Ext = path.extname(p12File.originalname).toLowerCase();

      if (p12Ext !== '.p12' && p12Ext !== '.pfx') {
        await cleanSensitiveTempDirs();
        res.status(400).json({
          success: false,
          error: '证书文件扩展名无效，请上传 .p12 格式证书。',
        });
        return;
      }

      if ([provisionFile, vpnProvisionFile].some((file) =>
        file && !['.mobileprovision', '.provisionprofile'].includes(path.extname(file.originalname).toLowerCase())
      )) {
        await cleanSensitiveTempDirs();
        res.status(400).json({
          success: false,
          error: '描述文件扩展名无效，请上传 .mobileprovision 格式文件。',
        });
        return;
      }

      const password = typeof req.body?.password === 'string' ? req.body.password : '';
      const customNameRaw = typeof req.body?.customName === 'string' ? req.body.customName.trim() : '';
      const appTitle = customNameRaw.slice(0, 40) || config.defaultAppTitle;

      // 默认开启随包预置证书（除非前端显式传 false / 0）
      const embedRaw = typeof req.body?.embedCert === 'string' ? req.body.embedCert.trim().toLowerCase() : 'true';
      const shouldEmbedCert = embedRaw !== 'false' && embedRaw !== '0';

      // 1. 解析并校验 .mobileprovision 是否过期、识别通配符或显式 Bundle ID
      const provInfo = await parseAndValidateProvision(provisionFile.path, config.defaultBundleId);
      const targetBundleId = provInfo.bundleId;
      let expirationDate = provInfo.expirationDate;
      if (vpnProvisionFile) {
        const tunnel = await parseAndValidateProvision(vpnProvisionFile.path, `${targetBundleId}.PlumeTunnel`);
        const certificate = await readSigningCertificate(p12File.path, password);
        validateTunnelProfiles(provInfo, tunnel, certificate);
        expirationDate = new Date(Math.min(
          expirationDate.getTime(), tunnel.expirationDate.getTime(), Date.parse(certificate.validTo)
        ));
      }

      // 校验并确保最新未签名母包已就绪（若本地尚未拉取则自动向 GitHub Release 同步最新版）
      const { ipaPath: activeMotherIpaPath, version: activeMotherVersion } = await ensureLatestMotherIpaReady();
      await ensureMotherIpaExists(activeMotherIpaPath);

      const baseUrl = resolvePublicBaseUrl(req);

      // 2. 装入已授权的可选扩展。是否预置证书独立于 VPN 开关。
      stageDir = path.join(config.tempRootDir, 'uploads', `stage_${crypto.randomUUID()}`);
      const appBundleDir = await prepareMotherStage({
        motherIpaPath: activeMotherIpaPath,
        stageDir,
        includeTunnel: Boolean(vpnProvisionFile),
        embedCert: shouldEmbedCert,
        p12Path: p12File.path,
        provisionPath: provisionFile.path,
        password,
        customName: provInfo.teamName,
        relayServerUrl: baseUrl,
      });

      // 3. 创建临时签名产物输出目录
      const token = generateDownloadToken();
      const artifactDir = path.join(config.tempRootDir, 'artifacts', token);
      await fs.mkdir(artifactDir, { recursive: true });
      const outputIpaPath = path.join(artifactDir, 'app.ipa');

      try {
        // 4. 调用 zsign CLI 现场重签（自动将 EmbeddedBootstrapCert 纳入 CodeResources 哈希签名）
        await runZSignOnMotherIpa({
          p12Path: p12File.path,
          password,
          provisionPath: provisionFile.path,
          vpnProvisionPath: vpnProvisionFile?.path,
          appBundleDir,
          motherIpaPathForCheck: activeMotherIpaPath,
          outputIpaPath,
          targetBundleId,
          signingEntitlements: provInfo.signingEntitlements,
          customAppName: customNameRaw ? appTitle : undefined,
        });
      } catch (signErr) {
        await fs.rm(artifactDir, { recursive: true, force: true }).catch(() => undefined);
        throw signErr;
      }

      // 响应返回前立即物理擦除原始证书上传目录与母包解包暂存目录
      await cleanSensitiveTempDirs();

      // 5. 注册 15 分钟有效期的临时下载 Token（动态绑定最新母包版本号）
      registerArtifact({
        token,
        ipaPath: outputIpaPath,
        artifactDir,
        bundleId: targetBundleId,
        version: activeMotherVersion,
        title: appTitle,
      });

      const manifestUrl = `${baseUrl}/dl/${token}/manifest.plist`;
      const installUrl = buildItmsServicesUrl(manifestUrl);

      res.json({
        success: true,
        token,
        installUrl,
        manifestUrl,
        appVersion: activeMotherVersion,
        embeddedInApp: shouldEmbedCert,
        includesVPN: Boolean(vpnProvisionFile),
        certInfo: {
          teamName: provInfo.teamName,
          expirationDate: expirationDate.toISOString(),
          remainingDays: Math.floor((expirationDate.getTime() - Date.now()) / 86_400_000),
          bundleId: targetBundleId,
          isWildcard: provInfo.isWildcard,
        },
        expiresInSeconds: Math.floor(config.tokenTtlMs / 1000),
      });
    } catch (err) {
      await cleanSensitiveTempDirs();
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
      await cleanSensitiveTempDirs();
    }
  }
);
