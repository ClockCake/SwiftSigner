import fs from 'node:fs';
import path from 'node:path';
import express, { type Request, type Response, type NextFunction } from 'express';
import multer from 'multer';
import { config } from './config';
import { downloadRouter } from './routes/download';
import { relayRouter } from './routes/relay';
import { signRouter } from './routes/sign';
import { ensureTempDirectories, purgeExpiredFiles, startCleanupScheduler } from './services/cleanup';

export function createApp(): express.Express {
  const app = express();

  // 信任反向代理（Nginx / Caddy）传入的 X-Forwarded-For 与 X-Forwarded-Proto
  app.set('trust proxy', 1);
  app.disable('x-powered-by');

  app.use(express.json({ limit: '1mb' }));

  // 托管移动端优先的在线签名分发前端静态资源
  const publicDir = path.resolve(__dirname, '../public');
  app.use(express.static(publicDir));

  // 健康检查接口（不暴露敏感配置）
  app.get('/api/health', (_req, res) => {
    const motherReady = fs.existsSync(config.motherIpaPath);
    res.json({
      ok: true,
      motherIpaReady: motherReady,
      ttlSeconds: Math.floor(config.tokenTtlMs / 1000),
    });
  });

  // 业务 API 与 OTA 下载路由
  app.use('/api', signRouter);
  app.use('/api', relayRouter);
  app.use('/dl', downloadRouter);

  // 统一处理上传超限与异常响应
  app.use((err: unknown, _req: Request, res: Response, _next: NextFunction) => {
    if (err instanceof multer.MulterError) {
      if (err.code === 'LIMIT_FILE_SIZE') {
        res.status(413).json({
          success: false,
          error: '上传文件体积超出限制（证书文件限 5MB，中转 IPA 限配置上限）。',
        });
        return;
      }
      res.status(400).json({
        success: false,
        error: `文件上传格式异常：${err.message}`,
      });
      return;
    }

    console.error('[GlobalErrorHandler]', err instanceof Error ? err.message : err);
    res.status(500).json({
      success: false,
      error: '请求处理异常，请稍后再试。',
    });
  });

  return app;
}

async function bootstrap(): Promise<void> {
  await ensureTempDirectories();
  await purgeExpiredFiles();
  startCleanupScheduler();

  const app = createApp();
  app.listen(config.port, () => {
    const motherExists = fs.existsSync(config.motherIpaPath);
    console.log(`[SwiftSigner Web] 服务已启动 -> 端口 ${config.port}`);
    console.log(`[SwiftSigner Web] 未签名母包状态: ${motherExists ? '已就绪' : `未检测到 (${config.motherIpaPath})`}`);
  });
}

if (require.main === module) {
  void bootstrap();
}
