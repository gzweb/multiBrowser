'use strict'
const $ = id => document.getElementById(id)
const icons = {
  globe:'M22 12a10 10 0 1 1-20 0 10 10 0 1 1 20 0 M2 12h20 M12 2c6 6 6 14 0 20-6-6-6-14 0-20',
  shield: 'M12 2l8 3v6c0 5.1-3.4 8.8-8 11-4.6-2.2-8-5.9-8-11V5z M8 12l3 3 5-6',
  grid: 'M3 4h7v7H3z M14 4h7v7h-7z M3 15h7v6H3z M14 15h7v6h-7z',
  run: 'M22 12a10 10 0 1 1-20 0 10 10 0 1 1 20 0 M10 8l6 4-6 4z',
  idle: 'M22 12a10 10 0 1 1-20 0 10 10 0 1 1 20 0 M9 9h6v6H9z',
  folder: 'M3 6a2 2 0 0 1 2-2h5l2 3h7a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z M4 10h16',
  help: 'M22 12a10 10 0 1 1-20 0 10 10 0 1 1 20 0 M9 9a3 3 0 1 1 5 2.3c-1.5 1-2 1-2 2.7 M12 17h.01',
  refresh: 'M20 10a8 8 0 1 0-2 8 M20 4v6h-6',
  route: 'M5 8a3 3 0 1 0 0-6 3 3 0 1 0 0 6 M19 22a3 3 0 1 0 0-6 3 3 0 1 0 0 6 M8 5h8a3.5 3.5 0 0 1 0 7H8a3.5 3.5 0 0 0 0 7h8',
  import: 'M12 3v12 M7 10l5 5 5-5 M4 15v4a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-4',
  plus: 'M5 12h14 M12 5v14', close: 'M6 6l12 12M6 18L18 6',
  search: 'M18 10a7.5 7.5 0 1 1-15 0 7.5 7.5 0 1 1 15 0 M16 16l5 5',
  stop: 'M5 5h14v14H5z', play: 'M6 4l14 8-14 8z',
  user: 'M16 8a4 4 0 1 1-8 0 4 4 0 1 1 8 0 M5 21v-1a6 6 0 0 1 6-6h2a6 6 0 0 1 6 6v1',
  edit: 'M4 16L17 3a2 2 0 0 1 3 3L7 19l-4 1z M14 6l4 4',
  trash: 'M3 6h18 M10 3h4 M5 6l1 14a1 1 0 0 0 1 1h10a1 1 0 0 0 1-1l1-14 M10 10v7 M14 10v7',
  lock: 'M5 10h14v11H5z M8 10V7a4 4 0 1 1 8 0v3 M12 15v2',
  check: 'M4 12l5 5L20 6', test: 'M2 12h5l3-8 4 16 3-8h5',
  arrow: 'M6 18L18 6 M7 6h11v11'
}
function icon(name) {
  const ns = 'http://www.w3.org/2000/svg'
  const svg = document.createElementNS(ns,'svg')
  svg.setAttribute('viewBox','0 0 24 24')
  svg.setAttribute('aria-hidden','true')
  const path = document.createElementNS(ns,'path')
  path.setAttribute('d',icons[name])
  svg.append(path)
  return svg
}
function el(tag, cls, value) {
  const node = document.createElement(tag)
  node.className = cls || ''
  if (value !== undefined) node.textContent = value
  return node
}
document.querySelectorAll('[data-ico]').forEach(n => n.replaceWith(icon(n.dataset.ico)))
const types = { clash: 'Clash Verge', http: 'HTTP', socks5: 'SOCKS5' }
const states = {idle:'未运行',starting:'启动中',running:'运行中',stopping:'关闭中'}
let store = {profiles:[],clash:{port:0},chrome:true,limit:10}
let current = 'all', filtered = [], selected = new Set(), checks = new Map()
let timer, refreshTimer, serial = 0
let mode = 'new', editing, route = 'clash', importing = false, saving = false
const active = p => p.state !== 'idle'
const number = i => String(i).padStart(3,'0')
function notify(msg, bad=false) {
  clearTimeout(timer)
  $('toast').textContent = msg
  $('toast').classList.toggle('error',bad)
  $('toast').hidden = false
  timer = setTimeout(() => { $('toast').hidden = true },bad ? 5300 : 2600)
}
function errText(err) {
  const text = String(err && err.message || err)
  return /[\u4e00-\u9fff]/.test(text) ? text : '操作失败，请重试。'
}
async function invoke(action, data={}) {
  const seq = ++serial
  const json = await window.webkit.messageHandlers.local.postMessage(JSON.stringify({action,...data}))
  if (seq === serial) {
    store = JSON.parse(json)
    paint()
  } else refreshSoon()
}
function refreshSoon() {
  clearTimeout(refreshTimer)
  refreshTimer = setTimeout(() => invoke('state').catch(e => notify(errText(e),true)),90)
}
async function act(action, data, message) {
  try {
    await invoke(action,data)
    if (message) notify(message)
  } catch (e) { notify(errText(e),true); refreshSoon() }
}
function switchView(key) {
  current = key
  selected.clear()
  $('query').value = ''
  $('kind').value = ''
  paint()
  document.querySelector('.tablebox').scrollTop = 0
}
function nav(target,key,title,count,glyph) {
  const b = el('button',key===current?'current':'')
  b.title = title
  b.append(icon(glyph),el('span','nav-text',title),el('span','count',count))
  b.onclick = () => switchView(key)
  $(target).append(b)
  if (current===key) $('title').textContent = title
}
function paint() {
  const all = store.profiles, used = all.filter(active).length
  const groups = new Map()
  all.forEach(p => groups.set(p.group,(groups.get(p.group)||0)+1))
  if (current.startsWith('g:') && !groups.has(current.slice(2))) current = 'all'
  $('views').replaceChildren()
  nav('views','all','全部环境',all.length,'grid')
  nav('views','active','运行中',used,'run')
  nav('views','idle','未运行',all.length-used,'idle')
  $('groups').replaceChildren()
  $('group-options').replaceChildren()
  const names = [...groups.keys()].sort((a,b) => a.localeCompare(b,'zh-CN'))
  for (const name of names) {
    nav('groups','g:'+name,name||'未分组',groups.get(name),'folder')
    if (name) $('group-options').append(new Option(name,name))
  }
  if (!names.length) $('groups').append(el('p','muted-group','暂无分组'))
  $('used').textContent = '已占用 '+used+' / '+store.limit
  $('meter').replaceChildren(...Array.from({length:store.limit},(_,i) => el('i',i<used?'lit':'')))
  $('local-port').textContent = store.clash.port ? '本机端口 '+store.clash.port : '未识别端口'
  $('available').textContent = store.nodes?.length ? store.nodes.length+' 条节点线路' : '未读到节点'
  $('available').title = store.nodeWarning || '从本机 Clash 读取的节点数量，未测公网出口。'
  $('local-port').title = store.clash.source+'，不代表连通状态'
  const defaultKey = store.engineDefault || 'stable'
  const localEngine = (store.engines||[]).find(item=>defaultKey==='stable'?item.family==='stable' && item.system:item.key===defaultKey)
  $('browser').textContent = localEngine?'默认 · '+localEngine.title+' '+localEngine.version:'请在内核管理中选择默认版本'
  $('warnings').hidden = store.chrome
  const paused = all.filter(p=>p.health?.paused)
  const changed = all.filter(p=>p.health?.previousRegion)
  const attention = paused[0] || changed[0]
  $('proxy-alert').hidden = !attention
  $('proxy-alert-text').textContent = paused.length ?
    paused.length+' 个环境已暂停代理转发，浏览器窗口仍保留。':
    changed.length+' 个环境的出口地区与上次不同，请核对。'
  $('proxy-alert-open').onclick = () => { if(attention) openSheet('fingerprint',attention) }
  $('warnings').textContent = '没有可用内核。请在左侧「内核管理」中导入或安装。'
  const q = $('query').value.trim().toLowerCase()
  const kind = $('kind').value
  filtered = all.map((p,i)=>({...p,index:p.number??i+1,actual:p.livePort || p.port || store.clash.port})).filter(p =>
    (current==='all' || current==='active' && active(p) || current==='idle' && !active(p) || current==='g:'+p.group) &&
    (!kind || p.kind===kind) &&
    (!q || [p.name,p.group,p.node||'',types[p.kind],p.host,p.node?'':String(p.actual),number(p.index),p.engine?.title||''].some(s=>s.toLowerCase().includes(q))))
  $('total').textContent = filtered.length
  $('summary').textContent = filtered.length===all.length?'共 '+all.length+' 个环境':'显示 '+filtered.length+' / '+all.length+' 个环境'
  $('rows').replaceChildren(...filtered.map(row))
  window.updateWindowTool?.()
  if (mode==='fingerprint' && editing && $('sheet').open) {
    drawFingerprint(all.find(p=>p.id===editing.id))
  }
  $('empty').hidden = !!filtered.length
  $('empty').querySelector('h2').textContent = all.length ? '没有符合条件的环境' : '创建第一个浏览器环境'
  $('empty').querySelector('p').textContent = all.length ? '试试其他分组或搜索条件。' : '每个环境独立保存登录状态、浏览数据和代理配置。'
  $('empty-action').textContent = all.length ? '查看全部环境' : '新建环境'
  syncSelection()
}
function row(p) {
  const tr = el('tr')
  tr.dataset.id = p.id
  const cell = (cls,text) => { const td = el('td',cls,text); tr.append(td); return td }
  const cb = el('input')
  cb.type='checkbox'
  cb.setAttribute('aria-label','选择 '+p.name)
  cb.onchange = () => { if (cb.checked) selected.add(p.id); else selected.delete(p.id); syncSelection() }
  cell().append(cb)
  const serialCell=cell('number',number(p.index))
  serialCell.style.color=p.color
  serialCell.title='固定编号 '+number(p.index)
  const identity = el('div','cell'), detail = el('div','details')
  const major=p.engine?.key?.split('@')[1]?.split('.')[0]
  const engineLabel=p.engine?.problem?'内核待处理':major?'内核 '+major:''
  detail.append(el('strong','name',p.name),el('small',p.engine?.problem?'engine-error':'',[p.group||'未分组',engineLabel].filter(Boolean).join(' · ')))
  detail.title = [p.name,p.engine?.title,p.engine?.problem].filter(Boolean).join(' · ')
  const avatar=el('div','avatar',Array.from(p.name)[0].toUpperCase())
  avatar.style.backgroundColor=p.color
  avatar.style.color='white'
  identity.append(avatar,detail)
  const files=el('button','icon files')
  files.type='button'
  files.title='打开本环境的默认下载目录'
  files.setAttribute('aria-label',files.title)
  files.append(icon('folder'))
  files.onclick=()=>act('downloads',{id:p.id})
  identity.append(files)
  cell().append(identity)
  const info = el('div','details'), type = el('div','type',types[p.kind])
  if (p.auth) type.append(icon('lock'))
  const host = p.host.includes(':')?'['+p.host+']':p.host
  const label = p.actual?host+':'+p.actual:'未识别端口'
  if(p.kind==='clash'){
    const choose=el('button','node-link',p.node?'换节点':'选节点')
    choose.disabled=active(p)||p.busy
    choose.title=active(p)?'请先关闭环境再修改节点':'为本环境指定 Clash 节点'
    choose.onclick=()=>{ openSheet('edit',p);chooseRoute('fixed',true) }
    type.append(choose)
  }
  info.append(type,el('small',p.node?'pinned':'',p.node||label))
  info.title = p.node || (label+(p.port?'':' · 自动')+(p.auth?' · 已保存认证':''))
  cell().append(info)
  const paused = p.health?.paused, review = (p.report?.needsReview||p.changedDevice) && p.state==='running'
  const cls = p.problem||paused?'error':review?'wait':p.state==='running'?'running':active(p)?'wait':''
  const badge = el('span','pill '+cls,paused?'已暂停':p.problem?'异常':review?'需复查':states[p.state])
  if (paused || review) { badge.title = p.health?.reason || (p.changedDevice?'实测特征有变化，查看指纹档案':'查看体检差异'); badge.onclick = () => openSheet('fingerprint',p) }
  if (p.needsAuthentication) {badge.textContent='待认证'; badge.className='pill wait';badge.title='编辑环境，重新设置代理认证'}
  if (p.problem) { badge.title = p.problem; badge.onclick = () => notify(p.problem,true) }
  const fp = el('button','link fp-link'+(p.usingCachedRegion?' cached':''))
  fp.type = 'button'
  fp.title = p.usingCachedRegion?'查看环境指纹，代理地区沿用上次匹配结果':
    p.region?'查看环境指纹 · '+p.region.country+' · '+p.region.timeZone:'查看环境指纹'
  fp.setAttribute('aria-label','查看 '+p.name+' 的环境指纹')
  fp.append(icon('globe'),p.usingCachedRegion?'指纹缓存':'查看指纹')
  fp.onclick = () => openSheet('fingerprint',p)
  cell().append(badge,fp)
  const actions = el('div','actions')
  function button(cls,glyph,title,fn,disabled=false,name='') {
    const b = el('button',cls)
    b.title = title
    b.setAttribute('aria-label',title)
    b.append(icon(glyph))
    if (name) b.append(name)
    b.disabled = disabled
    b.onclick = fn
    actions.append(b)
    return b
  }
  if (!active(p)) {
    if(p.needsAuthentication) button('start','edit','重新设置代理认证',()=>openSheet('edit',p),p.busy,'设置')
    else if(p.engine?.problem) button('start','edit',p.engine.problem,()=>openSheet('edit',p),p.busy,'内核')
    else button('start','play','启动环境',()=>act('start',{ids:[p.id]}),!store.chrome||p.busy,'启动')
  } else {
    button('focus','arrow','前往浏览器窗口',()=>act('focus',{id:p.id}),p.state!=='running','前往')
    button('icon red','stop','关闭环境',()=>act('stop',{ids:[p.id]}),p.state==='stopping')
  }
  const result = paused ? null : checks.get(p.id)
  const status = result ? (result.ok?'ok':'bad') : ''
  const test = button('icon '+status,p.busy?'refresh':result && result.ok?'check':'test',
    p.busy?'检测中…':(result?result.message+' · ':'')+'检测代理，尝试连接 example.com:443',
    async () => {
      try {
        test.disabled = true
        await invoke('check',{id:p.id})
        checks.set(p.id,{ok:true,message:'代理隧道可用'})
        notify(p.name+' · 代理隧道可用')
      } catch (e) {
        checks.set(p.id,{ok:false,message:errText(e)})
        notify(errText(e),true)
      } finally { refreshSoon() }
    },p.busy || p.state==='starting' || p.state==='stopping' || paused || p.health?.checking)
  if (p.busy) test.firstChild.classList.add('spin')
  button('icon','edit','编辑环境',()=>openSheet('edit',p),active(p)||p.busy)
  button('icon red','trash','删除环境',()=>openSheet('delete',p),active(p)||p.busy)
  cell().append(actions)
  return tr
}
function syncSelection() {
  const visible = new Set(filtered.map(p=>p.id))
  selected = new Set([...selected].filter(id=>visible.has(id)))
  for (const node of $('rows').children) {
    const yes = selected.has(node.dataset.id)
    node.classList.toggle('selected',yes)
    node.querySelector('input').checked = yes
  }
  $('all').disabled = !filtered.length
  $('all').checked = !!filtered.length && selected.size===filtered.length
  $('all').indeterminate = !!selected.size && selected.size<filtered.length
  $('batch').hidden = !selected.size
  $('chosen').textContent = '已选 '+selected.size+' 个'
  $('start-many').disabled = !store.chrome || !filtered.some(p=>selected.has(p.id)&&!active(p)&&!p.busy&&!p.engine?.problem&&!p.needsAuthentication)
  $('stop-many').disabled = !filtered.some(p=>selected.has(p.id)&&active(p))
}
$('all').onchange = () => { selected = new Set($('all').checked?filtered.map(p=>p.id):[]); syncSelection() }
$('clear').onclick = () => {selected.clear();syncSelection()}
$('start-many').onclick = () => act('start',{ids:[...selected]})
$('stop-many').onclick = () => act('stop',{ids:[...selected]})
$('query').oninput = paint
$('kind').onchange = paint
$('refresh').onclick = async () => { checks.clear();await reloadNodes();notify(store.nodeWarning||('已刷新本机端口和 '+(store.nodes||[]).length+' 条线路'),!!store.nodeWarning) }
$('new').onclick = () => openSheet('new')
$('bulk').onclick = () => openSheet('generate')
$('guide').onclick = () => openSheet('guide')
async function runAudit() {
  $('audit').disabled=true
  try {
    const reply=await window.webkit.messageHandlers.local.postMessage(JSON.stringify({action:'audit'}))
    const local=JSON.parse(reply)
    const audit=local.audit||[]
    const names=new Map(local.profiles.map(p=>[p.id,p.name]))
    const count=s=>audit.filter(row=>row.state===s).length
    const issues=count('warning')
    const pending=count('pending')+count('new')
    const summary=issues?'有 '+issues+' 个环境需要检查': !audit.length?'暂无可检查的环境':
      pending?'已检查 '+audit.length+' 个环境，'+pending+' 个待启动或复检':'本次检查未发现目录冲突'
    $('audit-lead').classList.toggle('warn',!!issues)
    $('audit-lead').classList.toggle('pending',!issues && (pending>0 || !audit.length))
    $('audit-lead').replaceChildren(icon(issues?'help':pending||!audit.length?'idle':'shield'),summary)
    $('audit-counts').textContent='运行中已核对 '+count('live')+' 个 · 已关闭且目录正常 '+count('ready')+' 个 · 待验证 '+pending+' 个'
    const labels={live:'进程已核对',ready:'目录已核对',warning:'需检查',pending:'待复检',new:'待首次启动'}
    const priority={warning:0,live:1,pending:2,new:3,ready:4}
    const list=audit.sort((a,b)=>priority[a.state]-priority[b.state]).map(row=>{
      const entry=el('div','audit-row')
      const text=el('div')
      text.append(el('strong','',names.get(row.id)),el('p','',row.reason))
      entry.append(el('span','result '+row.state,labels[row.state]),text)
      return entry
    })
    $('audit-list').replaceChildren(...list)
    $('audit-list').hidden=!list.length
    if(!$('sheet').open)openSheet('audit')
  } catch (e) {notify(errText(e),true)}
  finally {$('audit').disabled=false}
}
$('audit').onclick=runAudit
$('empty-action').onclick = () => store.profiles.length ? switchView('all') : openSheet('new')

let routeChoice = 'default', pickedNode = '', loadingNodes = false
const dedicated = () => route==='clash' && routeChoice!=='default'
async function reloadNodes() {
  if (loadingNodes) return
  loadingNodes=true
  $('refresh-nodes').disabled=true
  try { await invoke('nodes') }
  catch (err) { store.nodeWarning=errText(err) }
  finally {
    loadingNodes=false
    $('refresh-nodes').disabled=false
    if ($('sheet').open && dedicated()) {
      const pos = $('node-list').scrollTop
      drawNodes()
      $('node-list').scrollTop=pos
    }
  }
}
function chooseRoute(choice,focus=false) {
  routeChoice = choice
  $('clash-routes').hidden = route!=='clash'
  $('assign').hidden = mode!=='generate'
  for (const n of $('routing').children) {
    const on = n.dataset.choice===choice
    n.classList.toggle('active',on)
    n.setAttribute('aria-pressed',String(on))
  }
  $('node-area').hidden = !dedicated()
  for(const id of ['endpoint','auth-line','route-help']) $(id).hidden=dedicated()
  $('creds').hidden = dedicated() || $('auth').value!=='replace'
  if(dedicated()){
    $('node-filter').value = ''
    drawNodes()
    if (focus) $('node-filter').focus()
    const selectedRow=$('node-list').querySelector('.on')
    if(selectedRow) $('node-list').scrollTop=Math.max(0,selectedRow.offsetTop-$('node-list').offsetTop-40)
  }
  if (mode==='generate') drawRange()
}
function nodeOptions() {
  const q = $('node-filter').value.trim().toLowerCase()
  const assigned = new Map()
  for (const p of store.profiles) {
    if (p.node && p.id!==editing?.id) assigned.set(p.node,(assigned.get(p.node)||0)+1)
  }
  const visible = (store.nodes||[]).filter(n=>!q||n.toLowerCase().includes(q))
  const unused = visible.filter(n=>!assigned.has(n))
  return {visible,unused,assigned}
}
function drawNodes(){
  const {visible,unused,assigned} = nodeOptions()
  const spread=routeChoice==='distinct'
  const shown=spread?unused:visible
  const wanted=Number($('count').value)
  const total=store.nodes?.length||0
  const warning=store.nodeWarning
  $('node-warning').textContent=warning||''
  $('node-warning').hidden=!warning
  $('node-count').textContent= spread?'筛选后可分配 '+unused.length+' 条':'显示 '+shown.length+' / '+total+' 条线路'
  $('node-mode').textContent=spread?'跳过已绑定节点':'点击选择一条线路'
  const rows=shown.map((name,index)=>{
    const item = el(spread?'div':'button','node')
    if (!spread) item.type='button'
    const on=spread?index<wanted:name===pickedNode
    item.classList.toggle('on',on)
    if (!spread) item.setAttribute('aria-pressed',String(on))
    item.append(spread?el('span','order',String(index+1)):el('span','radio'),el('span','label',name))
    if(assigned.has(name))item.append(el('span','hint','已绑定 '+assigned.get(name)))
    if(!spread)item.onclick=()=>{
      pickedNode=name
      const pos=$('node-list').scrollTop
      drawNodes()
      $('node-list').scrollTop=pos
      $('form-error').hidden=true
    }
    return item
  })
  if(!shown.length) rows.push(el('p','empty-nodes',loadingNodes?'正在读取本机节点…':total?'没有符合条件的线路。':'请启动 Clash Verge，然后点「刷新节点」。'))
  $('node-list').replaceChildren(...rows)
  const missing = pickedNode && !store.nodes?.includes(pickedNode)
  $('node-summary').classList.toggle('invalid',Boolean(spread?wanted>unused.length:missing))
  $('node-summary').textContent=spread?(wanted>unused.length?'可用节点不足，请将创建数量调至 '+unused.length+' 以内，或调整搜索条件。':'将按上方顺序使用前 '+wanted+' 个未分配节点。'):
    missing?'原节点已不可用，请重新选择。':pickedNode?((mode==='generate'?'本批环境共用':'已选')+' · '+pickedNode):'尚未选择节点'
}
$('node-filter').oninput=drawNodes
$('refresh-nodes').onclick=()=>{checks.clear();reloadNodes()}
for(const b of $('routing').children)b.onclick=()=>{
  $('form-error').hidden=true
  chooseRoute(b.dataset.choice,true)
}

function revealCredentials() {
  $('creds').hidden = $('auth').value!=='replace'
  if ($('creds').hidden) { $('username').value='';$('pass').value='' }
}
function changeRoute(kind,reset) {
  route = kind
  for (const n of $('types').children) {
    n.classList.toggle('active',n.dataset.type===kind)
    n.setAttribute('aria-pressed',String(n.dataset.type===kind))
  }
  const clash = kind==='clash'
  if (reset) {
    $('host').value = clash?'127.0.0.1':''
    $('port').value = ''
    $('auth').value = clash?'none':'replace'
    $('username').value='';$('pass').value=''
    revealCredentials()
  }
  $('host').disabled = clash
  $('port-label').textContent = clash?'混合端口':'端口'
  $('port').placeholder = clash?(store.clash.port?'自动 · '+store.clash.port:'请手动填写'):'1 – 65535'
  $('route-help').textContent = clash?'留空会在启动时读取 Clash Verge 端口。共用端口时，出口由 Clash 规则决定。':
    kind==='http'?'支持 HTTP 代理的 Basic 认证，以及通过 CONNECT 隧道访问 HTTPS 网站。':
    '支持 SOCKS5 用户名密码认证。浏览器的域名请求会交给代理解析。'
  $('keep').disabled = !editing?.auth || kind!==editing.kind
  if(reset) chooseRoute('default')
}
for(const b of $('types').children) b.onclick=()=>{if(route!==b.dataset.type) changeRoute(b.dataset.type,true)}
$('auth').onchange = revealCredentials
function drawRange() {
  const start = Number($('first').value), count=Number($('count').value)
  const prefix = $('name').value.trim()||'环境'
  $('preview').textContent = '预览  '+prefix+' '+number(start)+'  至  '+prefix+' '+number(start+count-1)+(dedicated() && routeChoice==='distinct'?' · 依次分配不同节点':' · 使用相同代理设置')
}
for(const id of ['name','count','first']) $(id).oninput = ()=>{drawRange();if(dedicated())drawNodes()}
const localTime = seconds => seconds ? new Date(seconds*1000).toLocaleTimeString('zh-CN',{hour12:false}) : '尚未检查'
const reportStates = {pass:'通过',mismatch:'不一致',missing:'未获取',info:'未核验'}
const pendingInspections = new Set()
function drawHealth(p) {
  const h = p.health || {}, report = p.report, running = p.state==='running'
  const pending = h.inspecting || pendingInspections.has(p.id)
  $('health-name').textContent = p.name
  $('health-mode').textContent = p.strictProxy?'严格保护':'标准保护'
  $('health-connection').className = h.paused?'paused':!running?'idle':p.usingCachedRegion||h.previousRegion?'notice':''
  $('health-network').textContent = h.paused?'代理转发已暂停':!running?states[p.state]:
    p.usingCachedRegion?'代理可用 · 地区使用缓存':h.previousRegion?'出口地区与上次不同':'代理保护中'
  const network = '连接检查 '+localTime(h.checkedAt)+' · 地区核对 '+localTime(h.regionAt)
  $('health-message').textContent = h.reason || (!running?p.engine?.problem||p.problem||'启动后自动核验，重新体检可检查浏览器的请求语言。':
    (h.previousRegion?'上次 '+h.previousRegion+'。':'')+network)
  const rows = report?.rows || []
  const passed = rows.filter(r=>r.state==='pass').length
  $('health-verdict').textContent = pending?'正在体检…':!report?'等待实测':
    passed+' / '+rows.length+' 项通过 · '+localTime(report.checkedAt)
  $('health-results').hidden = !rows.length
  $('health-list').replaceChildren(...rows.map(r=>{
    const tr=el('tr',r.state)
    tr.append(el('td','',r.label),el('td','',r.expected),el('td','',r.actual),el('td','',reportStates[r.state]))
    return tr
  }))
  $('inspect-now').textContent = h.paused?'复检并恢复':'重新体检'
  $('inspect-now').disabled = !running || !!pending || !!h.checking
  $('inspect-location').hidden = !running || !!h.paused || p.options?.blocked?.includes('geolocation')
  $('record-tab').textContent = p.changedDevice?'指纹档案与变更 · 有更新':'指纹档案与变更'
  $('inspect-location').disabled = !!pending || !!h.checking
  $('health-hint').textContent = h.paused?'上表为暂停前的体检结果。只有代理可用且出口地区恢复后，才会重新放行。':
    running?'复检会短暂打开本机页面。核验定位时，请在 Chrome 中选择本次允许。WebRTC 只核对启动参数。':''
}
async function inspectCurrent(location) {
  const p = store.profiles.find(row=>row.id===editing?.id)
  if (!p || pendingInspections.has(p.id)) return
  pendingInspections.add(p.id)
  $('health-error').hidden = true
  drawHealth(p)
  try {
    await invoke('inspectFingerprint',{id:p.id,location,resume:!!p.health?.paused})
    checks.delete(p.id)
  } catch (e) {
    if (mode==='fingerprint' && editing?.id===p.id) {
      $('health-error').textContent = errText(e)
      $('health-error').hidden = false
    }
  } finally {
    pendingInspections.delete(p.id)
    refreshSoon()
  }
}
$('inspect-now').onclick = ()=>inspectCurrent(false)
$('inspect-location').onclick = ()=>inspectCurrent(true)
function drawFingerprint(p) {
  const fp = p?.fingerprint, region = p?.displayRegion || p?.region
  const details = mode==='fingerprint'
  $('health-panel').hidden = !details
  $('protection-options').hidden = !['new','edit','generate','paste'].includes(mode)
  if (details && p) drawHealth(p)
  $('fingerprint-panel').hidden = !['new','generate','paste','edit','fingerprint'].includes(mode)
  $('fp-values').replaceChildren()
  $('fp-state').classList.toggle('cached',!!p?.usingCachedRegion)
  $('fp-state').textContent = !fp?'创建时自动生成':p.state==='starting'?'正在匹配地区':
    p.health?.paused?'代理已暂停':p.usingCachedRegion?'沿用上次地区':!region?'启动时匹配地区':p.state==='running'?'已匹配代理':'已保存'
  if (fp) {
    const field = (key,value) => $('fp-values').append(el('dt','',key),el('dd','',value))
    if (details) field('环境名称',p.name)
    field('指纹编号',fp.id.slice(0,8))
    field('浏览器内核',p.engine?.title || '跟随管理器默认')
    if(p.engine?.protocolVersion) field('调试协议','CDP '+p.engine.protocolVersion)
    if(p.engine?.adjustments?.length) field('兼容调整',p.engine.adjustments.join('，'))
    field('启动窗口',fp.width+' × '+fp.height+' px')
    field('网页配色',fp.scheme==='dark'?'深色':'浅色')
    field('地区模式',presetTitle(p.options?.preset))
    field('已阻止',blockedTitle(p.options?.blocked))
    if(p.region && p.options?.preset!=='automatic') field('实际代理出口',p.region.country+' · '+p.region.timeZone)
    if (details || region) {
      field('国家或地区',region?.country || '待匹配')
      field('时区',region?.timeZone || '跟随代理')
      field('网页语言',region?.language || '跟随代理')
      field('大致位置',region?'纬度 '+region.latitude.toFixed(1)+'° · 经度 '+region.longitude.toFixed(1)+'°':'跟随代理')
    }
  }
  $('fp-note').textContent = p?.usingCachedRegion?'本次查询失败，沿用已保存的地区。请检查代理后重新启动。':
    details?'网站访问位置需要许可。启用固定地区时，代理保护依然检查实际出口。':
    mode==='edit'?'编辑会保留固定指纹。更换代理、节点或认证后，下次启动时重新匹配地区。':
    '窗口尺寸和配色独立保存。会通过代理向 ipwho.is 查询出口地区，失败时使用 ipapi.co。'
}
function openSheet(next,p) {
  $('toast').hidden = true
  editing = p || null
  importing = next==='generate' || next==='paste'
  $('form').reset()
  $('strict-proxy').checked = !!p?.strictProxy
  prepareEditor(p)
  $('color-line').hidden=!['new','edit','generate','paste'].includes(next)
  $('tag-color').value=String(p?.tagColor??-1)
  $('health-error').hidden = true
  $('form-error').hidden = true
  $('form-error').textContent = ''
  $('data').classList.remove('revealed')
  $('data').value = ''
  $('lines').textContent = '0 条记录'
  $('group').value = p?.group ?? (current.startsWith('g:')?current.slice(2):'')
  $('name').value = p?.name || (importing?'环境':'')
  $('host').value = p?.host || '127.0.0.1'
  $('port').value = p?.port || ''
  $('keep').hidden = !p?.auth
  $('auth').value = p?.auth?'keep':p?.needsAuthentication?'replace':'none'
  $('victim').textContent = p?.name || ''
  changeRoute(p?.kind||'clash',false)
  revealCredentials()
  drawRange()
  pickedNode = p?.node || ''
  routeChoice = pickedNode?'fixed':'default'
  showMode(next)
  $('sheet').showModal()
  chooseRoute(routeChoice)
  if(['new','edit','generate','paste'].includes(next)) reloadNodes()
  if (['new','edit','generate'].includes(next)) $('name').focus()
  else $('cancel').focus()
}
function showMode(next) {
  mode = next
  $('sheet-title').textContent = {new:'新建环境',edit:'编辑环境',fingerprint:'指纹体检',delete:'删除环境',guide:'使用指南',audit:'本机隔离自检',generate:'批量导入',paste:'批量导入'}[mode]
  drawFingerprint(editing)
  $('editor').hidden = !['new','edit','generate'].includes(mode)
  $('import-tabs').hidden = !importing
  $('generate').classList.toggle('active',mode==='generate')
  $('paste').classList.toggle('active',mode==='paste')
  $('amount').hidden = mode!=='generate'
  $('name-label').textContent = mode==='generate'?'名称前缀':'环境名称'
  $('pasted').hidden = mode!=='paste'
  $('confirm').hidden = mode!=='delete'
  $('manual').hidden = mode!=='guide'
  $('audit-panel').hidden = mode!=='audit'
  $('submit').hidden = ['guide','audit','fingerprint'].includes(mode)
  $('cancel').textContent = $('submit').hidden?'知道了':'取消'
  $('submit').textContent = {new:'创建环境',edit:'保存修改',delete:'确认删除',generate:'批量创建',paste:'导入配置'}[mode]||''
  $('submit').classList.toggle('danger',mode==='delete')
  $('form-error').hidden = true
  document.querySelector('.modal-content').scrollTop=0
}
$('generate').onclick = () => showMode('generate')
$('paste').onclick = () => showMode('paste')
$('show').onchange = () => $('data').classList.toggle('revealed',$('show').checked)
const importLines = () => $('data').value.split(/\r\n?|\n/).filter(l=>l.trim())
$('data').oninput = () => { $('lines').textContent = importLines().length+' 条记录' }
function clearPrivate() {
  for (const name of ['username','pass','data']) $(name).value=''
  $('form').reset()
  editing = null
}
$('sheet').oncancel = e => { if(saving)e.preventDefault() }
$('sheet').onclose = clearPrivate
document.querySelectorAll('.cancel').forEach(b=>b.onclick=()=>{ if (!saving) $('sheet').close() })

function parseLine(line,index) {
  const delim = line.includes('\t')?'\t':','
  const fields = []
  let quoted = false, ended = false, field=''
  const fail = message => { throw new Error('第 '+(index+1)+' 条记录：'+message) }
  for (let i=0;i<line.length;i++) {
    const c = line[i]
    if (quoted) {
      if (c==='"') {
        if (line[i+1]==='"') {field+='"';i++}
        else {quoted=false;ended=true}
      } else field+=c
    } else if (c===delim) {fields.push(field);field='';ended=false}
    else if (c==='"' && field==='' && !ended) quoted=true
    else if (ended || c==='"') fail('请检查双引号。')
    else field+=c
  }
  if (quoted) fail('缺少结束双引号。')
  fields.push(field)
  if(fields.length<2 || fields.length>8) fail('请检查列数和分隔符。')
  const [name,rawKind,host='',rawPort='',username='',password='',group='',node=''] = fields
  const kind = rawKind.trim().toLowerCase()
  if (!Object.hasOwn(types,kind)) fail('类型应为 clash、http 或 socks5。')
  if (kind==='clash' && !['','localhost','127.0.0.1'].includes(host.trim().toLowerCase())) fail('Clash 主机须留空或为本机。')
  if(node && (kind!=='clash'||username||password||rawPort.trim())) fail('节点仅适用于 Clash，端口及认证信息须留空。')
  return {name,kind,host,port:readPort(rawPort,kind,fail),username,password,group,node:node||undefined,auth:(username||password)?'replace':'none'}
}
function readPort(value,kind,fail) {
  if (!value.trim() && kind==='clash') return 0
  if (!/^\d{1,5}$/.test(value.trim()) || Number(value)<1 || Number(value)>65535) fail('请填写 1 到 65535 的端口。')
  return Number(value)
}
function drafts() {
  if (mode==='paste') {
    const lines=importLines()
    if (lines.length<1 || lines.length>500) throw new Error('请粘贴 1 到 500 条配置。')
    return lines.map(parseLine)
  }
  const value = {name:$('name').value.trim(),group:$('group').value.trim(),kind:route,host:$('host').value.trim(),
    port:dedicated()?0:readPort($('port').value,route,m=>{throw new Error(m)}),auth:dedicated()?'none':$('auth').value}
  if(dedicated() && routeChoice==='fixed') {
    if (!pickedNode || !store.nodes?.includes(pickedNode)) throw new Error('请先选择可用的 Clash 节点。')
    value.node = pickedNode
  }
  if(!value.name) throw new Error('请填写环境名称。')
  if(editing) value.id=editing.id
  if(value.auth==='replace') {
    value.username=$('username').value
    value.password=$('pass').value
  }
  if (mode!=='generate') return [value]
  const count=Number($('count').value), first=Number($('first').value)
  if(!Number.isInteger(count)||count<1||count>500||!Number.isInteger(first)||first<1||first>99999) throw new Error('创建数量为 1 到 500，起始编号为 1 到 99999。')
  const distinct = dedicated() && routeChoice==='distinct'
  const choices = distinct ? nodeOptions().unused : []
  if (distinct && count>choices.length) throw new Error('当前可分配 '+choices.length+' 个节点，请减少数量或调整搜索条件。')
  return Array.from({length:count},(_,i)=>({...value,name:value.name+' '+number(first+i),node:distinct?choices[i]:value.node}))
}
$('form').onsubmit = async e => {
  e.preventDefault()
  if (saving || $('submit').hidden) return
  saving=true
  $('submit').disabled=true
  $('form-error').hidden=true
  try {
    let msg
    const saved = editing?.id
    if(mode==='delete') {
      await invoke('delete',{id:saved})
      msg='已删除环境'
    } else {
      const options=readOptions('editor')
      const rows=drafts().map(p=>({...p,tagColor:Number($('tag-color').value),strictProxy:$('strict-proxy').checked,options}))
      await invoke('save',{drafts:rows})
      msg=editing?'已保存修改':'已创建 '+rows.length+' 个环境'
    }
    if (saved) checks.delete(saved)
    $('sheet').close()
    if(!saved) {
      switchView('all')
      const box = document.querySelector('.tablebox')
      box.scrollTop=box.scrollHeight
    } else paint()
    notify(msg)
  } catch(err) {
    $('form-error').textContent=errText(err)
    $('form-error').hidden=false
    $('form-error').scrollIntoView({block:'nearest'})
    refreshSoon()
  } finally { saving=false; $('submit').disabled=false }
}
document.addEventListener('keydown',e=>{
  if ($('sheet').open || $('utility').open || !e.metaKey) return
  if(e.key==='f'){e.preventDefault();$('query').select()}
  if(e.key==='n'){e.preventDefault();openSheet('new')}
})
invoke('nodes').catch(e=>notify(errText(e),true))
