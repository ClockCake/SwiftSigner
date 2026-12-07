/**
 * 动态生成符合苹果 iOS OTA 安装规范的 manifest.plist
 */
export interface ManifestMetadata {
  ipaUrl: string;
  bundleId: string;
  version: string;
  title: string;
}

/**
 * 客户端免上传本地回环安装清单参数载荷
 */
export interface LocalManifestPayload {
  bundleId: string;
  version: string;
  title: string;
  port: number;
  token: string;
}

const BASE64URL_REGEX = /^[A-Za-z0-9_-]{16,2048}$/;
const LOCAL_TOKEN_REGEX = /^[a-f0-9]{16,64}$/i;

/**
 * 对 XML 文本节点执行严格实体转义，防止特殊应用名称破坏 plist 结构或注入标签
 */
function escapeXml(raw: string): string {
  return raw
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&apos;');
}

/**
 * 构建标准 manifest.plist XML 内容
 */
export function buildManifestPlist(meta: ManifestMetadata): string {
  const ipaUrl = escapeXml(meta.ipaUrl.trim());
  const bundleId = escapeXml(meta.bundleId.trim() || 'com.swiftsigner.app');
  const version = escapeXml(meta.version.trim() || '1.0.0');
  const title = escapeXml(meta.title.trim() || '翎签');

  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>items</key>
  <array>
    <dict>
      <key>assets</key>
      <array>
        <dict>
          <key>kind</key>
          <string>software-package</string>
          <key>url</key>
          <string>${ipaUrl}</string>
        </dict>
      </array>
      <key>metadata</key>
      <dict>
        <key>bundle-identifier</key>
        <string>${bundleId}</string>
        <key>bundle-version</key>
        <string>${version}</string>
        <key>kind</key>
        <string>software</string>
        <key>title</key>
        <string>${title}</string>
      </dict>
    </dict>
  </array>
</dict>
</plist>
`;
}

/**
 * 将本地回环安装参数编码为 URL 安全的 Base64URL 字符串
 */
export function encodeLocalManifestPayload(payload: LocalManifestPayload): string {
  return Buffer.from(JSON.stringify(payload), 'utf8').toString('base64url');
}

/**
 * 解析并严格校验客户端传入的 Base64URL 本地安装载荷
 * 仅允许生成指向手机本机 127.0.0.1 回环端口的下载地址，杜绝被滥用指向外部恶意 IPA
 */
export function parseLocalManifestPayload(encoded: string): LocalManifestPayload | null {
  const trimmed = encoded.trim();
  if (!BASE64URL_REGEX.test(trimmed)) {
    return null;
  }

  let rawJson: unknown;
  try {
    const decoded = Buffer.from(trimmed, 'base64url').toString('utf8');
    rawJson = JSON.parse(decoded);
  } catch {
    return null;
  }

  if (!rawJson || typeof rawJson !== 'object') {
    return null;
  }

  const obj = rawJson as Record<string, unknown>;
  const bundleId = typeof obj.bundleId === 'string' ? obj.bundleId.trim() : '';
  const version = typeof obj.version === 'string' ? obj.version.trim() : '';
  const title = typeof obj.title === 'string' ? obj.title.trim() : '';
  const token = typeof obj.token === 'string' ? obj.token.trim().toLowerCase() : '';
  const port = typeof obj.port === 'number' ? obj.port : NaN;

  if (
    !bundleId ||
    bundleId.length > 200 ||
    !version ||
    version.length > 64 ||
    !title ||
    title.length > 120 ||
    !LOCAL_TOKEN_REGEX.test(token) ||
    !Number.isInteger(port) ||
    port < 1024 ||
    port > 65535
  ) {
    return null;
  }

  return {
    bundleId,
    version,
    title,
    port,
    token,
  };
}

/**
 * 根据校验通过的本地回环参数生成指向手机本机 127.0.0.1 的 manifest.plist
 */
export function buildLocalLoopbackManifestPlist(encodedPayload: string): string | null {
  const payload = parseLocalManifestPayload(encodedPayload);
  if (!payload) {
    return null;
  }

  const ipaUrl = `http://127.0.0.1:${payload.port}/${payload.token}/app.ipa`;
  return buildManifestPlist({
    ipaUrl,
    bundleId: payload.bundleId,
    version: payload.version,
    title: payload.title,
  });
}

/**
 * 组装苹果系统 Safari 识别的 itms-services:// 协议安装地址
 */
export function buildItmsServicesUrl(manifestUrl: string): string {
  return `itms-services://?action=download-manifest&url=${encodeURIComponent(manifestUrl)}`;
}
