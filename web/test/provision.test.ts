import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { test, type TestContext } from 'node:test';
import plist from 'plist';
import { parseAndValidateProvision, validateTunnelProfiles } from '../src/services/provision';

const appIdPrefix = 'LEGACY1234';
const teamId = 'TEAM123456';

async function writeProfile(t: TestContext, bundlePattern: string, packetTunnel = false) {
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), 'swift-signer-profile-'));
  t.after(() => fs.rm(directory, { recursive: true, force: true }));
  const file = path.join(directory, 'test.mobileprovision');
  await fs.writeFile(file, plist.build({
    ExpirationDate: new Date(Date.now() + 86_400_000),
    ApplicationIdentifierPrefix: [appIdPrefix],
    TeamIdentifier: [teamId],
    DeveloperCertificates: [Buffer.from('test-cert')],
    Entitlements: {
      'com.apple.developer.networking.networkextension': packetTunnel ? ['packet-tunnel-provider'] : [],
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

test('内置 VPN 只接受授权同一证书、团队和 App ID 前缀的主包与扩展', async (t) => {
  const app = await parseAndValidateProvision(await writeProfile(t, 'org.example.app', true), '');
  const tunnel = await parseAndValidateProvision(await writeProfile(t, 'org.example.app.PlumeTunnel', true), '');
  const cert = {
    raw: Buffer.from('test-cert'),
    validFrom: new Date(Date.now() - 86_400_000).toISOString(),
    validTo: new Date(Date.now() + 86_400_000).toISOString(),
  };
  validateTunnelProfiles(app, tunnel, cert);
  assert.throws(() => validateTunnelProfiles({ ...app, isWildcard: true }, tunnel, cert), /显式/);
  assert.throws(() => validateTunnelProfiles(app, { ...tunnel, teamId: 'OTHER' }, cert), /同一团队/);
  assert.throws(() => validateTunnelProfiles(app, { ...tunnel, applicationIdentifier: 'OTHER.org.example.app.PlumeTunnel' }, cert), /前缀/);
  assert.throws(() => validateTunnelProfiles(app, { ...tunnel, supportsPacketTunnel: false }, cert), /Packet Tunnel/);
  assert.throws(() => validateTunnelProfiles(app, { ...tunnel, developerCertificates: [] }, cert), /未授权/);
  assert.throws(() => validateTunnelProfiles(app, tunnel, { ...cert, validTo: cert.validFrom }), /已过期/);
});
