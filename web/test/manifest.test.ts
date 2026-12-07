import assert from 'node:assert/strict';
import { test } from 'node:test';
import {
  buildItmsServicesUrl,
  buildLocalLoopbackManifestPlist,
  encodeLocalManifestPayload,
  parseLocalManifestPayload,
} from '../src/services/manifest';

test('本地回环安装载荷可正确编码并生成指向 127.0.0.1 的 manifest.plist', () => {
  const token = '0123456789abcdef0123456789abcdef';
  const encoded = encodeLocalManifestPayload({
    bundleId: 'com.example.demo',
    version: '2.3.1',
    title: '测试应用 & <Demo>',
    port: 54321,
    token,
  });

  const parsed = parseLocalManifestPayload(encoded);
  assert.deepEqual(parsed, {
    bundleId: 'com.example.demo',
    version: '2.3.1',
    title: '测试应用 & <Demo>',
    port: 54321,
    token,
  });

  const xml = buildLocalLoopbackManifestPlist(encoded);
  assert.ok(xml);
  assert.match(xml, /http:\/\/127\.0\.0\.1:54321\/0123456789abcdef0123456789abcdef\/app\.ipa/);
  assert.match(xml, /<string>com\.example\.demo<\/string>/);
  assert.match(xml, /<string>2\.3\.1<\/string>/);
  assert.match(xml, /<string>测试应用 &amp; &lt;Demo&gt;<\/string>/);

  const itms = buildItmsServicesUrl(`https://sign.example.com/dl/local/${encoded}/manifest.plist`);
  assert.ok(itms.startsWith('itms-services://?action=download-manifest&url=https%3A%2F%2Fsign.example.com%2Fdl%2Flocal%2F'));
});

test('非法端口、非法 Token 或缺失元数据的本地清单参数会被拒绝', () => {
  const badPort = Buffer.from(
    JSON.stringify({
      bundleId: 'com.example.app',
      version: '1.0',
      title: 'App',
      port: 80,
      token: '0123456789abcdef0123456789abcdef',
    }),
    'utf8'
  ).toString('base64url');
  assert.equal(parseLocalManifestPayload(badPort), null);
  assert.equal(buildLocalLoopbackManifestPlist(badPort), null);

  const badToken = Buffer.from(
    JSON.stringify({
      bundleId: 'com.example.app',
      version: '1.0',
      title: 'App',
      port: 50000,
      token: '../../etc/passwd',
    }),
    'utf8'
  ).toString('base64url');
  assert.equal(parseLocalManifestPayload(badToken), null);
  assert.equal(buildLocalLoopbackManifestPlist(badToken), null);

  assert.equal(buildLocalLoopbackManifestPlist('not-valid-base64!@#'), null);
});
