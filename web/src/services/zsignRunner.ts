import { execFile } from 'node:child_process';
import fs from 'node:fs/promises';
import path from 'node:path';
import plist, { type PlistObject } from 'plist';
import { config } from '../config';

/**
 * zsign 在临时 Payload 下直接重签主应用及可选的 VPN 扩展。
 */
export interface ZSignExecOptions {
  p12Path: string;
  password: string;
  provisionPath: string;
  vpnProvisionPath?: string;
  appBundleDir: string;
  motherIpaPathForCheck: string;
  outputIpaPath: string;
  targetBundleId: string;
  signingEntitlements?: PlistObject;
  customAppName?: string;
}

/**
 * zsign 执行错误
 */
export class ZSignExecutionError extends Error {
  public readonly statusCode: number;

  constructor(message: string, statusCode = 400) {
    super(message);
    this.name = 'ZSignExecutionError';
    this.statusCode = statusCode;
  }
}

/**
 * 轻量异步并发信号量（限制同时运行的 zsign 进程数量，防止打满服务器 CPU 与内存）
 */
class AsyncSemaphore {
  private activeCount = 0;
  private readonly waitQueue: Array<() => void> = [];

  constructor(private readonly maxConcurrency: number) {}

  async acquire(): Promise<void> {
    if (this.activeCount < this.maxConcurrency) {
      this.activeCount += 1;
      return;
    }
    await new Promise<void>((resolve) => {
      this.waitQueue.push(resolve);
    });
  }

  release(): void {
    const next = this.waitQueue.shift();
    if (next) {
      next();
    } else {
      this.activeCount = Math.max(0, this.activeCount - 1);
    }
  }
}

const zsignSemaphore = new AsyncSemaphore(config.maxConcurrentZsign);

/**
 * 判断服务器是否存在未签名母包
 */
export async function ensureMotherIpaExists(motherIpaPath: string): Promise<void> {
  try {
    await fs.access(motherIpaPath);
  } catch {
    throw new ZSignExecutionError(
      '服务器尚未就绪未签名母包（自动从 GitHub Releases 拉取未完成或仓库暂无已发布的 .ipa 附件，也可手动放置 web/assets/mother.ipa）。',
      503
    );
  }
}

/**
 * 将 zsign 底层输出映射为清晰的中文错误说明（绝不回显密码或服务器敏感路径）
 */
function mapZSignErrorOutput(combinedOutput: string, errCode?: string | number | null, killed?: boolean): ZSignExecutionError {
  if (errCode === 'ENOENT') {
    return new ZSignExecutionError('服务器尚未安装 zsign 二进制工具，请联系管理员检查部署镜像。', 500);
  }
  if (killed) {
    return new ZSignExecutionError('重签名处理超时，请稍后重试。', 504);
  }
  if (/Can't load p12 or private key/i.test(combinedOutput)) {
    return new ZSignExecutionError('P12 证书密码错误或私钥无效，请重新核对证书密码。', 400);
  }
  if (/Can't find paired certificate and private key/i.test(combinedOutput)) {
    return new ZSignExecutionError('P12 证书与 .mobileprovision 描述文件不匹配，请确认两者属于同一套开发者凭据。', 400);
  }
  if (/Can't find provision file/i.test(combinedOutput) || /Can't find TeamId/i.test(combinedOutput)) {
    return new ZSignExecutionError('描述文件格式异常或缺少团队标识（TeamId）。', 400);
  }
  if (/Archive failed/i.test(combinedOutput) || /Unzip failed/i.test(combinedOutput)) {
    return new ZSignExecutionError('母包解压或重打包失败，请检查服务器母包文件是否完整。', 500);
  }
  return new ZSignExecutionError('执行 zsign 重签名失败，请检查证书密码及描述文件是否有效。', 400);
}

/**
 * 安全调用 zsign CLI 对解包后的应用进行现场重签
 */
export async function runZSignOnMotherIpa(opts: ZSignExecOptions): Promise<void> {
  await ensureMotherIpaExists(opts.motherIpaPathForCheck);

  await zsignSemaphore.acquire();
  try {
    const args: string[] = [
      '-f',
      '-k',
      opts.p12Path,
      '-p',
      opts.password,
      '-m',
      opts.provisionPath,
      '-b',
      opts.targetBundleId,
    ];

    if (opts.vpnProvisionPath) {
      // zsign 的 -e 会覆盖所有子包权限。双签只传两份显式 ID 的描述文件，各自提取权限。
      args.push('-m', opts.vpnProvisionPath);
    } else if (opts.signingEntitlements) {
      // 与本次请求上传的描述文件一起清理，也避免把权限文件打进 IPA。
      const entitlementsPath = `${opts.provisionPath}.entitlements.plist`;
      await fs.writeFile(entitlementsPath, plist.build(opts.signingEntitlements), { mode: 0o600 });
      args.push('-e', entitlementsPath);
    }

    const trimmedName = opts.customAppName?.trim();
    if (trimmedName) {
      args.push('-n', trimmedName);
    }

    args.push('-o', opts.outputIpaPath, '-z', '6', opts.appBundleDir);

    await new Promise<void>((resolve, reject) => {
      execFile(
        config.zsignBin,
        args,
        {
          timeout: config.zsignTimeoutMs,
          maxBuffer: 4 * 1024 * 1024,
          windowsHide: true,
        },
        (error, stdout, stderr) => {
          if (error) {
            const combined = `${stdout || ''}\n${stderr || ''}`;
            const code = (error as NodeJS.ErrnoException).code ?? null;
            const killed = Boolean((error as { killed?: boolean }).killed);
            reject(mapZSignErrorOutput(combined, code, killed));
            return;
          }
          resolve();
        }
      );
    });

    const stat = await fs.stat(opts.outputIpaPath).catch(() => null);
    if (!stat || stat.size === 0) {
      throw new ZSignExecutionError('签名未生成有效的 IPA 文件，请核对证书与密码是否正确。', 500);
    }
    if (opts.vpnProvisionPath) {
      // 老版本 CLI 可能忽略重复的 -m，避免向用户分发签名不匹配的 IPA。
      const extension = path.join(opts.appBundleDir, 'PlugIns', 'PlumeTunnel.appex');
      for (const [dir, profile] of [[opts.appBundleDir, opts.provisionPath], [extension, opts.vpnProvisionPath]]) {
        const embedded = await fs.readFile(path.join(dir, 'embedded.mobileprovision')).catch(() => null);
        if (!embedded?.equals(await fs.readFile(profile))) {
          throw new ZSignExecutionError('主应用或 VPN 扩展的签名描述文件不匹配，请检查服务器的 zsign 多描述文件支持。', 500);
        }
      }
    }
  } finally {
    zsignSemaphore.release();
  }
}
