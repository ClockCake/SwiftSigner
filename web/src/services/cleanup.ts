import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';
import { config } from '../config';

/**
 * 关联到下载 Token 的临时签名产物元数据
 */
export interface DownloadArtifact {
  token: string;
  ipaPath: string;
  artifactDir: string;
  bundleId: string;
  version: string;
  title: string;
  createdAt: number;
  expiresAt: number;
  manifestFetchedAt?: number;
  ipaDownloadStartedAt?: number;
  ipaDownloadedAt?: number;
}

export interface ArtifactInstallStatus {
  found: boolean;
  manifestFetched: boolean;
  ipaDownloading: boolean;
  ipaDownloaded: boolean;
  downloadedAt: number | null;
}

const TOKEN_REGEX = /^[a-f0-9]{64}$/;
const COMPLETED_RETENTION_MS = 60 * 60 * 1000;
const artifactStore = new Map<string, DownloadArtifact>();
/**
 * 保留已完成 OTA 包体下发的 Token 时间戳（60 分钟），确保客户端从后台切回时仍能读取完成状态
 */
const completedDownloadHistory = new Map<string, number>();

/**
 * 确保运行时临时存储目录存在
 */
export async function ensureTempDirectories(): Promise<void> {
  await fs.mkdir(path.join(config.tempRootDir, 'uploads'), { recursive: true });
  await fs.mkdir(path.join(config.tempRootDir, 'artifacts'), { recursive: true });
}

/**
 * 生成 32 字节（64 位十六进制）高熵随机下载 Token
 */
export function generateDownloadToken(): string {
  return crypto.randomBytes(32).toString('hex');
}

/**
 * 校验下载 Token 是否符合格式规范（防止目录穿越）
 */
export function isValidDownloadToken(token: string): boolean {
  return TOKEN_REGEX.test(token);
}

/**
 * 注册临时签名产物，默认 15 分钟后过期自动清理
 */
export function registerArtifact(params: {
  token: string;
  ipaPath: string;
  artifactDir: string;
  bundleId: string;
  version: string;
  title: string;
}): DownloadArtifact {
  const now = Date.now();
  const record: DownloadArtifact = {
    ...params,
    createdAt: now,
    expiresAt: now + config.tokenTtlMs,
  };
  artifactStore.set(params.token, record);
  return record;
}

/**
 * 根据 Token 获取未过期的产物记录；若已过期则立即销毁并返回 null
 */
export function getActiveArtifact(token: string): DownloadArtifact | null {
  if (!isValidDownloadToken(token)) {
    return null;
  }
  const record = artifactStore.get(token);
  if (!record) {
    return null;
  }
  if (Date.now() >= record.expiresAt) {
    artifactStore.delete(token);
    void fs.rm(record.artifactDir, { recursive: true, force: true }).catch(() => undefined);
    return null;
  }
  return record;
}

/**
 * 记录 manifest.plist 已被 iOS 系统拉取（代表用户已在弹窗点击“安装”）
 */
export function markManifestFetched(token: string): void {
  const record = getActiveArtifact(token);
  if (record && !record.manifestFetchedAt) {
    record.manifestFetchedAt = Date.now();
  }
}

/**
 * 记录 IPA 安装包已开始被 iOS 系统下载
 */
export function markIpaDownloadStarted(token: string): void {
  const record = getActiveArtifact(token);
  if (record && !record.ipaDownloadStartedAt) {
    record.ipaDownloadStartedAt = Date.now();
  }
}

/**
 * 记录 IPA 安装包已完整下发至 iOS 设备
 */
export function markIpaDownloaded(token: string): void {
  const now = Date.now();
  const record = artifactStore.get(token);
  if (record) {
    record.ipaDownloadedAt = now;
  }
  if (isValidDownloadToken(token)) {
    completedDownloadHistory.set(token, now);
  }
}

/**
 * 查询指定 Token 的 OTA 下载与安装进展状态
 */
export function getArtifactInstallStatus(token: string): ArtifactInstallStatus {
  if (!isValidDownloadToken(token)) {
    return {
      found: false,
      manifestFetched: false,
      ipaDownloading: false,
      ipaDownloaded: false,
      downloadedAt: null,
    };
  }

  const completedTime = completedDownloadHistory.get(token);
  const active = getActiveArtifact(token);

  if (completedTime) {
    return {
      found: true,
      manifestFetched: true,
      ipaDownloading: false,
      ipaDownloaded: true,
      downloadedAt: completedTime,
    };
  }

  if (!active) {
    return {
      found: false,
      manifestFetched: false,
      ipaDownloading: false,
      ipaDownloaded: false,
      downloadedAt: null,
    };
  }

  return {
    found: true,
    manifestFetched: Boolean(active.manifestFetchedAt),
    ipaDownloading: Boolean(active.ipaDownloadStartedAt && !active.ipaDownloadedAt),
    ipaDownloaded: Boolean(active.ipaDownloadedAt),
    downloadedAt: active.ipaDownloadedAt ?? null,
  };
}

/**
 * 执行一次过期产物与孤立临时目录清理
 */
export async function purgeExpiredFiles(): Promise<void> {
  const now = Date.now();

  // 0. 清理超过保留期的已完成 Token 记录
  for (const [token, finishedAt] of completedDownloadHistory.entries()) {
    if (now - finishedAt >= COMPLETED_RETENTION_MS) {
      completedDownloadHistory.delete(token);
    }
  }

  // 1. 清理内存索引中已到期的下载产物
  for (const [token, record] of artifactStore.entries()) {
    if (now >= record.expiresAt) {
      artifactStore.delete(token);
      await fs.rm(record.artifactDir, { recursive: true, force: true }).catch(() => undefined);
    }
  }

  // 2. 兜底扫描磁盘目录，清理超过 TTL 仍残留的孤立文件夹
  for (const sub of ['uploads', 'artifacts']) {
    const dirPath = path.join(config.tempRootDir, sub);
    const entries = await fs.readdir(dirPath, { withFileTypes: true }).catch(() => []);
    for (const entry of entries) {
      const fullPath = path.join(dirPath, entry.name);
      const stat = await fs.stat(fullPath).catch(() => null);
      if (stat && now - stat.mtimeMs > config.tokenTtlMs + 60_000) {
        await fs.rm(fullPath, { recursive: true, force: true }).catch(() => undefined);
      }
    }
  }
}

/**
 * 启动定时后台清理器（默认每 5 分钟运行一次）
 */
export function startCleanupScheduler(): NodeJS.Timeout {
  const timer = setInterval(() => {
    void purgeExpiredFiles();
  }, config.cleanupIntervalMs);
  timer.unref();
  return timer;
}
