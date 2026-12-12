import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import AdmZip from 'adm-zip';
import plist from 'plist';
import { prepareMotherStage } from '../src/services/bootstrapInjector';

test('仅在描述文件授权时装入内置 VPN，打包目录始终不含扩展压缩包', async (t) => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'swiftsigner-stage-'));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));
  const motherIpaPath = path.join(dir, 'mother.ipa');
  const app = new AdmZip();
  app.addFile('Payload/SwiftSigner.app/Info.plist', Buffer.from(plist.build({ CFBundleExecutable: 'SwiftSigner' })));
  app.addFile('Payload/SwiftSigner.app/SwiftSigner', Buffer.from('app'));
  const tunnel = new AdmZip();
  tunnel.addFile('PlumeTunnel.appex/Info.plist', Buffer.from(plist.build({ CFBundleIdentifier: 'com.swiftsigner.app.PlumeTunnel' })));
  tunnel.addFile('PlumeTunnel.appex/PlumeTunnel', Buffer.from('tunnel'));
  app.addFile('PlumeTunnel.zip', tunnel.toBuffer());
  app.writeZip(motherIpaPath);
  for (const includeTunnel of [false, true]) {
    const stageDir = path.join(dir, String(includeTunnel));
    const appDir = await prepareMotherStage({
      motherIpaPath, stageDir, includeTunnel, embedCert: false,
      p12Path: '', provisionPath: '', password: '', relayServerUrl: '',
    });
    await assert.rejects(fs.access(path.join(stageDir, 'PlumeTunnel.zip')), { code: 'ENOENT' });
    const exe = path.join(appDir, 'PlugIns/PlumeTunnel.appex/PlumeTunnel');
    if (includeTunnel) {
      assert.equal(await fs.readFile(exe, 'utf8'), 'tunnel');
      assert.equal((await fs.stat(exe)).mode & 0o777, 0o755);
    } else {
      await assert.rejects(fs.access(exe), { code: 'ENOENT' });
    }
  }
});
