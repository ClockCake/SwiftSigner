import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';
import AdmZip from 'adm-zip';
import plist from 'plist';
import { ZSignExecutionError } from './zsignRunner';

export interface MotherStageOptions {
  motherIpaPath: string;
  stageDir: string;
  includeTunnel: boolean;
  embedCert: boolean;
  p12Path: string;
  provisionPath: string;
  password: string;
  customName?: string;
  relayServerUrl: string;
}

/**
 * 母包的可选扩展位于 Payload 外。签名前按需装入 PlugIns，交给 zsign 一起封装。
 */
export async function prepareMotherStage(opts: MotherStageOptions): Promise<string> {
  await fs.mkdir(opts.stageDir, { recursive: true });

  const zip = new AdmZip(opts.motherIpaPath);
  // 保留原始 Unix 文件权限解压
  zip.extractAllTo(opts.stageDir, true, true);

  const payloadDir = path.join(opts.stageDir, 'Payload');
  const entries = await fs.readdir(payloadDir, { withFileTypes: true }).catch(() => []);
  const appEntry = entries.find((item) => item.isDirectory() && item.name.toLowerCase().endsWith('.app'));

  if (!appEntry) {
    throw new Error('母包结构异常：未找到 Payload/*.app 应用目录。');
  }

  const appBundleDir = path.join(payloadDir, appEntry.name);

  await ensureMainExecutablePermissions(appBundleDir);
  const archive = path.join(opts.stageDir, 'PlumeTunnel.zip');
  if (opts.includeTunnel) {
    const pluginsDir = path.join(appBundleDir, 'PlugIns');
    try {
      new AdmZip(archive).extractAllTo(pluginsDir, true, true);
      const extension = path.join(pluginsDir, 'PlumeTunnel.appex');
      const info = plist.parse(await fs.readFile(path.join(extension, 'Info.plist'), 'utf8'));
      if (!info || typeof info !== 'object' || !('CFBundleIdentifier' in info)
          || info.CFBundleIdentifier !== 'com.swiftsigner.app.PlumeTunnel') {
        throw new Error('Invalid extension bundle');
      }
      await fs.chmod(path.join(extension, 'PlumeTunnel'), 0o755);
    } catch {
      throw new ZSignExecutionError('当前母包缺少有效的内置 VPN 扩展，请先同步新版母包。', 503);
    }
  }
  await fs.rm(archive, { force: true });
  if (!opts.embedCert) return appBundleDir;

  // 创建预置证书资源目录（zsign 签名时会自动将其纳入 _CodeSignature/CodeResources 完整性树）
  const embedDir = path.join(appBundleDir, 'EmbeddedBootstrapCert');
  await fs.mkdir(embedDir, { recursive: true });

  await fs.copyFile(opts.p12Path, path.join(embedDir, 'bootstrap.p12'));
  await fs.copyFile(opts.provisionPath, path.join(embedDir, 'bootstrap.mobileprovision'));

  // 使用一次性 AES-256-GCM 密钥封装证书密码，供 iOS 端 CryptoKit 解密转存 Keychain
  const key = crypto.randomBytes(32);
  const iv = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv('aes-256-gcm', key, iv);

  const secretPlain = JSON.stringify({
    password: opts.password,
  });

  const encrypted = Buffer.concat([cipher.update(secretPlain, 'utf8'), cipher.final()]);
  const authTag = cipher.getAuthTag();

  const manifestJson = {
    version: 1,
    customName: opts.customName || undefined,
    relayServerUrl: opts.relayServerUrl,
    k: key.toString('base64'),
    iv: iv.toString('base64'),
    tag: authTag.toString('base64'),
    ct: encrypted.toString('base64'),
  };

  await fs.writeFile(path.join(embedDir, 'bootstrap.json'), JSON.stringify(manifestJson), 'utf8');
  return appBundleDir;
}

/**
 * 恢复主可执行文件权限，二进制 Info.plist 使用母包默认的同名可执行文件。
 */
async function ensureMainExecutablePermissions(appBundleDir: string): Promise<void> {
  const infoPlistPath = path.join(appBundleDir, 'Info.plist');
  const raw = await fs.readFile(infoPlistPath, 'utf8');
  let executable = path.basename(appBundleDir, '.app');
  if (raw.includes('<plist')) {
    const info = plist.parse(raw) as Record<string, unknown>;
    if (typeof info.CFBundleExecutable === 'string') executable = path.basename(info.CFBundleExecutable);
  }
  await fs.chmod(path.join(appBundleDir, executable), 0o755);
}
