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
}

const TOKEN_REGEX = /^[a-f0-9]{64}$/;
const artifactStore = new Map<string, DownloadArtifact>();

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
 * 执行一次过期产物与孤立临时目录清理
 */
export async function purgeExpiredFiles(): Promise<void> {
  const now = Date.now();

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
