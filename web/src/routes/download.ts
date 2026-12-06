import fs from 'node:fs';
import { Router } from 'express';
import { resolvePublicBaseUrl } from '../config';
import { getActiveArtifact } from '../services/cleanup';
import { buildManifestPlist } from '../services/manifest';

export const downloadRouter = Router();

/**
 * GET /dl/:token/manifest.plist
 * 返回供 iOS itunesstored 读取的标准 OTA 安装清单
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
 * 提供已重签名的 IPA 二进制下载，原生支持 HTTP Range 断点续传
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
