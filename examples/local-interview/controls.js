'use strict';
(() => {
 const endpoint = 'http://127.0.0.1:17863/v1/desk';
 const controls = {idle:['start'], recording:['pause','stop'], paused:['resume','stop'],
                   preparing:['stop'], resuming:['stop'], pausing:['stop'], stopping:[]};
 for (const box of document.querySelectorAll('[data-rec-ticket]')) {
  const ticket = box.dataset.recTicket;
  const status = box.querySelector('[data-rec-status]');
  const booking = box.querySelector('[data-rec-booking]');
  const buttons = [...box.querySelectorAll('[data-rec]')];
  let client, revision, timer, pollUntil, lastFiles, busy = false;

  function show(phase, message, appointment) {
   const actions = [...(controls[phase] || ['pair'])];
   if (appointment?.armed) actions.push('disarm');
   if (appointment?.canArm) actions.push('arm');
   booking.hidden = !appointment;
   booking.textContent = appointment?.message || '';
   buttons.forEach(button => {
    const action = button.dataset.rec;
    button.hidden = action !== 'native' && !actions.includes(action);
    button.disabled = busy && action !== 'native';
   });
   if (status.textContent !== message) status.textContent = message;
  }
  function renderFiles(files) {
   const encoded = JSON.stringify(files);
   if (encoded === lastFiles) return;
   lastFiles = encoded;
   const container = box.querySelector('[data-rec-results]');
   container.replaceChildren();
   for (const run of files) {
    const row = document.createElement('div');
    row.className = 'rec-files';
    const label = document.createElement('span');
    label.textContent = run.name.slice(0,19) + ' · ' + run.state;
    row.append(label);
    const add = (url, title) => {
     if (!url) return;
     const local = new URL(url);
     if (local.protocol !== 'file:' || local.host) return;
     const link = document.createElement('a');
     link.textContent = title; link.href = local.href; link.target = '_blank'; link.rel = 'noopener';
     row.append(link);
    };
    run.waves.forEach((wav,i) => add(wav, '录音 '+(i+1)));
    add(run.markdown, 'Markdown 文字稿');
    if (run.canDelete && run.takeID) {
     const remove = document.createElement('button');
     remove.type = 'button'; remove.className = 'rec-delete'; remove.textContent = '删除…';
     remove.setAttribute('aria-label','删除 '+run.name.slice(0,19)+' 的录音');
     remove.addEventListener('click', () => {
      if (window.confirm('将 '+box.dataset.recOwner+' 在 '+run.name.slice(0,19)+' 的这轮录音移到废纸篓？\n包括本轮所有 WAV 和 Markdown 文字稿。')) {
       request('delete', run.takeID);
      }
     });
     row.append(remove);
    }
    container.append(row);
   }
  }
  async function request(action, takeID) {
   if (busy) return;
   clearTimeout(timer);
   if (location.protocol !== 'file:') {
    show('offline','请用 Chrome 打开磁盘上的面试 HTML，或在会听中选择工作台。'); return;
   }
   client ||= crypto.randomUUID();
   busy = true;
   buttons.forEach(b => { if (b.dataset.rec !== 'native') b.disabled = true; });
   box.querySelectorAll('.rec-delete').forEach(b => { b.disabled = true; });
   let poll = false;
   try {
    const res = await fetch(endpoint, {method:'POST', mode:'cors', credentials:'omit', cache:'no-store',
     redirect:'error', referrerPolicy:'no-referrer', signal:AbortSignal.timeout(4500),
     headers:{'Content-Type':'application/json','X-Huiting-Desk':'1'},
     body:JSON.stringify({action,ticket,client,revision,takeID})});
    const state = await res.json();
    if (!res.ok) {
     show('offline',state.message || '请重新连接本场。');
     poll = res.status === 409 && action !== 'status';
     return;
    }
    revision = state.revision;
    let msg = state.message;
    if (state.phase === 'recording') msg += ' · 请在会听窗口核对双方的声音来源。';
    if (state.phase === 'pairing') msg += ' 配对码 '+client.slice(-6).toUpperCase();
    show(state.phase,msg,state.appointment);
    renderFiles(state.files || []);
    if (action === 'pair') pollUntil = Date.now()+90000;
    poll = Object.hasOwn(controls,state.phase) || (state.phase === 'pairing' && Date.now() < pollUntil);
   } catch {
    renderFiles([]);
    show('offline','连接失败。请打开「会听面试录音」后重试。Chrome 若提示访问本地网络，请允许。也可以在会听中打开本场。');
   } finally {
    busy = false;
    buttons.forEach(b => { b.disabled = false; });
    box.querySelectorAll('.rec-delete').forEach(b => { b.disabled = false; });
    if (poll) timer = setTimeout(() => request('status'), 1000);
   }
  }
  buttons.forEach(b => b.addEventListener('click', () => {
   if (b.dataset.rec === 'native') {
    location.href = 'huiting-interview://select/' + ticket;
    status.textContent = '请在会听窗口核对本场。若没有弹出窗口，打开会听并选择本工作台 HTML。';
   } else if (b.dataset.rec !== 'arm' || window.confirm('预约 '+box.dataset.recOwner+' 本场自动录音？请先确认双方同意、Mac 已授权并会保持唤醒。')) {
    request(b.dataset.rec);
   }
  }));
  window.addEventListener('pagehide', () => clearTimeout(timer));
 }
})();
