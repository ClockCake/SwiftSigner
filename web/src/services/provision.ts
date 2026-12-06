import fs from 'node:fs/promises';
import plist, { type PlistObject } from 'plist';

/**
 * 服务端解析后的 .mobileprovision 关键信息
 */
export interface ParsedProvision {
  name: string;
  teamName: string;
  teamId: string;
  uuid: string;
  applicationIdentifier: string;
  isWildcard: boolean;
  bundleId: string;
  signingEntitlements?: PlistObject;
  creationDate: Date;
  expirationDate: Date;
  remainingDays: number;
  provisionedDeviceCount: number;
}

/**
 * 描述文件业务校验异常
 */
export class ProvisionValidationError extends Error {
  public readonly statusCode: number;

  constructor(message: string, statusCode = 400) {
    super(message);
    this.name = 'ProvisionValidationError';
    this.statusCode = statusCode;
  }
}

/**
 * 从 .mobileprovision CMS 容器中提取内嵌 XML Plist 并校验有效期与 App ID
 */
export async function parseAndValidateProvision(filePath: string, defaultBundleId: string): Promise<ParsedProvision> {
  const buffer = await fs.readFile(filePath);
  const startMarker = Buffer.from('<plist', 'utf8');
  const endMarker = Buffer.from('</plist>', 'utf8');

  const startIndex = buffer.indexOf(startMarker);
  const endIndex = startIndex >= 0 ? buffer.indexOf(endMarker, startIndex) : -1;

  if (startIndex < 0 || endIndex < 0) {
    throw new ProvisionValidationError('无法识别 .mobileprovision 描述文件，文件可能已损坏或格式不正确。');
  }

  const xmlString = buffer.subarray(startIndex, endIndex + endMarker.length).toString('utf8');

  let parsed: Record<string, unknown>;
  try {
    const raw = plist.parse(xmlString);
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
      throw new Error('Root plist node is not a dictionary');
    }
    parsed = raw as Record<string, unknown>;
  } catch {
    throw new ProvisionValidationError('解析描述文件内部 Plist 数据失败。');
  }

  const name = typeof parsed.Name === 'string' ? parsed.Name : '未命名描述文件';
  const teamName = typeof parsed.TeamName === 'string' ? parsed.TeamName : '未知开发团队';

  const teamIds = Array.isArray(parsed.TeamIdentifier) ? (parsed.TeamIdentifier as string[]) : [];
  const appIdPrefixes = Array.isArray(parsed.ApplicationIdentifierPrefix)
    ? (parsed.ApplicationIdentifierPrefix as string[])
    : [];
  const teamId = teamIds[0] || appIdPrefixes[0] || '';

  const uuid = typeof parsed.UUID === 'string' ? parsed.UUID : '';
  const creationDate = parsed.CreationDate instanceof Date ? parsed.CreationDate : new Date();
  const expirationDate = parsed.ExpirationDate instanceof Date ? parsed.ExpirationDate : new Date(0);

  if (Number.isNaN(expirationDate.getTime()) || expirationDate.getTime() <= 0) {
    throw new ProvisionValidationError('描述文件中缺少有效的到期时间字段（ExpirationDate）。');
  }

  const nowMs = Date.now();
  const diffMs = expirationDate.getTime() - nowMs;
  if (diffMs <= 0) {
    const expiredStr = expirationDate.toISOString().slice(0, 10);
    throw new ProvisionValidationError(`该证书描述文件已于 ${expiredStr} 过期，请更换有效证书后再试。`);
  }

  const remainingDays = Math.max(0, Math.floor(diffMs / (24 * 3600 * 1000)));
  const entitlements: PlistObject =
    parsed.Entitlements && typeof parsed.Entitlements === 'object'
      ? (parsed.Entitlements as PlistObject)
      : {};
  const rawIdentifier = entitlements['application-identifier'];
  if (typeof rawIdentifier !== 'string' || !rawIdentifier.trim()) {
    throw new ProvisionValidationError('描述文件缺少 application-identifier，无法确定签名 App ID。');
  }
  const applicationIdentifier = rawIdentifier.trim();
  const separator = applicationIdentifier.indexOf('.');
  const bundlePattern = applicationIdentifier.slice(separator + 1);
  const isWildcard = applicationIdentifier === '*' || applicationIdentifier.endsWith('.*');
  const bundleId = isWildcard ? defaultBundleId : bundlePattern;
  let signingEntitlements: PlistObject | undefined;

  if (isWildcard) {
    // 旧描述文件的 App ID 前缀可能与 TeamIdentifier 不同。
    const prefix = separator < 0 ? appIdPrefixes[0] : applicationIdentifier.slice(0, separator);
    if (!prefix) {
      throw new ProvisionValidationError('通配符描述文件缺少 App ID 前缀。');
    }
    if (!bundleId || bundleId.includes('*') || !bundleId.startsWith(bundlePattern.slice(0, -1))) {
      throw new ProvisionValidationError(`服务器配置的 DEFAULT_BUNDLE_ID「${bundleId}」须为符合「${bundlePattern}」的具体包名。`);
    }
    const appId = `${prefix}.${bundleId}`;
    signingEntitlements = { ...entitlements, 'application-identifier': appId };
    const groups = entitlements['keychain-access-groups'];
    if (Array.isArray(groups)) {
      const concreteGroups = new Set<string>();
      for (const group of groups) {
        if (typeof group !== 'string') continue;
        if (!group.endsWith('*')) {
          concreteGroups.add(group);
        } else if (appId.startsWith(group.slice(0, -1))) {
          concreteGroups.add(appId);
        }
      }
      signingEntitlements['keychain-access-groups'] = [...concreteGroups];
    }
  }

  const devices = Array.isArray(parsed.ProvisionedDevices) ? parsed.ProvisionedDevices.length : 0;

  return {
    name,
    teamName,
    teamId,
    uuid,
    applicationIdentifier,
    isWildcard,
    bundleId,
    signingEntitlements,
    creationDate,
    expirationDate,
    remainingDays,
    provisionedDeviceCount: devices,
  };
}
