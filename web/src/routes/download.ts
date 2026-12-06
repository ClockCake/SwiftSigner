import fs from 'node:fs';
import { Router } from 'express';
import { resolvePublicBaseUrl } from '../config';
import {
  getActiveArtifact,
  markIpaDownloaded,
  markIpaDownloadStarted,
  markManifestFetched,
} from '../services/cleanup';
import { buildManifestPlist } from '../services/manifest';

export const downloadRouter = Router();

/**
 * 判断当前 HTTP 请求（含 Range 分段请求）是否覆盖了 IPA 文件末尾的完整主体传输，
 * 排除 iOS itunesstored 在开始前发送的 bytes=0-1 等小字节嗅探请求。
 */
function doesRequestCoverFileEnd(rangeHeader: string | undefined, totalSize: number): boolean {
  if (totalSize <= 0) {
    return false;
  }
  if (!rangeHeader) {
    return true;
  }
  const trimmed = rangeHeader.trim();
  const match = /^bytes=(\d*)-(\d*)$/i.exec(trimmed);
  if (!match) {
    return false;
  }
  const [, startStr, endStr] = match;
  if (startStr === '' && endStr !== '') {
    const suffixLen = Number(endStr);
    return Number.isFinite(suffixLen) && suffixLen >= totalSize;
  }
  if (startStr !== '' && endStr === '') {
    const start = Number(startStr);
    return Number.isFinite(start) && start >= 0 && start < totalSize;
  }
  if (startStr !== '' && endStr !== '') {
    const start = Number(startStr);
    const end = Number(endStr);
    if (!Number.isFinite(start) || !Number.isFinite(end) || end < start) {
      return false;
    }
    const clampedEnd = Math.min(end, totalSize - 1);
    const chunkLen = clampedEnd - start + 1;
    const minValidTailBytes = Math.min(totalSize, 4096);
    return clampedEnd >= totalSize - 1 && chunkLen >= minValidTailBytes;
  }
  return false;
}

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

  markManifestFetched(artifact.token);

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

  let totalSize = 0;
  try {
    totalSize = fs.statSync(artifact.ipaPath).size;
  } catch {
    res.status(404).type('text/plain; charset=utf-8').send('安装包无法读取。');
    return;
  }

  const rangeHeader = typeof req.headers.range === 'string' ? req.headers.range : undefined;
  const coversEnd = doesRequestCoverFileEnd(rangeHeader, totalSize);
  markIpaDownloadStarted(artifact.token);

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
      if (err) {
        if (!res.headersSent) {
          res.status(404).end();
        }
        return;
      }
      if (coversEnd) {
        markIpaDownloaded(artifact.token);
      }
    }
  );
});
