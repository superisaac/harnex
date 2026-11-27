const byId = id => document.getElementById(id);
const token = document.querySelector('meta[name="csrf-token"]').content;
const app = byId('app');
const overlay = byId('overlay');

let busy = false;
let pending = false;
let connected = false;
let requestError = '';
let lastBlocks = '';

const isMobile = () => window.matchMedia('(max-width: 900px)').matches;

function storedVisibility(key) {
  try {
    const value = localStorage.getItem(key);
    if (value === 'visible') return true;
    if (value === 'hidden') return false;
  } catch (_) {
    // Storage can be unavailable in private browsing contexts.
  }

  return !isMobile();
}

let leftVisible = storedVisibility('harnex.left');
let rightVisible = storedVisibility('harnex.right');

function persist(key, visible) {
  try {
    localStorage.setItem(key, visible ? 'visible' : 'hidden');
  } catch (_) {
    // Storage can be unavailable in private browsing contexts.
  }
}

function applyLayout() {
  app.classList.toggle('left-hidden', !leftVisible);
  app.classList.toggle('right-hidden', !rightVisible);
  overlay.classList.toggle('visible', isMobile() && (leftVisible || rightVisible));

  const leftToggle = byId('toggle-left');
  leftToggle.setAttribute('aria-expanded', String(leftVisible));
  leftToggle.title = leftVisible ? 'Hide sidebar' : 'Show sidebar';
  leftToggle.setAttribute('aria-label', leftToggle.title);

  const rightToggle = byId('toggle-right');
  rightToggle.setAttribute('aria-expanded', String(rightVisible));
  rightToggle.title = rightVisible ? 'Hide run details' : 'Show run details';
  rightToggle.setAttribute('aria-label', rightToggle.title);
}

function setLeftVisible(visible) {
  leftVisible = visible;
  persist('harnex.left', visible);
  applyLayout();
}

function setRightVisible(visible) {
  rightVisible = visible;
  persist('harnex.right', visible);
  applyLayout();
}

byId('toggle-left').addEventListener('click', () => setLeftVisible(!leftVisible));
byId('toggle-right').addEventListener('click', () => setRightVisible(!rightVisible));
byId('close-left').addEventListener('click', () => setLeftVisible(false));
byId('close-right').addEventListener('click', () => setRightVisible(false));
overlay.addEventListener('click', () => {
  setLeftVisible(false);
  setRightVisible(false);
});

window.addEventListener('resize', () => {
  if (!isMobile()) overlay.classList.remove('visible');
  else overlay.classList.toggle('visible', leftVisible || rightVisible);
});

applyLayout();

function controls() {
  byId('send').disabled = !connected || busy || pending;
  byId('cancel').disabled = !connected || !busy || pending;
  byId('clear').disabled = !connected || busy || pending;
}

async function request(path, data) {
  const response = await fetch(path, {
    method: 'POST',
    headers: {'Content-Type': 'application/json', 'x-csrf-token': token},
    body: JSON.stringify(data || {})
  });
  const result = await response.json();
  if (!response.ok) throw new Error(result.error || 'Request failed');
}

function element(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

function pretty(value) {
  if (value === null || value === undefined) return '';
  if (typeof value === 'string') return value;
  try {
    return JSON.stringify(value, null, 2);
  } catch (_) {
    return String(value);
  }
}

function summaryText(value, limit = 120) {
  const text = typeof value === 'string' ? value : pretty(value);
  const oneLine = text.replace(/\s+/g, ' ').trim();
  return oneLine.length > limit ? `${oneLine.slice(0, limit)}…` : oneLine;
}

function roleLabel(role) {
  if (role === 'user') return 'You';
  if (role === 'assistant') return 'Assistant';
  return role.charAt(0).toUpperCase() + role.slice(1);
}

function pre(text, className = 'block-pre') {
  return element('pre', className, text);
}

function markdownContent(text) {
  const node = element('div', 'block-content markdown');

  if (window.HarnexMarkdown && typeof window.HarnexMarkdown.render === 'function') {
    node.innerHTML = window.HarnexMarkdown.render(text);
  } else {
    node.textContent = text;
  }

  return node;
}

function blockKey(block) {
  if (block.type === 'tool') return `tool-${block.id}-${block.tool_call_id || ''}`;
  return `${block.type}-${block.id}`;
}

function renderUser(block) {
  const article = element('article', 'block user');
  article.append(element('div', 'block-role', roleLabel(block.role || 'user')));
  article.append(markdownContent(block.content || ''));
  return article;
}

function renderAssistant(block, streaming = false) {
  const article = element('article', `block assistant${streaming ? ' streaming' : ''}`);
  article.append(element('div', 'block-role', 'Assistant'));
  article.append(markdownContent(block.content || ''));
  return article;
}

function renderThinkingBlock(block, streaming = false) {
  const details = element('details', `block thinking${streaming ? ' streaming' : ''}`);
  details.dataset.key = streaming ? 'thinking-live' : blockKey(block);
  const summary = element('summary');
  summary.append(element('span', 'summary-title', streaming ? 'Thinking…' : 'Thinking'));
  summary.append(element('span', 'summary-meta', `${(block.content || '').length} chars`));
  summary.append(element('span', 'summary-spacer'));
  details.append(summary);

  const body = element('div', 'block-body');
  body.append(pre(block.content || ''));
  details.append(body);
  details.open = streaming;
  return details;
}

function renderToolBlock(block) {
  const status = block.status || 'running';
  const details = element('details', 'block tool');
  details.dataset.key = blockKey(block);

  const summary = element('summary');
  summary.append(element('span', 'summary-title', block.name || 'tool'));
  summary.append(element('span', 'tool-status ' + status, status === 'ok' ? 'completed' : status === 'error' ? 'failed' : 'running'));
  summary.append(element('span', 'summary-meta', summaryText(block.args, 90)));
  summary.append(element('span', 'summary-spacer'));
  details.append(summary);

  const args = element('div', 'block-body');
  args.append(element('span', 'block-label', 'Arguments'));
  args.append(pre(pretty(block.args)));
  details.append(args);

  const result = element('div', 'block-body');
  result.append(element('span', 'block-label', status === 'running' ? 'Waiting for output' : 'Result'));

  if (status === 'running') {
    result.append(pre('Tool is running...'));
  } else {
    result.append(pre(block.result || '(no output)'));
  }

  details.append(result);
  details.open = status === 'running';
  return details;
}

function renderErrorBlock(block) {
  const article = element('article', 'block error');
  article.append(element('div', 'block-role', 'Run failed'));
  article.append(pre(block.content || 'Unknown error'));
  return article;
}

function renderNoticeBlock(block) {
  return element('div', 'block notice', block.content || '');
}

function renderBlock(block) {
  switch (block.type) {
    case 'user':
      return renderUser(block);
    case 'assistant':
      return renderAssistant(block);
    case 'thinking':
      return renderThinkingBlock(block);
    case 'tool':
      return renderToolBlock(block);
    case 'error':
      return renderErrorBlock(block);
    case 'notice':
      return renderNoticeBlock(block);
    default:
      return null;
  }
}

function captureDetails(container) {
  return new Map(
    Array.from(container.querySelectorAll('details[data-key]')).map(details => [details.dataset.key, details.open])
  );
}

function applyDetailState(details, previous) {
  const key = details.dataset.key;
  if (key && previous.has(key)) details.open = previous.get(key);
}

function renderConversation(state) {
  const signature = JSON.stringify([state.blocks || [], state.partial || '', state.thinking || '']);
  if (signature === lastBlocks) return;
  lastBlocks = signature;

  const container = byId('messages');
  const atBottom = container.scrollHeight - container.scrollTop - container.clientHeight < 80;
  const previous = captureDetails(container);
  const fragment = document.createDocumentFragment();

  (state.blocks || []).forEach(block => {
    const node = renderBlock(block);
    if (!node) return;
    if (node.tagName === 'DETAILS') applyDetailState(node, previous);
    fragment.append(node);
  });

  if (state.thinking) {
    const node = renderThinkingBlock({content: state.thinking}, true);
    applyDetailState(node, previous);
    fragment.append(node);
  }

  if (state.partial) {
    fragment.append(renderAssistant({content: state.partial}, true));
  }

  container.replaceChildren(fragment);

  if (!container.childElementCount) {
    const empty = element('div', 'empty');
    empty.append(element('div', 'empty-title', 'No messages yet'));
    empty.append(element('div', 'empty-hint', 'Ask about your workspace to start a run.'));
    container.append(empty);
  }

  if (atBottom) container.scrollTop = container.scrollHeight;
}

function setStatus(node, status) {
  node.textContent = status;
  node.className = `status ${status}`;
}

function render(state) {
  busy = state.status === 'running';
  controls();

  setStatus(byId('status'), state.status);
  setStatus(byId('status-detail'), state.status);

  for (const id of ['workspace', 'workspace-detail']) byId(id).textContent = state.workspace;
  for (const id of ['model', 'model-detail']) byId(id).textContent = state.model;
  for (const id of ['run-id', 'run-id-detail']) byId(id).textContent = state.run_id || '-';
  byId('workspace-title').textContent = state.workspace;

  byId('turns').textContent = state.turns;
  byId('tools').textContent = state.tool_calls;
  byId('turns-top').textContent = state.turns;
  byId('tools-top').textContent = state.tool_calls;

  const usage = state.usage || {};
  byId('input-tokens').textContent = usage.input || 0;
  byId('output-tokens').textContent = usage.output || 0;
  byId('cached-tokens').textContent = usage.cached || 0;
  byId('input-tokens-top').textContent = usage.input || 0;
  byId('output-tokens-top').textContent = usage.output || 0;

  byId('error').textContent = requestError || state.error || '';

  renderConversation(state);
}

async function refresh() {
  try {
    const response = await fetch('/api/state', {cache: 'no-store'});
    if (!response.ok) throw new Error('Connection failed');
    connected = true;
    render(await response.json());
    byId('connection').textContent = 'Connected';
  } catch (_) {
    connected = false;
    byId('connection').textContent = 'Disconnected';
    controls();
  }
}

async function action(path, data) {
  pending = true;
  requestError = '';
  controls();
  byId('error').textContent = '';

  try {
    await request(path, data);
    if (path === '/api/prompt') byId('prompt').value = '';
    await refresh();
  } catch (error) {
    requestError = error.message;
    byId('error').textContent = requestError;
  } finally {
    pending = false;
    controls();
  }
}

byId('prompt-form').addEventListener('submit', event => {
  event.preventDefault();
  const prompt = byId('prompt').value.trim();
  if (prompt && !busy && !pending) action('/api/prompt', {prompt});
});
byId('cancel').addEventListener('click', () => action('/api/cancel'));
byId('clear').addEventListener('click', () => action('/api/clear'));

async function poll() {
  await refresh();
  setTimeout(poll, 400);
}

poll();
