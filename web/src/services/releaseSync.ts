import crypto from 'node:crypto';
import fsSync from 'node:fs';
import fs from 'node:fs/promises';
import path from 'node:path';
import { Readable, Transform } from 'node:stream';
import { pipeline } from 'node:stream/promises';
import type { ReadableStream as WebReadableStream } from 'node:stream/web';
import AdmZip from 'adm-zip';
import plist from 'plist';
import { config } from '../config';

/**
 * 持久化记录当前服务器上最新母包的版本元数据
 */
export interface MotherReleaseMeta {
  version: string;
  tagName: string;
  rawTagName: string;
  releaseId: number;
  releaseName: string;
  assetId: number;
  assetName: string;
  assetUpdatedAt: string;
  publishedAt: string;
  fileSize: number;
  sha256: string;
  htmlUrl: string;
  repo: string;
  syncedAt: string;
}

/**
 * 对外返回的服务端母包与同步状态快照（不含任何敏感凭据或宿主机绝对路径）
 */
export interface MotherReleaseStatus {
  ready: boolean;
  version: string;
  tagName: string;
  releaseName: string | null;
  publishedAt: string | null;
  fileSize: number | null;
  source: 'github' | 'local' | 'none';
  autoSyncEnabled: boolean;
  syncing: boolean;
  repo: string;
  htmlUrl: string | null;
  lastCheckedAt: string | null;
  lastSyncedAt: string | null;
  lastSyncError: string | null;
}

export interface SyncExecutionResult {
  updated: boolean;
  previousVersion: string | null;
  status: MotherReleaseStatus;
}

interface GitHubReleaseAssetPayload {
  id: number;
  url: string;
  name: string;
  state: string;
  size: number;
  digest?: string | null;
  updated_at: string;
  browser_download_url: string;
}

interface GitHubReleasePayload {
  id: number;
  tag_name: string;
  name?: string | null;
  draft?: boolean;
  prerelease?: boolean;
  published_at?: string | null;
  updated_at?: string | null;
  html_url?: string | null;
  assets?: GitHubReleaseAssetPayload[];
}

const REPO_SLUG_REGEX = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/;
const META_FILENAME = 'mother.meta.json';

let activeIpaPath: string = config.motherIpaPath;
let activeMetaPath: string = path.join(path.dirname(config.motherIpaPath), META_FILENAME);
let currentMeta: MotherReleaseMeta | null = null;
let localFallbackInfo: { version: string; fileSize: number; mtimeMs: number } | null = null;

let cachedEtag: string | null = null;
let lastCheckedAtIso: string | null = null;
let lastSyncErrorMsg: string | null = null;
let syncInFlight: Promise<SyncExecutionResult> | null = null;
let storageResolved = false;

/**
 * 清洗 Git 标签为标准版本号（兼容 v1.0.2、v.1.0.2、V1.0.2 等写法）
 */
export function normalizeVersionFromTag(rawTag: string): { version: string; tagName: string } {
  const trimmed = rawTag.trim();
  const cleaned = trimmed.replace(/^[vV]\.?/, '').trim();
  const version = cleaned || config.defaultAppVersion;
  return {
    version,
    tagName: `v${version}`,
  };
}

/**
 * 探测并确定可写的母包存储目录（若挂载目录为只读如 :ro，自动回退至运行时可写缓存目录）
 */
async function ensureWritableStorageLocation(): Promise<{ ipaPath: string; metaPath: string; dirPath: string }> {
  const preferredDir = path.dirname(config.motherIpaPath);
  const preferredIpaName = path.basename(config.motherIpaPath);

  try {
    await fs.mkdir(preferredDir, { recursive: true });
    const probeFile = path.join(preferredDir, `.write_probe_${process.pid}_${Date.now()}`);
    await fs.writeFile(probeFile, 'ok', 'utf8');
    await fs.rm(probeFile, { force: true });

    activeIpaPath = path.join(preferredDir, preferredIpaName);
    activeMetaPath = path.join(preferredDir, META_FILENAME);
    storageResolved = true;
    return { ipaPath: activeIpaPath, metaPath: activeMetaPath, dirPath: preferredDir };
  } catch {
    const fallbackDir = path.join(config.tempRootDir, 'mother_release');
    await fs.mkdir(fallbackDir, { recursive: true });
    activeIpaPath = path.join(fallbackDir, 'mother.ipa');
    activeMetaPath = path.join(fallbackDir, META_FILENAME);
    if (!storageResolved) {
      console.warn(
        `[ReleaseSync] 默认母包目录不可写 (${preferredDir})，已自动切换至可写托管目录: ${fallbackDir}`
      );
    }
    storageResolved = true;
    return { ipaPath: activeIpaPath, metaPath: activeMetaPath, dirPath: fallbackDir };
  }
}

/**
 * 从 IPA 压缩包内校验 Payload/*.app 结构，并尝试提取 Info.plist 中的真实版本号
 */
function inspectAndVerifyIpaArchive(ipaFilePath: string): { valid: boolean; bundleVersion: string | null } {
  const zip = new AdmZip(ipaFilePath);
  const entries = zip.getEntries();

  const appDirEntry = entries.find((entry) => /^Payload\/[^/]+\.app\/$/i.test(entry.entryName) || /^Payload\/[^/]+\.app\/Info\.plist$/i.test(entry.entryName));
  if (!appDirEntry) {
    return { valid: false, bundleVersion: null };
  }

  const infoEntry = entries.find((entry) => /^Payload\/[^/]+\.app\/Info\.plist$/i.test(entry.entryName));
  if (!infoEntry) {
    return { valid: true, bundleVersion: null };
  }

  try {
    const rawText = infoEntry.getData().toString('utf8');
    if (rawText.includes('<plist')) {
      const parsed = plist.parse(rawText) as Record<string, unknown>;
      const shortVer = typeof parsed.CFBundleShortVersionString === 'string' ? parsed.CFBundleShortVersionString.trim() : '';
      if (shortVer) {
        return { valid: true, bundleVersion: shortVer };
      }
    }
  } catch {
    // 二进制格式 Info.plist 跳过文本解析，使用 GitHub Release 标签版本
  }

  return { valid: true, bundleVersion: null };
}

/**
 * 清理同目录下除当前激活母包之外的所有旧版本 .ipa 与残留下载临时文件，确保磁盘只保留唯一最新版
 */
async function purgeObsoleteIpaFiles(dirPath: string, keepIpaBaseName: string): Promise<void> {
  const entries = await fs.readdir(dirPath, { withFileTypes: true }).catch(() => []);
  for (const entry of entries) {
    if (!entry.isFile()) {
      continue;
    }
    const name = entry.name;
    if (name === keepIpaBaseName || name === META_FILENAME || name === '.gitkeep') {
      continue;
    }
    const lower = name.toLowerCase();
    const isOldIpa = lower.endsWith('.ipa');
    const isTempDownload = lower.includes('.downloading.') || lower.endsWith('.ipa.tmp');
    if (isOldIpa || isTempDownload) {
      await fs.rm(path.join(dirPath, name), { force: true }).catch(() => undefined);
    }
  }
}

/**
 * 读取本地持久化的母包元数据与本地手动母包信息
 */
async function loadLocalState(): Promise<void> {
  await ensureWritableStorageLocation();

  // 若可写回退目录尚无母包，而默认路径已有手动放置的母包，优先纳入识别
  const candidatePaths: Array<{ ipa: string; meta: string }> = [
    { ipa: activeIpaPath, meta: activeMetaPath },
  ];
  if (activeIpaPath !== config.motherIpaPath) {
    candidatePaths.push({
      ipa: config.motherIpaPath,
      meta: path.join(path.dirname(config.motherIpaPath), META_FILENAME),
    });
  }

  for (const candidate of candidatePaths) {
    const stat = await fs.stat(candidate.ipa).catch(() => null);
    if (!stat || !stat.isFile() || stat.size <= 0) {
      continue;
    }

    activeIpaPath = candidate.ipa;
    activeMetaPath = candidate.meta;

    try {
      const rawMeta = await fs.readFile(candidate.meta, 'utf8');
      const parsed = JSON.parse(rawMeta) as MotherReleaseMeta;
      if (parsed && typeof parsed.version === 'string' && typeof parsed.assetId === 'number') {
        currentMeta = parsed;
        return;
      }
    } catch {
      // 无元数据文件时按本地手动放入的母包解析版本号
    }

    try {
      const inspected = inspectAndVerifyIpaArchive(candidate.ipa);
      localFallbackInfo = {
        version: inspected.bundleVersion || config.defaultAppVersion,
        fileSize: stat.size,
        mtimeMs: stat.mtimeMs,
      };
    } catch {
      localFallbackInfo = {
        version: config.defaultAppVersion,
        fileSize: stat.size,
        mtimeMs: stat.mtimeMs,
      };
    }
    return;
  }
}

/**
 * 获取当前有效的最新母包磁盘路径
 */
export function getActiveMotherIpaPath(): string {
  if (fsSync.existsSync(activeIpaPath)) {
    return activeIpaPath;
  }
  if (fsSync.existsSync(config.motherIpaPath)) {
    return config.motherIpaPath;
  }
  return activeIpaPath;
}

/**
 * 获取当前最新母包的版本号（用于重签 OTA manifest.plist 与前端展示）
 */
export function getCurrentMotherVersion(): string {
  if (currentMeta?.version) {
    return currentMeta.version;
  }
  if (localFallbackInfo?.version) {
    return localFallbackInfo.version;
  }
  return config.defaultAppVersion;
}

/**
 * 获取当前服务端母包就绪状态与版本详情
 */
export function getMotherReleaseStatus(): MotherReleaseStatus {
  const ipaPath = getActiveMotherIpaPath();
  let fileExists = false;
  let actualSize: number | null = null;

  try {
    const stat = fsSync.statSync(ipaPath);
    if (stat.isFile() && stat.size > 0) {
      fileExists = true;
      actualSize = stat.size;
      if (!currentMeta && (!localFallbackInfo || localFallbackInfo.mtimeMs !== stat.mtimeMs)) {
        const inspected = inspectAndVerifyIpaArchive(ipaPath);
        localFallbackInfo = {
          version: inspected.bundleVersion || config.defaultAppVersion,
          fileSize: stat.size,
          mtimeMs: stat.mtimeMs,
        };
      }
    }
  } catch {
    fileExists = false;
  }

  if (fileExists && currentMeta) {
    return {
      ready: true,
      version: currentMeta.version,
      tagName: currentMeta.tagName,
      releaseName: currentMeta.releaseName || currentMeta.tagName,
      publishedAt: currentMeta.publishedAt || null,
      fileSize: actualSize ?? currentMeta.fileSize,
      source: 'github',
      autoSyncEnabled: config.githubAutoSync,
      syncing: Boolean(syncInFlight),
      repo: currentMeta.repo || config.githubRepo,
      htmlUrl: currentMeta.htmlUrl || `https://github.com/${config.githubRepo}/releases/latest`,
      lastCheckedAt: lastCheckedAtIso,
      lastSyncedAt: currentMeta.syncedAt,
      lastSyncError: lastSyncErrorMsg,
    };
  }

  if (fileExists) {
    const ver = localFallbackInfo?.version || config.defaultAppVersion;
    return {
      ready: true,
      version: ver,
      tagName: `v${ver}`,
      releaseName: `本地母包 v${ver}`,
      publishedAt: null,
      fileSize: actualSize,
      source: 'local',
      autoSyncEnabled: config.githubAutoSync,
      syncing: Boolean(syncInFlight),
      repo: config.githubRepo,
      htmlUrl: config.githubRepo ? `https://github.com/${config.githubRepo}/releases` : null,
      lastCheckedAt: lastCheckedAtIso,
      lastSyncedAt: null,
      lastSyncError: lastSyncErrorMsg,
    };
  }

  return {
    ready: false,
    version: config.defaultAppVersion,
    tagName: `v${config.defaultAppVersion}`,
    releaseName: null,
    publishedAt: null,
    fileSize: null,
    source: 'none',
    autoSyncEnabled: config.githubAutoSync,
    syncing: Boolean(syncInFlight),
    repo: config.githubRepo,
    htmlUrl: config.githubRepo ? `https://github.com/${config.githubRepo}/releases` : null,
    lastCheckedAt: lastCheckedAtIso,
    lastSyncedAt: null,
    lastSyncError: lastSyncErrorMsg,
  };
}

/**
 * 单次尝试流式下载 GitHub Release IPA 附件至临时文件，内置总超时与数据流停滞看门狗（Stall Watchdog）
 */
async function attemptSingleAssetDownload(
  asset: GitHubReleaseAssetPayload,
  tempFilePath: string
): Promise<{ size: number; sha256: string }> {
  const controller = new AbortController();
  const totalTimeout = setTimeout(() => controller.abort(new Error('下载总时长超时')), config.githubDownloadTimeoutMs);

  // 若连续 20 秒未收到任何数据分片（常见于跨境 TCP 半开僵死连接），立即中断以触发重试
  const STALL_TIMEOUT_MS = 20_000;
  let stallTimer: NodeJS.Timeout | null = setTimeout(
    () => controller.abort(new Error('下载数据流停滞超时')),
    STALL_TIMEOUT_MS
  );
  const resetStallWatchdog = (): void => {
    if (stallTimer) {
      stallTimer.refresh();
    }
  };

  let downloadUrl = asset.browser_download_url;
  if (config.githubToken) {
    downloadUrl = asset.url;
  } else if (config.githubDownloadProxyPrefix) {
    downloadUrl = `${config.githubDownloadProxyPrefix}/${asset.browser_download_url}`;
  }

  const headers: Record<string, string> = {
    'User-Agent': 'SwiftSigner-Web-ReleaseSync/1.0',
    Accept: config.githubToken ? 'application/octet-stream' : '*/*',
  };
  if (config.githubToken) {
    headers.Authorization = `Bearer ${config.githubToken}`;
  }

  try {
    const resp = await fetch(downloadUrl, {
      method: 'GET',
      headers,
      redirect: 'follow',
      signal: controller.signal,
    });

    resetStallWatchdog();

    if (!resp.ok || !resp.body) {
      throw new Error(`下载 Release 附件失败 (HTTP ${resp.status})`);
    }

    const hash = crypto.createHash('sha256');
    let totalBytes = 0;

    const maxBytes = config.maxMotherIpaSizeBytes;
    const meterStream = new Transform({
      transform(chunk: Buffer, _encoding, callback) {
        resetStallWatchdog();
        totalBytes += chunk.length;
        if (totalBytes > maxBytes) {
          callback(new Error(`远端 IPA 体积超过安全上限 (${Math.floor(maxBytes / 1024 / 1024)} MB)`));
          return;
        }
        hash.update(chunk);
        callback(null, chunk);
      },
    });

    const writeStream = fsSync.createWriteStream(tempFilePath, { mode: 0o644 });
    const nodeReadable = Readable.fromWeb(resp.body as unknown as WebReadableStream);
    await pipeline(nodeReadable, meterStream, writeStream, { signal: controller.signal });

    if (totalBytes <= 0) {
      throw new Error('下载到的 IPA 附件为空文件');
    }

    if (asset.size > 0 && totalBytes !== asset.size) {
      throw new Error(`下载体积不完整：预期 ${asset.size} 字节，实际接收 ${totalBytes} 字节`);
    }

    const computedSha256 = hash.digest('hex');
    if (typeof asset.digest === 'string' && asset.digest.toLowerCase().startsWith('sha256:')) {
      const expectedSha256 = asset.digest.slice('sha256:'.length).trim().toLowerCase();
      if (expectedSha256 && computedSha256 !== expectedSha256) {
        throw new Error('下载附件 SHA-256 完整性校验不匹配，已拒绝替换');
      }
    }

    return {
      size: totalBytes,
      sha256: computedSha256,
    };
  } finally {
    clearTimeout(totalTimeout);
    if (stallTimer) {
      clearTimeout(stallTimer);
      stallTimer = null;
    }
  }
}

/**
 * 带自动退避重试的 Release 附件下载器（最多尝试 3 次，自动清理半成品文件）
 */
async function downloadReleaseAssetToTempFile(
  asset: GitHubReleaseAssetPayload,
  tempFilePath: string
): Promise<{ size: number; sha256: string }> {
  const maxAttempts = 3;
  let lastErr: unknown;

  for (let attempt = 1; attempt <= maxAttempts; attempt += 1) {
    try {
      return await attemptSingleAssetDownload(asset, tempFilePath);
    } catch (err) {
      lastErr = err;
      await fs.rm(tempFilePath, { force: true }).catch(() => undefined);
      if (attempt < maxAttempts) {
        const delayMs = attempt * 1500;
        console.warn(
          `[ReleaseSync] 第 ${attempt}/${maxAttempts} 次下载未完成 (${
            err instanceof Error ? err.message : '网络波动'
          })，${delayMs}ms 后自动重试...`
        );
        await new Promise((r) => setTimeout(r, delayMs));
      }
    }
  }

  throw lastErr instanceof Error ? lastErr : new Error('多次重试下载 Release 附件均失败');
}

/**
 * 内部单次同步核心流程：查询 GitHub Latest Release -> 对比本地版本 -> 下载校验 -> 原子替换并清理旧包
 */
async function performGitHubReleaseSync(options?: { forceCheck?: boolean }): Promise<SyncExecutionResult> {
  const repo = config.githubRepo;
  if (!REPO_SLUG_REGEX.test(repo)) {
    lastSyncErrorMsg = 'GITHUB_REPO 格式无效，应为 owner/repo';
    return {
      updated: false,
      previousVersion: currentMeta?.version ?? null,
      status: getMotherReleaseStatus(),
    };
  }

  const { ipaPath: targetIpaPath, metaPath: targetMetaPath, dirPath: targetDir } =
    await ensureWritableStorageLocation();

  const existingStat = await fs.stat(targetIpaPath).catch(() => null);
  const localFileValid = Boolean(
    existingStat &&
      existingStat.isFile() &&
      existingStat.size > 0 &&
      (!currentMeta || existingStat.size === currentMeta.fileSize)
  );

  const apiHeaders: Record<string, string> = {
    Accept: 'application/vnd.github+json',
    'X-GitHub-Api-Version': '2022-11-28',
    'User-Agent': 'SwiftSigner-Web-ReleaseSync/1.0',
  };
  if (config.githubToken) {
    apiHeaders.Authorization = `Bearer ${config.githubToken}`;
  }
  if (cachedEtag && localFileValid && !options?.forceCheck) {
    apiHeaders['If-None-Match'] = cachedEtag;
  }

  const apiController = new AbortController();
  const apiTimeout = setTimeout(() => apiController.abort(), 20_000);

  let releaseData: GitHubReleasePayload;
  try {
    const apiUrl = `https://api.github.com/repos/${repo}/releases/latest`;
    const resp = await fetch(apiUrl, {
      method: 'GET',
      headers: apiHeaders,
      signal: apiController.signal,
    });

    lastCheckedAtIso = new Date().toISOString();

    if (resp.status === 304 && localFileValid) {
      lastSyncErrorMsg = null;
      return {
        updated: false,
        previousVersion: currentMeta?.version ?? null,
        status: getMotherReleaseStatus(),
      };
    }

    if (resp.status === 404) {
      lastSyncErrorMsg = `GitHub 仓库 ${repo} 暂无已发布的正式 Release`;
      return {
        updated: false,
        previousVersion: currentMeta?.version ?? null,
        status: getMotherReleaseStatus(),
      };
    }

    if (!resp.ok) {
      throw new Error(`查询 GitHub Release API 失败 (HTTP ${resp.status})`);
    }

    const newEtag = resp.headers.get('etag');
    if (newEtag) {
      cachedEtag = newEtag;
    }

    releaseData = (await resp.json()) as GitHubReleasePayload;
  } finally {
    clearTimeout(apiTimeout);
  }

  if (!releaseData || releaseData.draft || !releaseData.tag_name) {
    lastSyncErrorMsg = '远端最新 Release 处于草稿状态或缺少版本标签';
    return {
      updated: false,
      previousVersion: currentMeta?.version ?? null,
      status: getMotherReleaseStatus(),
    };
  }

  const uploadedIpaAssets = (releaseData.assets || []).filter(
    (item) =>
      item &&
      item.state === 'uploaded' &&
      typeof item.name === 'string' &&
      item.name.toLowerCase().endsWith('.ipa')
  );

  if (uploadedIpaAssets.length === 0) {
    lastSyncErrorMsg = `Release ${releaseData.tag_name} 尚未挂载已上传完成的 .ipa 附件（可能正在构建上传中）`;
    return {
      updated: false,
      previousVersion: currentMeta?.version ?? null,
      status: getMotherReleaseStatus(),
    };
  }

  const preferredNameLower = config.githubAssetName.toLowerCase();
  const targetAsset =
    uploadedIpaAssets.find((item) => item.name.toLowerCase() === preferredNameLower) || uploadedIpaAssets[0];

  const { version: tagCleanVersion, tagName: normalizedTag } = normalizeVersionFromTag(releaseData.tag_name);

  const isAlreadyUpToDate =
    localFileValid &&
    currentMeta !== null &&
    currentMeta.repo === repo &&
    currentMeta.rawTagName === releaseData.tag_name &&
    currentMeta.assetId === targetAsset.id &&
    currentMeta.assetUpdatedAt === targetAsset.updated_at;

  if (isAlreadyUpToDate) {
    lastSyncErrorMsg = null;
    // 确保目录内无任何历史残留文件
    await purgeObsoleteIpaFiles(targetDir, path.basename(targetIpaPath));
    return {
      updated: false,
      previousVersion: currentMeta?.version ?? null,
      status: getMotherReleaseStatus(),
    };
  }

  const prevVersion = currentMeta?.version ?? localFallbackInfo?.version ?? null;
  console.log(
    `[ReleaseSync] 发现 GitHub Release 最新母包 ${normalizedTag} (${targetAsset.name}, ${(
      targetAsset.size /
      1024 /
      1024
    ).toFixed(2)} MB)${prevVersion ? `，准备替换旧版本 v${prevVersion}` : '，开始首次拉取'}...`
  );

  const tempFilePath = path.join(targetDir, `.mother.ipa.downloading.${crypto.randomUUID()}`);

  try {
    const { size: downloadedBytes, sha256 } = await downloadReleaseAssetToTempFile(targetAsset, tempFilePath);

    const archiveCheck = inspectAndVerifyIpaArchive(tempFilePath);
    if (!archiveCheck.valid) {
      throw new Error('下载的 .ipa 内部未找到有效的 Payload/*.app 应用包目录');
    }

    // 优先采用 Release 标签提取的语义化版本号（如 1.0.2），若标签为空则回退 Info.plist 版本
    const finalVersion = tagCleanVersion || archiveCheck.bundleVersion || config.defaultAppVersion;

    // POSIX 原子重命名覆盖旧版 mother.ipa（不中断正在读取旧 inode 的并发重签任务）
    await fs.rename(tempFilePath, targetIpaPath);

    const nextMeta: MotherReleaseMeta = {
      version: finalVersion,
      tagName: `v${finalVersion}`,
      rawTagName: releaseData.tag_name,
      releaseId: releaseData.id,
      releaseName: (releaseData.name || '').trim() || `翎签 v${finalVersion}`,
      assetId: targetAsset.id,
      assetName: targetAsset.name,
      assetUpdatedAt: targetAsset.updated_at,
      publishedAt: releaseData.published_at || releaseData.updated_at || new Date().toISOString(),
      fileSize: downloadedBytes,
      sha256,
      htmlUrl: releaseData.html_url || `https://github.com/${repo}/releases/tag/${encodeURIComponent(releaseData.tag_name)}`,
      repo,
      syncedAt: new Date().toISOString(),
    };

    await fs.writeFile(targetMetaPath, JSON.stringify(nextMeta, null, 2), 'utf8');

    activeIpaPath = targetIpaPath;
    activeMetaPath = targetMetaPath;
    currentMeta = nextMeta;
    localFallbackInfo = null;
    lastSyncErrorMsg = null;

    // 彻底删除同目录下任何旧版本 .ipa 或残留临时文件，只留当前最新版本
    await purgeObsoleteIpaFiles(targetDir, path.basename(targetIpaPath));

    console.log(
      `[ReleaseSync] 母包自动更新完成: ${ prevVersion ? `v${prevVersion} -> ` : '' }v${finalVersion} (SHA256: ${sha256.slice(0, 12)}...)`
    );

    return {
      updated: true,
      previousVersion: prevVersion,
      status: getMotherReleaseStatus(),
    };
  } catch (err) {
    await fs.rm(tempFilePath, { force: true }).catch(() => undefined);
    throw err;
  }
}

/**
 * 触发一次 GitHub Release 最新版本同步（内置单飞互斥锁，防止并发重复下载）
 */
export async function syncLatestReleaseFromGitHub(options?: { forceCheck?: boolean }): Promise<SyncExecutionResult> {
  if (syncInFlight) {
    return syncInFlight;
  }

  syncInFlight = (async () => {
    try {
      return await performGitHubReleaseSync(options);
    } catch (err) {
      const msg = err instanceof Error ? err.message : '未知网络异常';
      lastSyncErrorMsg = msg;
      console.warn(`[ReleaseSync] 自动同步 GitHub Release 母包失败: ${msg}`);
      return {
        updated: false,
        previousVersion: currentMeta?.version ?? null,
        status: getMotherReleaseStatus(),
      };
    } finally {
      syncInFlight = null;
    }
  })();

  return syncInFlight;
}

/**
 * 确保在重签或直接下载前母包已就绪；若本地尚无母包且开启了自动同步，则现场等待拉取一次
 */
export async function ensureLatestMotherIpaReady(): Promise<{ ipaPath: string; version: string }> {
  const initialPath = getActiveMotherIpaPath();
  if (fsSync.existsSync(initialPath)) {
    return {
      ipaPath: initialPath,
      version: getCurrentMotherVersion(),
    };
  }

  if (config.githubAutoSync) {
    await syncLatestReleaseFromGitHub({ forceCheck: true });
  }

  const afterSyncPath = getActiveMotherIpaPath();
  return {
    ipaPath: afterSyncPath,
    version: getCurrentMotherVersion(),
  };
}

/**
 * 初始化母包同步引擎：加载本地状态、触发首次云端同步并启动后台定时轮询器
 */
export async function initMotherReleaseSync(): Promise<NodeJS.Timeout | null> {
  await loadLocalState();

  if (!config.githubAutoSync) {
    console.log('[ReleaseSync] 已通过 GITHUB_AUTO_SYNC=false 关闭自动同步，仅使用本地母包。');
    return null;
  }

  // 启动时异步发起首次版本检查与拉取（不阻塞 HTTP 端口监听）
  void syncLatestReleaseFromGitHub();

  const timer = setInterval(() => {
    void syncLatestReleaseFromGitHub();
  }, config.githubSyncIntervalMs);
  timer.unref();

  console.log(
    `[ReleaseSync] 已启用 GitHub Release 自动巡检 (${config.githubRepo}，每 ${Math.floor(
      config.githubSyncIntervalMs / 1000
    )} 秒检测并自动替换最新母包)`
  );

  return timer;
}
