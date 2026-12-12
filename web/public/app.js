(() => {
  'use strict';

  const MAX_CERT_BYTES = 5 * 1024 * 1024;

  // DOM 节点引用
  const htmlRoot = document.documentElement;
  const themeToggleBtn = document.getElementById('themeToggleBtn');
  const safariWarningBanner = document.getElementById('safariWarningBanner');
  const safariWarningText = document.getElementById('safariWarningText');
  const serverStatusDot = document.getElementById('serverStatusDot');
  const serverStatusText = document.getElementById('serverStatusText');
  const releaseVersionBadge = document.getElementById('releaseVersionBadge');
  const releaseSourceBadge = document.getElementById('releaseSourceBadge');
  const releaseMetaText = document.getElementById('releaseMetaText');
  const syncReleaseBtn = document.getElementById('syncReleaseBtn');

  const signForm = document.getElementById('signForm');
  const p12Slot = document.getElementById('p12Slot');
  const p12Input = document.getElementById('p12Input');
  const p12FileName = document.getElementById('p12FileName');
  const p12Tag = document.getElementById('p12Tag');

  const provSlot = document.getElementById('provSlot');
  const provInput = document.getElementById('provInput');
  const provFileName = document.getElementById('provFileName');
  const provTag = document.getElementById('provTag');
  const signingScope = document.getElementById('signingScope');
  const defaultScopeHint = signingScope.textContent;

  const provisionPreview = document.getElementById('provisionPreview');
  const previewTeamName = document.getElementById('previewTeamName');
  const previewStatusBadge = document.getElementById('previewStatusBadge');
  const previewScopeType = document.getElementById('previewScopeType');
  const previewExpDate = document.getElementById('previewExpDate');
  const previewDeviceCount = document.getElementById('previewDeviceCount');

  const passwordInput = document.getElementById('passwordInput');
  const togglePwdBtn = document.getElementById('togglePwdBtn');
  const eyeOpenIcon = document.getElementById('eyeOpenIcon');
  const eyeOffIcon = document.getElementById('eyeOffIcon');
  const customNameInput = document.getElementById('customNameInput');
  const embedCertCheckbox = document.getElementById('embedCertCheckbox');

  const errorAlert = document.getElementById('errorAlert');
  const errorAlertText = document.getElementById('errorAlertText');

  const submitBtn = document.getElementById('submitBtn');
  const submitSpinner = document.getElementById('submitSpinner');
  const submitIcon = document.getElementById('submitIcon');
  const submitBtnText = document.getElementById('submitBtnText');

  const resultSection = document.getElementById('resultSection');
  const resHeadTitle = document.getElementById('resHeadTitle');
  const resSigningScope = document.getElementById('resSigningScope');
  const otaInstallLink = document.getElementById('otaInstallLink');
  const resTeamName = document.getElementById('resTeamName');
  const resRemainDays = document.getElementById('resRemainDays');
  const resBundleId = document.getElementById('resBundleId');
  const resLinkCountdown = document.getElementById('resLinkCountdown');

  let provisionInfo = null;
  let defaultBundleId = '';
  let isSubmitting = false;
  let isSyncingRelease = false;
  let countdownTimer = null;
  let healthPollTimer = null;

  // 1. 初始化明暗外观主题
  function initTheme() {
    const saved = localStorage.getItem('swiftsigner_theme');
    if (saved === 'light' || saved === 'dark') {
      htmlRoot.setAttribute('data-theme', saved);
    } else if (window.matchMedia && window.matchMedia('(prefers-color-scheme: light)').matches) {
      htmlRoot.setAttribute('data-theme', 'light');
    }

    themeToggleBtn?.addEventListener('click', () => {
      const current = htmlRoot.getAttribute('data-theme') === 'light' ? 'light' : 'dark';
      const next = current === 'dark' ? 'light' : 'dark';
      htmlRoot.setAttribute('data-theme', next);
      localStorage.setItem('swiftsigner_theme', next);
    });
  }

  // 2. 检测 iOS Safari 环境（拦截微信 / QQ / 第三方内置 WebView）
  function detectBrowserEnvironment() {
    const ua = navigator.userAgent || '';
    const isInAppWebView = /MicroMessenger|QQ\/|Weibo|BytedanceWebview|Douban|AlipayClient/i.test(ua);
    const isIOS = /iPhone|iPad|iPod/i.test(ua) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
    const isSafari = /Safari/i.test(ua) && !/CriOS|FxiOS|EdgiOS|OPiOS/i.test(ua) && !isInAppWebView;

    if (isInAppWebView) {
      safariWarningBanner.hidden = false;
      safariWarningText.textContent = '检测到您正在应用内置浏览器中打开，苹果限制内置页面触发系统安装，请点击右上角“…”选择「在默认浏览器 / Safari 中打开」。';
    } else if (isIOS && !isSafari) {
      safariWarningBanner.hidden = false;
      safariWarningText.textContent = '建议切换到系统自带 Safari 浏览器访问本页，以确保 itms-services:// 安装弹窗正常触发。';
    }
  }

  // 3. 渲染与轮询服务端最新母包状态（自动同步 GitHub Release 最新版）
  function renderReleaseStatus(release, motherIpaReadyFallback) {
    const isReady = release ? Boolean(release.ready) : Boolean(motherIpaReadyFallback);
    const isSyncing = Boolean(release && release.syncing);

    serverStatusDot.classList.remove('status-dot--warn', 'status-dot--sync');

    if (isReady && release) {
      const tag = release.tagName || `v${release.version || '1.0.0'}`;
      serverStatusText.textContent = `零证书留存 · 已同步最新母包 ${tag}`;

      releaseVersionBadge.textContent = tag;
      releaseVersionBadge.className = 'release-bar__version mono release-bar__version--ready';

      if (releaseSourceBadge) {
        releaseSourceBadge.hidden = false;
        releaseSourceBadge.textContent = release.source === 'github' ? 'GitHub 最新版' : '本地母包';
      }

      const metaParts = [];
      if (typeof release.fileSize === 'number' && release.fileSize > 0) {
        metaParts.push(formatBytes(release.fileSize));
      }
      if (release.publishedAt) {
        const pubDate = new Date(release.publishedAt);
        if (!Number.isNaN(pubDate.getTime())) {
          metaParts.push(`发布于 ${pubDate.toLocaleDateString('zh-CN')}`);
        }
      }
      metaParts.push(release.autoSyncEnabled ? '自动替换旧版' : '固定版本');
      releaseMetaText.textContent = metaParts.join(' · ');
    } else if (isSyncing) {
      serverStatusDot.classList.add('status-dot--sync');
      serverStatusText.textContent = '正在从 GitHub Release 自动拉取最新母包...';

      releaseVersionBadge.textContent = '同步中...';
      releaseVersionBadge.className = 'release-bar__version mono';
      if (releaseSourceBadge) releaseSourceBadge.hidden = true;
      releaseMetaText.textContent = `正在从 ${release?.repo || 'GitHub'} 下载并校验最新未签名母包，请稍候...`;
    } else {
      serverStatusDot.classList.add('status-dot--warn');
      serverStatusText.textContent = '服务端运行中 · 待同步或放置最新未签名母包';

      releaseVersionBadge.textContent = '未就绪';
      releaseVersionBadge.className = 'release-bar__version mono release-bar__version--warn';
      if (releaseSourceBadge) releaseSourceBadge.hidden = true;
      releaseMetaText.textContent =
        release?.lastSyncError || '尚未检测到可用母包，点击右侧刷新按钮可重试从 GitHub Release 拉取。';
    }

    // 若服务端正在后台首次拉取母包，自动短轮询直至就绪
    if (isSyncing && !isReady) {
      if (!healthPollTimer) {
        healthPollTimer = setTimeout(() => {
          healthPollTimer = null;
          void checkServerHealth();
        }, 2500);
      }
    } else if (healthPollTimer) {
      clearTimeout(healthPollTimer);
      healthPollTimer = null;
    }
  }

  async function checkServerHealth() {
    try {
      const resp = await fetch('/api/health', { cache: 'no-store' });
      if (!resp.ok) return;
      const data = await resp.json();
      defaultBundleId = data.defaultBundleId;
      updateSigningScope();
      renderReleaseStatus(data?.release || null, data?.motherIpaReady);
    } catch {
      // 忽略离线探针异常
    }
  }

  async function handleManualReleaseSync() {
    if (isSyncingRelease) return;
    isSyncingRelease = true;
    syncReleaseBtn.disabled = true;
    syncReleaseBtn.classList.add('is-spinning');
    releaseMetaText.textContent = '正在连接 GitHub Releases 检查是否有新版本...';

    try {
      const resp = await fetch('/api/release/sync', { method: 'POST' });
      const payload = await resp.json().catch(() => null);
      if (payload?.release) {
        renderReleaseStatus(payload.release, payload.release.ready);
        if (payload.updated && payload.release.tagName) {
          const fromText = payload.previousVersion ? `v${payload.previousVersion} → ` : '';
          releaseMetaText.textContent = `已自动替换升级至最新版 ${fromText}${payload.release.tagName}！`;
        } else if (payload.release.ready) {
          releaseMetaText.textContent = `当前已是 GitHub 最新版本 (${payload.release.tagName})，无需替换。`;
        }
      } else if (payload?.error) {
        releaseMetaText.textContent = payload.error;
      }
    } catch {
      releaseMetaText.textContent = '检查更新请求失败，请稍后重试。';
    } finally {
      isSyncingRelease = false;
      syncReleaseBtn.disabled = false;
      syncReleaseBtn.classList.remove('is-spinning');
    }
  }

  // 4. 格式化文件大小
  function formatBytes(bytes) {
    if (bytes < 1024) return `${bytes} B`;
    if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
    return `${(bytes / (1024 * 1024)).toFixed(2)} MB`;
  }

  function showError(msg) {
    if (!msg) {
      errorAlert.hidden = true;
      errorAlertText.textContent = '';
      return;
    }
    errorAlertText.textContent = msg;
    errorAlert.hidden = false;
  }

  function bundleIdMismatch() {
    return provisionInfo?.isWildcard && defaultBundleId &&
      !defaultBundleId.startsWith(provisionInfo.bundlePattern.slice(0, -1));
  }

  function refreshSubmitState() {
    submitBtn.disabled = isSubmitting || !p12Input.files?.[0] || !provisionInfo ||
      provisionInfo.diffMs <= 0 || bundleIdMismatch();
  }

  function updateSigningScope() {
    refreshSubmitState();
    const profile = provisionInfo;
    if (!profile || profile.diffMs <= 0) {
      delete signingScope.dataset.state;
      signingScope.textContent = defaultScopeHint;
      return;
    }
    if (bundleIdMismatch()) {
      signingScope.dataset.state = 'invalid';
      signingScope.textContent = `描述文件的授权范围「${profile.bundlePattern}」不包含主应用「${defaultBundleId}」，请更换描述文件。`;
      return;
    }

    const pending = profile.isWildcard && profile.bundlePattern !== '*' && !defaultBundleId;
    const condition = pending ? '待服务器确认主应用包名匹配后，' : '';
    if (profile.isWildcard && profile.supportsPacketTunnel) {
      signingScope.dataset.state = 'full';
      signingScope.textContent = `已检测到 VPN 权限。${condition}将自动签署主应用和内置 VPN 扩展。`;
    } else {
      const reason = !profile.supportsPacketTunnel
        ? '描述文件缺少 VPN 权限（packet-tunnel-provider）。'
        : '显式 App ID 无法同时覆盖 VPN 扩展。';
      signingScope.dataset.state = 'limited';
      signingScope.textContent = `${reason}${condition}仅签署主应用，不含内置 VPN。翎签 v1.4.2 起可通过已安装的 LocalDevVPN 使用虚拟定位。`;
    }
  }

  // 5. 浏览器端预解析 .mobileprovision 内的 XML Plist（零上传即可秒看有效期并拦截过期证书）
  function parseXmlPlistDict(dictNode) {
    const result = {};
    const children = Array.from(dictNode.children);
    for (let i = 0; i < children.length; i += 1) {
      if (children[i].tagName === 'key' && children[i + 1]) {
        const key = children[i].textContent?.trim() || '';
        const valNode = children[i + 1];
        const tag = valNode.tagName;
        if (tag === 'string' || tag === 'date') {
          result[key] = valNode.textContent?.trim() || '';
        } else if (tag === 'array') {
          result[key] = Array.from(valNode.children).map((n) => n.textContent?.trim() || '');
        } else if (tag === 'dict') {
          result[key] = parseXmlPlistDict(valNode);
        }
        i += 1;
      }
    }
    return result;
  }

  async function inspectProvisionFileClientSide(file) {
    const buffer = await file.arrayBuffer();
    const decoder = new TextDecoder('utf-8', { fatal: false });
    const rawText = decoder.decode(buffer);

    const startIdx = rawText.indexOf('<plist');
    const endIdx = rawText.indexOf('</plist>');
    if (startIdx < 0 || endIdx < 0) {
      throw new Error('无法从描述文件中识别有效的 Plist 数据。');
    }

    const plistXml = rawText.slice(startIdx, endIdx + '</plist>'.length);
    const xmlDoc = new DOMParser().parseFromString(plistXml, 'application/xml');
    const rootDict = xmlDoc.querySelector('plist > dict');
    if (!rootDict) {
      throw new Error('描述文件内部 XML 结构不完整。');
    }

    const dict = parseXmlPlistDict(rootDict);
    const teamName = dict.TeamName || dict.Name || '未知团队';
    const expDate = dict.ExpirationDate ? new Date(dict.ExpirationDate) : null;
    const appId = dict.Entitlements?.['application-identifier'];
    if (!appId) throw new Error('描述文件缺少 application-identifier。');
    const isWildcard = appId === '*' || appId.endsWith('.*');
    const permissions = dict.Entitlements?.['com.apple.developer.networking.networkextension'];
    const deviceCount = Array.isArray(dict.ProvisionedDevices) ? dict.ProvisionedDevices.length : 0;

    if (!expDate || Number.isNaN(expDate.getTime())) {
      throw new Error('描述文件缺少有效的 ExpirationDate 到期时间。');
    }

    const diffMs = expDate.getTime() - Date.now();
    const remainDays = Math.floor(diffMs / (24 * 3600 * 1000));

    return {
      teamName,
      expDate,
      diffMs,
      remainDays,
      isWildcard,
      supportsPacketTunnel: Array.isArray(permissions) && permissions.includes('packet-tunnel-provider'),
      bundlePattern: appId.slice(appId.indexOf('.') + 1),
      deviceCount,
    };
  }

  // 6. 绑定文件选择与密码可见性事件
  function bindFormEvents() {
    p12Input.addEventListener('change', () => {
      showError('');
      resultSection.hidden = true;
      const file = p12Input.files?.[0];
      if (!file || file.size > MAX_CERT_BYTES) {
        if (file) {
          p12Input.value = '';
          showError('P12 证书文件超过 5MB 上限，请检查是否选错文件。');
        }
        p12Slot.classList.remove('is-selected');
        p12FileName.textContent = '点击选择 .p12 文件';
        p12Tag.textContent = '必填';
        refreshSubmitState();
        return;
      }

      p12Slot.classList.add('is-selected');
      p12FileName.textContent = `${file.name} (${formatBytes(file.size)})`;
      p12Tag.textContent = '已选择';
      refreshSubmitState();
    });

    provInput.addEventListener('change', async () => {
      showError('');
      resultSection.hidden = true;
      provisionInfo = null;
      updateSigningScope();
      provSlot.classList.remove('is-selected', 'is-expired');
      provisionPreview.hidden = true;
      provTag.textContent = '必填';

      const file = provInput.files?.[0];
      if (!file || file.size > MAX_CERT_BYTES) {
        if (file) {
          provInput.value = '';
          showError('描述文件超过 5MB 上限，请检查是否选错文件。');
        }
        provFileName.textContent = '点击选择 .mobileprovision';
        return;
      }

      provFileName.textContent = `${file.name} (${formatBytes(file.size)})`;

      try {
        const info = await inspectProvisionFileClientSide(file);
        if (file !== provInput.files?.[0]) return;
        provisionInfo = info;
        previewTeamName.textContent = info.teamName;
        previewScopeType.textContent = info.isWildcard ? '通配符' : '显式 App ID';
        previewExpDate.textContent = info.expDate.toLocaleDateString('zh-CN');
        previewDeviceCount.textContent = info.deviceCount > 0 ? `${info.deviceCount} 台 UDID` : '企业 / 不限';

        previewStatusBadge.className = 'cert-preview__badge';
        if (info.diffMs <= 0) {
          provSlot.classList.add('is-expired');
          provTag.textContent = '已过期';
          previewStatusBadge.classList.add('cert-preview__badge--expired');
          previewStatusBadge.textContent = '已过期';
          showError(`该描述文件已于 ${info.expDate.toLocaleDateString('zh-CN')} 过期，禁止用于签名，请更换有效证书。`);
        } else if (info.remainDays < 7) {
          provSlot.classList.add('is-selected');
          provTag.textContent = '即将到期';
          previewStatusBadge.classList.add('cert-preview__badge--warn');
          previewStatusBadge.textContent = `剩余 ${Math.max(1, info.remainDays)} 天`;
        } else {
          provSlot.classList.add('is-selected');
          provTag.textContent = '已校验';
          previewStatusBadge.textContent = `剩余 ${info.remainDays} 天`;
        }

        provisionPreview.hidden = false;
      } catch (err) {
        if (file !== provInput.files?.[0]) return;
        provSlot.classList.add('is-expired');
        provTag.textContent = '无效';
        showError(err instanceof Error ? err.message : '描述文件解析失败。');
      }

      updateSigningScope();
    });

    togglePwdBtn.addEventListener('click', () => {
      const isPwd = passwordInput.type === 'password';
      passwordInput.type = isPwd ? 'text' : 'password';
      togglePwdBtn.classList.toggle('is-visible', isPwd);
      togglePwdBtn.setAttribute('aria-pressed', String(isPwd));
      eyeOpenIcon.toggleAttribute('hidden', isPwd);
      eyeOffIcon.toggleAttribute('hidden', !isPwd);
    });

    signForm.addEventListener('submit', handleFormSubmit);
    syncReleaseBtn?.addEventListener('click', handleManualReleaseSync);
  }

  // 7. 启动 15 分钟临时下载链接倒计时
  function startLinkCountdown(seconds) {
    if (countdownTimer) {
      clearInterval(countdownTimer);
    }
    let remain = Math.max(0, Number(seconds) || 900);

    const render = () => {
      if (remain <= 0) {
        clearInterval(countdownTimer);
        resLinkCountdown.textContent = '已过期销毁';
        otaInstallLink.removeAttribute('href');
        otaInstallLink.setAttribute('aria-disabled', 'true');
        otaInstallLink.style.opacity = '0.5';
        otaInstallLink.style.pointerEvents = 'none';
        return;
      }
      const mins = String(Math.floor(remain / 60)).padStart(2, '0');
      const secs = String(remain % 60).padStart(2, '0');
      resLinkCountdown.textContent = `${mins}:${secs}`;
      remain -= 1;
    };

    render();
    countdownTimer = setInterval(render, 1000);
  }

  // 8. 提交重签请求并拉起系统 OTA 安装
  async function handleFormSubmit(event) {
    event.preventDefault();
    showError('');

    const p12File = p12Input.files?.[0];
    const provFile = provInput.files?.[0];

    if (!p12File || !provFile) {
      showError('请先选择 .p12 证书与 .mobileprovision 描述文件。');
      return;
    }
    if (!provisionInfo) {
      showError('请先选择可正常解析的描述文件。');
      return;
    }
    if (provisionInfo.diffMs <= 0) {
      showError('当前所选描述文件已过期，无法执行签名。');
      return;
    }
    if (bundleIdMismatch()) {
      showError(signingScope.textContent);
      return;
    }

    isSubmitting = true;
    submitSpinner.hidden = false;
    submitIcon.hidden = true;
    submitBtnText.textContent = '正在现场重签母包，请稍候...';
    resultSection.hidden = true;
    refreshSubmitState();

    try {
      const formData = new FormData();
      formData.append('p12', p12File);
      formData.append('provision', provFile);
      formData.append('password', passwordInput.value || '');
      const customName = customNameInput.value.trim();
      if (customName) {
        formData.append('customName', customName);
      }
      formData.append('embedCert', embedCertCheckbox && !embedCertCheckbox.checked ? 'false' : 'true');

      const response = await fetch('/api/sign', {
        method: 'POST',
        body: formData,
      });

      const payload = await response.json().catch(() => ({
        success: false,
        error: `服务器响应格式异常 (HTTP ${response.status})`,
      }));

      if (!response.ok || !payload.success) {
        throw new Error(payload.error || `重签失败 (HTTP ${response.status})`);
      }

      // 渲染签名结果卡片（包含重签使用的最新母包版本号）
      const version = payload.appVersion ? ` v${payload.appVersion}` : '';
      resHeadTitle.textContent = `翎签${version} 重签完成`;
      resSigningScope.textContent = payload.includesVPN
        ? '已签署主应用和内置 VPN 扩展。使用内置 VPN 无需安装 LocalDevVPN。'
        : '仅签署了主应用，未包含内置 VPN。如需使用虚拟定位，请先开启 LocalDevVPN，再回到翎签检测连接（需翎签 v1.4.2 或更高版本）。';
      resTeamName.textContent = payload.certInfo?.teamName || '-';
      resRemainDays.textContent =
        typeof payload.certInfo?.remainingDays === 'number'
          ? `剩余 ${payload.certInfo.remainingDays} 天`
          : '-';
      resBundleId.textContent = payload.certInfo?.bundleId || 'com.swiftsigner.app';

      otaInstallLink.href = payload.installUrl;
      otaInstallLink.style.opacity = '1';
      otaInstallLink.style.pointerEvents = 'auto';

      resultSection.hidden = false;
      startLinkCountdown(payload.expiresInSeconds || 900);

      resultSection.scrollIntoView({ behavior: 'smooth', block: 'nearest' });

      // 若处于 iPhone 或 iPad Safari 环境（含 iPadOS 默认桌面级 UA），自动唤起系统 OTA 安装弹窗
      const isAppleMobile =
        /iPhone|iPad|iPod/i.test(navigator.userAgent) ||
        (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
      if (isAppleMobile) {
        window.location.href = payload.installUrl;
      }
    } catch (err) {
      showError(err instanceof Error ? err.message : '网络请求失败，请检查网络连接后重试。');
    } finally {
      isSubmitting = false;
      submitSpinner.hidden = true;
      submitIcon.hidden = false;
      submitBtnText.textContent = '立即重签并生成安装入口';
      refreshSubmitState();
    }
  }

  // 启动初始化
  initTheme();
  detectBrowserEnvironment();
  bindFormEvents();
  refreshSubmitState();
  void checkServerHealth();
})();
