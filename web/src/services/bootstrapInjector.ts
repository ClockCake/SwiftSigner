import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';
import AdmZip from 'adm-zip';
import plist from 'plist';

export interface BootstrapInjectOptions {
  motherIpaPath: string;
  stageDir: string;
  p12Path: string;
  provisionPath: string;
  password: string;
  customName?: string;
  relayServerUrl: string;
  relayAppSecret?: string;
}

/**
 * 将未签名母包解压至隔离临时目录，并在 Payload/*.app/EmbeddedBootstrapCert/ 中写入 AES-256-GCM 封装的预置证书包
 * 随后交给 zsign 统一计算 CodeResources 签名并重新打包为 IPA，使客户端安装后首次打开即可免导入直接使用该证书
 */
export async function prepareMotherStageWithEmbeddedCert(opts: BootstrapInjectOptions): Promise<string> {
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

  // 确保主 Mach-O 可执行文件具备 0o755 可执行位（防止跨平台解压丢失权限导致真机启动闪退）
  await ensureMainExecutablePermissions(appBundleDir);

  // 创建预置证书资源目录（zsign 签名时会自动将其纳入 _CodeSignature/CodeResources 完整性树）
  const embedDir = path.join(appBundleDir, 'EmbeddedBootstrapCert');
  await fs.mkdir(embedDir, { recursive: true });

  await fs.copyFile(opts.p12Path, path.join(embedDir, 'bootstrap.p12'));
  await fs.copyFile(opts.provisionPath, path.join(embedDir, 'bootstrap.mobileprovision'));

  // 使用一次性 AES-256-GCM 密钥封装证书密码与自有后端中转密钥，供 iOS 端 CryptoKit 解密转存 Keychain
  const key = crypto.randomBytes(32);
  const iv = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv('aes-256-gcm', key, iv);

  const secretPlain = JSON.stringify({
    password: opts.password,
    relayAppSecret: opts.relayAppSecret || undefined,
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
  return opts.stageDir;
}

/**
 * 校验并恢复 .app 主二进制与 Frameworks 动态库的 0o755 可执行权限
 */
async function ensureMainExecutablePermissions(appBundleDir: string): Promise<void> {
  const infoPlistPath = path.join(appBundleDir, 'Info.plist');
  try {
    const raw = await fs.readFile(infoPlistPath, 'utf8');
    if (raw.includes('<plist')) {
      const parsed = plist.parse(raw) as Record<string, unknown>;
      const exeName = typeof parsed.CFBundleExecutable === 'string' ? parsed.CFBundleExecutable : '';
      if (exeName) {
        await fs.chmod(path.join(appBundleDir, exeName), 0o755).catch(() => undefined);
      }
    }
  } catch {
    // 若 Info.plist 为二进制格式，兜底将根目录无扩展名文件赋予可执行权限
    const files = await fs.readdir(appBundleDir, { withFileTypes: true }).catch(() => []);
    for (const f of files) {
      if (f.isFile() && !path.extname(f.name)) {
        await fs.chmod(path.join(appBundleDir, f.name), 0o755).catch(() => undefined);
      }
    }
  }
}
