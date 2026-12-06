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
  const title = escapeXml(meta.title.trim() || 'SwiftSigner');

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
 * 组装苹果系统 Safari 识别的 itms-services:// 协议安装地址
 */
export function buildItmsServicesUrl(manifestUrl: string): string {
  return `itms-services://?action=download-manifest&url=${encodeURIComponent(manifestUrl)}`;
}
