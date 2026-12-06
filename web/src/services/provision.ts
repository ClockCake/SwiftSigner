import fs from 'node:fs/promises';
import plist from 'plist';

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
  explicitBundleId: string | null;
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
export async function parseAndValidateProvision(filePath: string): Promise<ParsedProvision> {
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
  const entitlements =
    parsed.Entitlements && typeof parsed.Entitlements === 'object'
      ? (parsed.Entitlements as Record<string, unknown>)
      : {};
  const applicationIdentifier =
    typeof entitlements['application-identifier'] === 'string'
      ? (entitlements['application-identifier'] as string).trim()
      : '*';

  const isWildcard = applicationIdentifier === '*' || applicationIdentifier.endsWith('.*');
  let explicitBundleId: string | null = null;

  if (!isWildcard && applicationIdentifier.length > 0) {
    if (teamId && applicationIdentifier.startsWith(`${teamId}.`)) {
      explicitBundleId = applicationIdentifier.slice(teamId.length + 1);
    } else {
      const dotIdx = applicationIdentifier.indexOf('.');
      explicitBundleId = dotIdx >= 0 ? applicationIdentifier.slice(dotIdx + 1) : applicationIdentifier;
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
    explicitBundleId,
    creationDate,
    expirationDate,
    remainingDays,
    provisionedDeviceCount: devices,
  };
}
