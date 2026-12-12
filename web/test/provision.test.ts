import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { test, type TestContext } from 'node:test';
import plist from 'plist';
import { parseAndValidateProvision, tunnelEntitlementsForProfile, validateTunnelCertificate } from '../src/services/provision';

const appIdPrefix = 'LEGACY1234';
const teamId = 'TEAM123456';

async function writeProfile(t: TestContext, bundlePattern: string, networkExtensions: string[] = []) {
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), 'swift-signer-profile-'));
  t.after(() => fs.rm(directory, { recursive: true, force: true }));
  const file = path.join(directory, 'test.mobileprovision');
  await fs.writeFile(file, plist.build({
    ExpirationDate: new Date(Date.now() + 86_400_000),
    ApplicationIdentifierPrefix: [appIdPrefix],
    TeamIdentifier: [teamId],
    DeveloperCertificates: [Buffer.from('test-cert')],
    Entitlements: {
      ...(networkExtensions.length ? { 'com.apple.developer.networking.networkextension': networkExtensions } : {}),
      'application-identifier': `${appIdPrefix}.${bundlePattern}`,
      'com.apple.developer.team-identifier': teamId,
      'keychain-access-groups': [`${appIdPrefix}.*`, `${appIdPrefix}.shared`],
      'get-task-allow': false,
    },
  }));
  return file;
}

test('通配符使用实际 Bundle ID 和描述文件的 App ID 前缀', async (t) => {
  const file = await writeProfile(t, '*');
  const profile = await parseAndValidateProvision(file, 'com.swiftsigner.app');
  assert.equal(profile.bundleId, 'com.swiftsigner.app');
  assert.equal(profile.signingEntitlements?.['application-identifier'], 'LEGACY1234.com.swiftsigner.app');
  assert.equal(profile.signingEntitlements?.['com.apple.developer.team-identifier'], teamId);
  assert.deepEqual(profile.signingEntitlements?.['keychain-access-groups'], [
    'LEGACY1234.com.swiftsigner.app', 'LEGACY1234.shared',
  ]);
  assert.equal(profile.signingEntitlements?.['get-task-allow'], false);
  assert.equal(tunnelEntitlementsForProfile(profile), undefined);
});

test('限定范围的通配符仅接受授权命名空间内的 Bundle ID', async (t) => {
  const file = await writeProfile(t, 'com.example.*');
  const profile = await parseAndValidateProvision(file, 'com.example.signer');
  assert.equal(profile.signingEntitlements?.['application-identifier'], 'LEGACY1234.com.example.signer');
  await assert.rejects(parseAndValidateProvision(file, 'com.exampleother.signer'), {
    name: 'ProvisionValidationError',
    statusCode: 400,
  });
});

test('显式 App ID 沿用描述文件指定的包名和签名权限', async (t) => {
  const file = await writeProfile(t, 'org.example.explicit');
  const profile = await parseAndValidateProvision(file, 'com.swiftsigner.app');
  assert.equal(profile.bundleId, 'org.example.explicit');
  assert.equal(profile.signingEntitlements, undefined);
});

test('仅有其他网络扩展权限或仅授权显式 App ID 时，只签主应用', async (t) => {
  const id = 'org.example.app';
  const other = await parseAndValidateProvision(await writeProfile(t, '*', ['dns-proxy']), id);
  const explicit = await parseAndValidateProvision(await writeProfile(t, id, ['packet-tunnel-provider']), id);
  assert.equal(tunnelEntitlementsForProfile(other), undefined);
  assert.equal(tunnelEntitlementsForProfile(explicit), undefined);
});

test('单份授权通配符为主包和扩展分别展开具体 ID、权限和钥匙串', async (t) => {
  const networkKey = 'com.apple.developer.networking.networkextension';
  const id = 'org.example.app';
  for (const pattern of ['*', 'org.example.*']) {
    const file = await writeProfile(t, pattern, ['dns-proxy', 'packet-tunnel-provider']);
    const app = await parseAndValidateProvision(file, id);
    const pair = tunnelEntitlementsForProfile(app);
    assert.ok(pair);
    const concrete = `${appIdPrefix}.${id}`;
    assert.equal(pair.app['application-identifier'], concrete);
    assert.deepEqual(pair.app['keychain-access-groups'], [concrete, `${appIdPrefix}.shared`]);
    assert.deepEqual(pair.app[networkKey], ['packet-tunnel-provider']);
    assert.deepEqual(pair.extension, {
      'application-identifier': `${concrete}.PlumeTunnel`,
      'com.apple.developer.team-identifier': teamId,
      'keychain-access-groups': [`${concrete}.PlumeTunnel`],
      [networkKey]: ['packet-tunnel-provider'],
    });
    assert.equal(app.entitlements['application-identifier'], `${appIdPrefix}.${pattern}`);
  }
});

test('内置 VPN 校验同一份描述文件授权的 P12 证书和有效期', async (t) => {
  const file = await writeProfile(t, '*', ['packet-tunnel-provider']);
  const app = await parseAndValidateProvision(file, 'org.example.app');
  const cert = {
    raw: Buffer.from('test-cert'),
    validFrom: new Date(Date.now() - 86_400_000).toISOString(),
    validTo: new Date(Date.now() + 86_400_000).toISOString(),
  };
  validateTunnelCertificate(app, cert);
  assert.throws(() => validateTunnelCertificate(app, { ...cert, raw: Buffer.from('wrong') }), /未授权/);
  assert.throws(() => validateTunnelCertificate(app, { ...cert, validTo: cert.validFrom }), /已过期/);
});
