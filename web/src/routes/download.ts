import fs from 'node:fs';
import { Router } from 'express';
import rateLimit from 'express-rate-limit';
import { resolvePublicBaseUrl } from '../config';
import { getActiveArtifact } from '../services/cleanup';
import { buildLocalLoopbackManifestPlist, buildManifestPlist } from '../services/manifest';

export const downloadRouter = Router();

const localManifestLimiter = rateLimit({
  windowMs: 60 * 1000,
  max: 120,
  standardHeaders: true,
  legacyHeaders: false,
});

/**
 * GET /dl/local/:payload/manifest.plist
 * 免上传本地直装：零磁盘写入，动态返回指向手机本机 http://127.0.0.1:<port>/<token>/app.ipa 的标准 manifest.plist
 */
downloadRouter.get('/local/:payload/manifest.plist', localManifestLimiter, (req, res) => {
  const rawPayload = typeof req.params.payload === 'string' ? req.params.payload : '';
  const plistXml = buildLocalLoopbackManifestPlist(rawPayload);

  if (!plistXml) {
    res.status(400).type('text/plain; charset=utf-8').send('本地安装清单参数无效。');
    return;
  }

  res
    .status(200)
    .set({
      'Content-Type': 'application/xml; charset=utf-8',
      'Cache-Control': 'no-store, no-cache, must-revalidate',
    })
    .send(plistXml);
});

/**
 * GET /dl/:token/manifest.plist
 * 返回供网页端在线重签母包安装的 OTA 清单
 */
downloadRouter.get('/:token/manifest.plist', (req, res) => {
  const artifact = getActiveArtifact(req.params.token);
  if (!artifact || !fs.existsSync(artifact.ipaPath)) {
    res.status(404).type('text/plain; charset=utf-8').send('下载链接不存在或已超过 15 分钟有效期。');
    return;
  }

  const baseUrl = resolvePublicBaseUrl(req);
  const ipaUrl = `${baseUrl}/dl/${artifact.token}/app.ipa`;
  const plistXml = buildManifestPlist({
    ipaUrl,
    bundleId: artifact.bundleId,
    version: artifact.version,
    title: artifact.title,
  });

  res
    .status(200)
    .set({
      'Content-Type': 'application/xml; charset=utf-8',
      'Cache-Control': 'no-store, no-cache, must-revalidate',
    })
    .send(plistXml);
});

/**
 * GET /dl/:token/app.ipa
 * 提供网页端已重签名母包的 IPA 二进制下载，原生支持 HTTP Range 断点续传
 */
downloadRouter.get('/:token/app.ipa', (req, res) => {
  const artifact = getActiveArtifact(req.params.token);
  if (!artifact || !fs.existsSync(artifact.ipaPath)) {
    res.status(404).type('text/plain; charset=utf-8').send('安装包不存在或已超过 15 分钟有效期被自动清理。');
    return;
  }

  res.sendFile(
    artifact.ipaPath,
    {
      acceptRanges: true,
      cacheControl: false,
      headers: {
        'Content-Type': 'application/octet-stream',
        'Content-Disposition': 'attachment; filename="app.ipa"',
        'Cache-Control': 'no-store',
      },
    },
    (err) => {
      if (err && !res.headersSent) {
        res.status(404).end();
      }
    }
  );
});
