(function (root) {
  'use strict';
  const labels = { source: '音源', lyrics: '歌词', skin: '皮肤', download: '下载', other: '扩展' };
  const platforms = { android: 'Android', darwin: 'macOS', windows: 'Windows', ios: 'iOS' };
  const icons = { source: '≋', lyrics: '〝', skin: '◒', download: '↓', other: '◇' };
  const repoPattern = /^[a-zA-Z0-9_-][a-zA-Z0-9_.-]*\/[a-zA-Z0-9_-][a-zA-Z0-9_.-]*$/;
  function sourceUrl(value) {
    try {
      const url = new URL(value);
      return url.protocol === 'https:' && url.hostname === 'github.com' && !url.username && !url.password && !url.port ? url.href : null;
    } catch (_) { return null; }
  }
  function installUrl(repo) {
    return typeof repo === 'string' && repo.trim() === repo && repoPattern.test(repo) ? `omnimusic://install-plugin?repo=${encodeURIComponent(repo)}` : null;
  }
  function filterEntries(entries, filters) {
    const query = String(filters.query || '').trim().toLocaleLowerCase();
    return entries.filter((entry) => {
      const text = [entry.name, entry.id, entry.author, entry.description, ...(entry.capabilities || []), ...entry.categories.map((c) => labels[c])].join(' ').toLocaleLowerCase();
      return (!query || text.includes(query)) &&
        (!filters.category || filters.category === 'all' || entry.categories.includes(filters.category)) &&
        (!filters.platform || filters.platform === 'all' || (entry.platforms || []).includes(filters.platform)) &&
        (!filters.compatibility || filters.compatibility === 'all' || (filters.compatibility === 'review' ? entry.inspection === 'local' : entry.inspection === 'unknown'));
    });
  }
  function validEntry(entry) {
    return Boolean(entry) && typeof entry.id === 'string' && typeof entry.name === 'string' &&
      typeof entry.description === 'string' && typeof entry.author === 'string' &&
      Array.isArray(entry.categories) && entry.categories.length > 0 && entry.categories.every((c) => Object.hasOwn(labels, c)) &&
      Array.isArray(entry.capabilities) && entry.capabilities.every((c) => typeof c === 'string') &&
      (entry.platforms === null || (Array.isArray(entry.platforms) && entry.platforms.every((p) => Object.hasOwn(platforms, p)))) &&
      ['local', 'unknown'].includes(entry.inspection) && sourceUrl(entry.source) !== null &&
      (entry.inspection === 'local'
        ? entry.repo === null && /^[a-zA-Z0-9_.-]+$/.test(entry.id) && typeof entry.exampleZip === 'string' &&
          entry.exampleZip.length < 1400000 && /^UEsDB[A-Za-z0-9+/]*={0,2}$/.test(entry.exampleZip)
        : installUrl(entry.repo) !== null && entry.exampleZip === undefined) &&
      (entry.permissions === null || (typeof entry.permissions === 'object' && !Array.isArray(entry.permissions))) &&
      (entry.version === null || typeof entry.version === 'string');
  }
  const api = { sourceUrl, installUrl, filterEntries, validEntry };
  if (typeof module === 'object' && module.exports) module.exports = api;
  root.OmniMarket = api;
  if (typeof document === 'undefined') return;
  const $ = (selector) => document.querySelector(selector);
  const catalog = root.OMNI_CATALOG;
  if (!catalog || catalog.schemaVersion !== 1 || !Array.isArray(catalog.entries) || !catalog.entries.every(validEntry)) {
    $('#load-error').hidden = false;
    $('#catalog-meta').textContent = '目录暂不可用';
    $('.toolbar').hidden = true;
    $('.category-row').hidden = true;
    return;
  }
  const entries = catalog.entries;
  const state = { query: '', category: 'all', platform: 'all', compatibility: 'all' };
  const grid = $('#plugin-grid');
  const detail = $('#detail');
  let returnFocus = null;
  let toastTimer;
  function node(tag, className, text) {
    const element = document.createElement(tag);
    if (className) element.className = className;
    if (text !== undefined) element.textContent = text;
    return element;
  }
  function externalLink(text, url, className) {
    const link = node('a', className, text);
    link.href = sourceUrl(url);
    link.target = '_blank';
    link.rel = 'noopener noreferrer';
    return link;
  }
  function announce(text) {
    clearTimeout(toastTimer);
    $('#toast').textContent = text;
    $('#toast').hidden = false;
    toastTimer = setTimeout(() => { $('#toast').hidden = true; }, 4500);
  }
  function render() {
    const visible = filterEntries(entries, state);
    grid.replaceChildren();
    visible.forEach((entry) => {
      const card = node('article', 'card');
      card.dataset.kind = entry.categories[0];
      const top = node('div', 'card-top');
      const icon = node('span', 'plugin-icon', icons[entry.categories[0]]);
      icon.setAttribute('aria-hidden', 'true');
      top.append(icon, node('span', 'badge', entry.inspection === 'local' ? '仓库示例' : '社区仓库'));
      card.append(top, node('h3', '', entry.name), node('p', '', entry.description));
      const tags = node('div', 'tags');
      entry.categories.forEach((c) => tags.append(node('span', 'tag', labels[c])));
      if (entry.platforms?.includes('ios')) tags.append(node('span', 'tag', 'iOS 可用类型'));
      card.append(tags);
      const bottom = node('div', 'card-bottom');
      bottom.append(node('span', '', entry.version ? `v${entry.version} · ${entry.author}` : `${entry.author} · 待检查`));
      const open = node('button', 'detail-link', '查看详情 ↗');
      open.type = 'button';
      open.setAttribute('aria-label', `查看 ${entry.name} 详情`);
      open.addEventListener('click', () => openDetail(entry, open));
      bottom.append(open);
      card.append(bottom);
      grid.append(card);
    });
    $('#empty').hidden = visible.length > 0;
    $('#results-status').textContent = `显示 ${visible.length} / ${entries.length} 款插件${state.platform !== 'all' ? ' · 已排除兼容性未知条目' : ''}`;
  }
  function fact(list, title, value) {
    const row = node('div');
    row.append(node('dt', '', title), node('dd', '', value));
    list.append(row);
  }
  function openDetail(entry, trigger) {
    returnFocus = trigger;
    const body = $('#detail-body');
    body.replaceChildren();
    const content = node('div', 'detail-content');
    content.tabIndex = 0;
    content.setAttribute('role', 'region');
    content.setAttribute('aria-label', '插件信息和权限');
    const heading = node('div', 'detail-heading');
    heading.append(node('span', 'plugin-icon', icons[entry.categories[0]]));
    const title = node('h2', '', entry.name);
    title.id = 'detail-title';
    heading.append(title);
    content.append(heading, node('p', 'detail-description', entry.description));
    const facts = node('dl', 'facts');
    fact(facts, '插件标识', entry.id);
    fact(facts, '作者', entry.author);
    fact(facts, '版本', entry.version ? `v${entry.version}` : '未检查，以应用安装预览为准');
    fact(facts, '类型', entry.categories.map((c) => labels[c]).join(' / '));
    fact(facts, '已知能力', entry.capabilities.length ? entry.capabilities.join(' · ') : '未检查');
    fact(facts, '平台', entry.platforms ? entry.platforms.map((p) => platforms[p]).join(' / ') : '等待应用检查；iOS 禁止外部 JavaScript');
    fact(facts, '权限声明', entry.permissions === null ? '未检查；请在应用中检查完整权限' : JSON.stringify(entry.permissions) === '{}' ? '清单未声明权限' : JSON.stringify(entry.permissions));
    fact(facts, '检查范围', entry.inspection === 'local' ? '从本地清单与导出函数生成；未验证运行或发布签名' : '来自应用预置仓库目录；未拉取清单、检查接口或验证签名');
    content.append(facts);
    content.append(node('p', 'notice', entry.repo ? '打开应用后，请检查来源和权限再确认安装。社区仓库内容可能变更。' : '下载 ZIP 后，在 OmniMusic「插件 → 导入」中选择该文件，支持离线导入。'));
    const actions = node('div', 'detail-actions');
    const deepLink = installUrl(entry.repo);
    if (deepLink) {
      const install = node('a', 'button', '在 OmniMusic 中检查');
      install.href = deepLink;
      install.addEventListener('click', () => announce('已请求打开 OmniMusic；若未启动，请复制导入地址到应用。'));
      actions.append(install);
    } else {
      const example = node('a', 'button', '下载示例 ZIP');
      example.href = 'data:application/zip;base64,' + entry.exampleZip;
      example.download = entry.id + '.zip';
      actions.append(example);
    }
    const copy = node('button', 'button secondary', '复制导入地址');
    copy.type = 'button';
    const input = node('input', 'import-input');
    input.readOnly = true;
    input.hidden = true;
    input.value = entry.source;
    input.setAttribute('aria-label', '插件导入地址，可手动选择复制');
    copy.addEventListener('click', async () => {
      try {
        if (!navigator.clipboard?.writeText) throw new Error('Clipboard unavailable');
        await navigator.clipboard.writeText(entry.source);
        announce('导入地址已复制');
      } catch (_) {
        if (!detail.open || !input.isConnected) return;
        input.hidden = false;
        input.focus(); input.select();
        input.scrollIntoView({ block: 'nearest' });
        announce('浏览器未允许复制，地址已选中，请手动复制。');
      }
    });
    actions.append(copy, externalLink('查看来源 ↗', entry.source, 'button secondary'));
    content.append(input);
    body.append(content, actions);
    detail.showModal();
    detail.scrollTop = 0;
  }
  $('#close-detail').addEventListener('click', () => detail.close());
  detail.addEventListener('close', () => {
    clearTimeout(toastTimer);
    $('#toast').hidden = true;
    returnFocus?.focus();
  });
  detail.addEventListener('click', (event) => {
    if (event.target !== detail) return;
    const rect = detail.getBoundingClientRect();
    if (event.clientX < rect.left || event.clientX > rect.right || event.clientY < rect.top || event.clientY > rect.bottom) detail.close();
  });
  $('#search').addEventListener('input', (event) => { state.query = event.target.value; render(); });
  for (const key of ['platform', 'compatibility']) $('#'+key).addEventListener('change', (event) => { state[key] = event.target.value; render(); });
  document.querySelectorAll('[data-category]').forEach((button) => button.addEventListener('click', () => {
    state.category = button.dataset.category;
    document.querySelectorAll('[data-category]').forEach((item) => item.setAttribute('aria-pressed', String(item === button)));
    render();
  }));
  $('#reset').addEventListener('click', () => {
    state.query = ''; state.category = state.platform = state.compatibility = 'all';
    $('#search').value = ''; $('#platform').value = $('#compatibility').value = 'all';
    document.querySelectorAll('[data-category]').forEach((item) => item.setAttribute('aria-pressed', String(item.dataset.category === 'all')));
    render(); $('#search').focus();
  });
  $('#catalog-meta').textContent = `${entries.length} 款收录 · 来自项目实际目录`;
  render();
})(typeof globalThis === 'object' ? globalThis : this);
