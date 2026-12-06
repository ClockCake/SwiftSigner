import os from 'node:os';
import path from 'node:path';
import type { Request } from 'express';

/**
 * 全局服务端运行配置
 */
export const config = {
  /** HTTP 监听端口 */
  port: Number(process.env.PORT || 3000),

  /** 显式配置的公网 HTTPS 域名（不带尾斜杠） */
  publicBaseUrl: (process.env.PUBLIC_BASE_URL || '').trim().replace(/\/+$/, ''),

  /** 供 iOS App 调用 /api/relay 时校验的共享密钥 */
  appSecret: (process.env.APP_SECRET || '').trim(),

  /** 预置未签名母包路径 */
  motherIpaPath: process.env.MOTHER_IPA_PATH
    ? path.resolve(process.env.MOTHER_IPA_PATH)
    : path.resolve(__dirname, '../assets/mother.ipa'),

  /** 通配符描述文件默认 Bundle ID */
  defaultBundleId: (process.env.DEFAULT_BUNDLE_ID || 'com.swiftsigner.app').trim(),

  /** 默认签名器显示名称 */
  defaultAppTitle: (process.env.DEFAULT_APP_TITLE || '翎签').trim(),

  /** 默认母包版本号 */
  defaultAppVersion: (process.env.DEFAULT_APP_VERSION || '1.0.2').trim(),

  /** 临时签名产物与上传缓存根目录 */
  tempRootDir: process.env.TEMP_DIR
    ? path.resolve(process.env.TEMP_DIR)
    : path.join(os.tmpdir(), 'swiftsigner_runtime'),

  /** 临时下载链接有效时长（毫秒，默认 15 分钟） */
  tokenTtlMs: Math.max(60, Number(process.env.TOKEN_TTL_SECONDS || 900)) * 1000,

  /** 后台过期文件巡检间隔（毫秒，默认 5 分钟） */
  cleanupIntervalMs: 5 * 60 * 1000,

  /** 证书与描述文件最大上传限制（5 MB） */
  maxCertFileSizeBytes: 5 * 1024 * 1024,

  /** App 中转已签名 IPA 最大上传限制（默认 512 MB） */
  maxRelayIpaSizeBytes: Math.max(10, Number(process.env.MAX_RELAY_IPA_MB || 512)) * 1024 * 1024,

  /** zsign 最大并发进程数 */
  maxConcurrentZsign: Math.max(1, Number(process.env.MAX_CONCURRENT_ZSIGN || 2)),

  /** 单次 zsign 重签超时时间（毫秒） */
  zsignTimeoutMs: Math.max(15_000, Number(process.env.ZSIGN_TIMEOUT_MS || 150_000)),

  /** zsign CLI 命令名或绝对路径 */
  zsignBin: (process.env.ZSIGN_BIN || 'zsign').trim(),

  /** 是否启用从 GitHub Releases 自动拉取并替换最新未签名母包 */
  githubAutoSync: (process.env.GITHUB_AUTO_SYNC || 'true').trim().toLowerCase() !== 'false',

  /** GitHub 仓库标识（格式 owner/repo） */
  githubRepo: (process.env.GITHUB_REPO || 'ClockCake/SwiftSigner').trim(),

  /** 可选 GitHub Personal Access Token（用于私有仓库或提升 API 速率配额） */
  githubToken: (process.env.GITHUB_TOKEN || '').trim(),

  /** GitHub Release 中优先匹配的母包附件文件名（未精确命中时自动回退首个 .ipa 附件） */
  githubAssetName: (process.env.GITHUB_ASSET_NAME || 'SwiftSigner-unsigned.ipa').trim(),

  /** 后台自动巡检 GitHub Release 最新版本的间隔（毫秒，默认 5 分钟） */
  githubSyncIntervalMs: Math.max(60, Number(process.env.GITHUB_SYNC_INTERVAL_SECONDS || 300)) * 1000,

  /** 单次从 GitHub 下载最新母包的超时时间（毫秒，默认 3 分钟） */
  githubDownloadTimeoutMs: Math.max(30_000, Number(process.env.GITHUB_DOWNLOAD_TIMEOUT_MS || 180_000)),

  /** 允许自动下载的最大母包体积（默认 256 MB） */
  maxMotherIpaSizeBytes: Math.max(20, Number(process.env.MAX_MOTHER_IPA_MB || 256)) * 1024 * 1024,

  /** 可选 GitHub Release Webhook 签名密钥（配置后支持秒级推送更新） */
  githubWebhookSecret: (process.env.GITHUB_WEBHOOK_SECRET || '').trim(),

  /** 可选 GitHub Release 附件下载加速前缀（国内服务器可选配，仍强制执行官方 SHA-256 防篡改校验） */
  githubDownloadProxyPrefix: (process.env.GITHUB_DOWNLOAD_PROXY || '').trim().replace(/\/+$/, ''),
};

/**
 * 解析当前请求的公网 HTTPS 根地址（优先使用环境变量 PUBLIC_BASE_URL，未设置时根据反向代理头推导）
 */
export function resolvePublicBaseUrl(req: Request): string {
  if (config.publicBaseUrl) {
    return config.publicBaseUrl;
  }
  const forwardedProto = (req.headers['x-forwarded-proto'] as string | undefined)?.split(',')[0]?.trim();
  const proto = forwardedProto || req.protocol || 'https';
  const host = (req.headers['x-forwarded-host'] as string | undefined)?.split(',')[0]?.trim() || req.get('host') || `localhost:${config.port}`;
  return `${proto}://${host}`;
}
