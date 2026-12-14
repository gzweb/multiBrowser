'use strict'

// Window operations are scoped to the bridge's managed environment IDs.
// The manager never sends OS window IDs or browser tab addresses.
const winToggles=['floatingBar','pinned','collapsed','badges','dock','autoArrange','remember','shortcuts']
const winColors=['随固定编号分配','蓝色','青绿','橙色','紫色','红色','湖蓝','棕色','草绿','玫红','靛蓝']
winColors.forEach((name,i)=>$('tag-color').add(new Option(name,String(i-1))))
const layouts=[
  ['smart','智能','M2 2H22V22H2Z M2 12H22 M12 2V12 M9 12V22 M16 12V22'],
  ['two','双窗','M2 3H22V21H2Z M12 3V21'],
  ['four','四宫格','M2 2H22V22H2Z M12 2V22 M2 12H22'],
  ['six','六宫格','M1 3H23V21H1Z M8 3V21 M16 3V21 M1 12H23'],
  ['nine','九宫格','M2 2H22V22H2Z M9 2V22 M15 2V22 M2 9H22 M2 15H22'],
  ['main','主副窗','M2 2H22V22H2Z M15 2V22 M15 9H22 M15 15H22'],
  ['cascade','级联','M2 15V2H15 M6 19V6H19 M10 10H22V22H10Z'],
  ['custom','自定义','M2 2H22V22H2Z M2 10H22 M10 10V22 M16 10V22']
]
let winState,chosenLayout='smart',windowTicket=0
for (const [key,title,path] of layouts) {
  const b=el('button','win-tile')
  b.dataset.style=key
  const svg=icon('grid')
  svg.querySelector('path').setAttribute('d',path)
  b.append(svg,title)
  b.onclick=()=>chooseLayout(key)
  $('layout-choices').append(b)
}
function chooseLayout(style) {
  chosenLayout=style
  for(const b of $('layout-choices').children)b.setAttribute('aria-pressed',String(b.dataset.style===style))
  $('win-main-wrap').hidden=style!=='main'
  $('win-columns-wrap').hidden=$('win-rows-wrap').hidden=style!=='custom'
}
for(const b of $('window-tabs').children)b.onclick=()=>{
  for(const item of $('window-tabs').children) {
    item.classList.toggle('active',item===b)
    $('window-'+item.dataset.win).hidden=item!==b
  }
  const sync=b.dataset.win==='sync'
  $('window-save').hidden=sync
  $('sync-toggle').hidden=$('sync-state').hidden=!sync
  message()
}
const winKeyLabels=[...Array.from({length:9},(_,i)=>'切换槽位 '+(i+1)),'返回管理器','窗口排列','全部最小化','恢复窗口']
function fillHotKeys(keys) {
  $('win-key-options').replaceChildren(...winKeyLabels.map((title,index)=>{
    const label=el('label','',title),key=el('select')
    key.add(new Option('停用',''))
    for(const k of '1234567890ABCDEFGHIJKLMNOPQRSTUVWXYZ')key.add(new Option(k,k))
    key.value=keys[index]
    label.append(key)
    return label
  }))
}
$('win-default-keys').onclick=()=>{
  fillHotKeys('1234567890GMR'.split(''))
  $('win-modifier').value='option'
  $('win-shortcuts').checked=true
}
function fillWindowSettings(state) {
  const {options,screens}=state, plan=options.plan
  for(const name of winToggles)$('win-'+name).checked=options[name]
  for(const name of ['columns','rows','gap'])$('win-'+name).value=plan[name]
  $('win-screen').replaceChildren(new Option('当前显示器','-1'),new Option('分布到所有显示器','-2'),
    ...screens.map((box,i)=>new Option((i===0?'主显示器':'显示器 '+(i+1))+' · '+box.width+' × '+box.height,String(i))))
  $('win-screen').value=String(plan.display<screens.length?plan.display:-1)
  chooseLayout(plan.style)
  $('win-modifier').value=options.modifier
  fillHotKeys(options.keys)
}
function readWindowSettings() {
  const plan={style:chosenLayout,display:Number($('win-screen').value)}
  for(const name of ['columns','rows','gap']) {
    const n=$('win-'+name)
    if(!n.value||!n.checkValidity()||!Number.isInteger(Number(n.value))) throw new Error('行列数范围为 1–10，间距范围为 0–40。')
    plan[name]=Number(n.value)
  }
  const keys=[...$('win-key-options').querySelectorAll('select')].map(e=>e.value)
  const enabled=keys.filter(Boolean)
  if(enabled.length!==new Set(enabled).size) throw new Error('快捷键重复，请更改或停用冲突项。')
  const result={plan,keys,modifier:$('win-modifier').value}
  for (const name of winToggles)result[name]=$('win-'+name).checked
  return result
}
const syncKinds=['clicks','scroll','text']
const syncTextLabels={synced:'文字已同步',unmatched:'未找到输入框',hidden:'标签页不可见',
  edited:'跟随端已修改',notRetained:'页面未保留文字',loading:'输入时正在加载',unavailable:'输入未确认'}
let syncLeader='',syncFollowers=new Set()
function syncControls() {
  const active=!!winState.syncPlan, total=syncFollowers.size
  const available=$('sync-rows').querySelectorAll('input:not(:disabled)').length
  $('sync-count').textContent='跟随窗口 · 已选 '+total+' 个'
  $('sync-all').hidden=active || !available
  $('sync-all').textContent=total===available?'清空':'全选'
  const enabled=syncKinds.some(key=>$('sync-'+key).checked)
  $('sync-toggle').disabled=!active && (!syncLeader || !total || !enabled)
  $('sync-toggle').textContent=active?'停止同步':'开始同步'
  $('sync-toggle').classList.toggle('danger',active)
  $('sync-state').classList.toggle('syncing',active)
  $('sync-help').textContent=!$('sync-text').checked?
    '当前不复制搜索词。要联动百度搜索，请同时勾选「网页点击」和「搜索与文本输入」。':
    $('sync-clicks').checked?'可同步普通输入框和百度搜索词。按回车或点搜索按钮，各窗口会分别搜索。':
    '仅复制输入内容。同步提交百度搜索还需要勾选「网页点击」。'
  $('sync-state').textContent=active?'同步中 · '+(winState.syncPage || '原页')+' · '+total+' 个跟随窗口':
    !syncLeader || !total?'请至少选择一个跟随窗口':!enabled?'请至少选择一种操作':'1 个主控 → '+total+' 个跟随'
}
function syncRows(running,first) {
  const plan=winState.syncPlan, ready=running.filter(item=>!item.paused)
  const usable=id=>ready.some(item=>item.id===id)
  if(first || plan) {
    syncLeader=plan?.leader || ids.find(usable) || ready[0]?.id || ''
    syncFollowers=new Set(plan?.followers || ids)
    for(const key of syncKinds)$('sync-'+key).checked=plan?plan[key]:key!=='text'
  }
  if(!usable(syncLeader))syncLeader=ready[0]?.id || ''
  syncFollowers=new Set([...syncFollowers].filter(id=>id!==syncLeader && usable(id)))
  const leader=$('sync-leader')
  leader.replaceChildren(...ready.map(item=>new Option(number(item.number)+' '+item.name,item.id)))
  if(!ready.length)leader.add(new Option('暂无可用窗口',''))
  leader.value=syncLeader
  leader.disabled=!!plan || !ready.length
  for(const key of syncKinds)$('sync-'+key).disabled=!!plan
  const rows=running.filter(item=>item.id!==syncLeader).map(item=>{
    const row=el('label','win-row'),box=el('input'),chip=el('strong','',number(item.number))
    box.type='checkbox'
    box.value=item.id
    box.checked=syncFollowers.has(item.id)
    box.disabled=!!plan || item.paused
    box.onchange=()=>{
      if(box.checked)syncFollowers.add(item.id)
      else syncFollowers.delete(item.id)
      syncControls()
    }
    chip.style.backgroundColor=item.color
    const tracked=plan?.text && box.checked
    const input=tracked?item.textStatus:null
    const problem=input && !['synced','edited'].includes(input)
    const detail=tracked?(syncTextLabels[input] || '等待输入'):'槽位 '+item.slot
    row.append(box,chip,el('span','win-name',item.name),
      el('span',item.paused || problem?'engine-error':'win-slot',item.paused?'代理暂停':detail))
    return row
  })
  if(!rows.length)rows.push(el('p','hint','请先启动至少两个环境。'))
  $('sync-rows').replaceChildren(...rows)
  $('sync-notice').textContent=winState.syncNotice || ''
  $('sync-notice').hidden=!winState.syncNotice
  syncControls()
}
for(const key of syncKinds)$('sync-'+key).onchange=syncControls
$('sync-leader').onchange=()=>{
  const next=$('sync-leader').value
  if(syncFollowers.delete(next))syncFollowers.add(syncLeader)
  syncLeader=next
  syncRows(winState.items.filter(item=>item.phase==='running'))
}
$('sync-all').onclick=()=>{
  const boxes=[...$('sync-rows').querySelectorAll('input:not(:disabled)')]
  const select=boxes.some(box=>!box.checked)
  syncFollowers.clear()
  for(const box of boxes) {
    box.checked=select
    if(select)syncFollowers.add(box.value)
  }
  syncControls()
}
$('sync-toggle').onclick=()=>perform(async()=>{
  ++windowTicket
  if(winState.syncPlan) {
    winState=await getLocal('stopWindowSync')
    $('sync-text').checked=false
    windowRows()
    message('窗口同步已停止。')
    return
  }
  const syncPlan={leader:syncLeader,followers:[...syncFollowers]}
  for(const key of syncKinds)syncPlan[key]=$('sync-'+key).checked
  winState=await getLocal('startWindowSync',{syncPlan})
  windowRows()
  try { await invoke('focus',{id:syncLeader}) }
  catch { message('同步已开启，请手动切换到主控窗口。') }
})
function windowRows(first=false) {
  const all=winState.items.filter(x=>x.phase==='running')
  syncRows(all,first)
  const chosen=all.filter(x=>ids.includes(x.id))
  const scope=$('win-scope').value|| (ids.length?'chosen':'all')
  $('win-scope').replaceChildren(new Option('全部运行环境（'+all.length+'）','all'))
  if(ids.length)$('win-scope').add(new Option('选中并运行（'+chosen.length+'）','chosen'))
  $('win-scope').value=scope==='chosen'&&ids.length?'chosen':'all'
  const list=$('win-scope').value==='chosen'?chosen:all
  $('window-total').textContent='运行中 '+all.length+' / '+store.limit
  const lead=$('win-main').value
  $('win-main').replaceChildren(...list.map(item=>new Option(number(item.number)+' '+item.name,item.id)))
  if(list.some(item=>item.id===lead))$('win-main').value=lead
  for(const key of ['arrange','undo','minimize','restore','save-position','reset'])$('win-'+key).disabled=!list.length
  $('win-undo').disabled=!list.length||!winState.canUndo
  $('win-memory-note').textContent='当前范围为'+$('win-scope').selectedOptions[0].text+'。临时排列只在点击「记住当前」后保存。'
  const rows=list.map(item=>{
    const line=el('div','win-row')
    const chip=el('strong','',number(item.number))
    chip.style.backgroundColor=item.color
    const status=item.paused?'代理暂停':item.warning?'需复查':item.dockMarked===false?'Dock 不支持':'运行中'
    const jump=el('button','link','前往')
    jump.onclick=()=>perform(()=>invoke('focus',{id:item.id}))
    line.append(chip,el('span','win-name',item.name),el('span','win-slot','槽位 '+item.slot),el('span',item.paused||item.warning?'engine-error':'',status),jump)
    return line
  })
  if(!rows.length)rows.push(el('p','hint','请先启动环境。也可以先保存布局、悬浮栏和快捷键设置。'))
  $('window-rows').replaceChildren(...rows)
  $('win-conflicts').textContent=winState.conflicts.length?'快捷键已被占用：'+winState.conflicts.join('、'):''
}
$('win-scope').onchange=()=>windowRows()
async function loadWindows(first=false) {
  const ticket=++windowTicket
  const state=await getLocal('windowStatus')
  if(ticket!==windowTicket || tool!=='windows')return
  if(winState?.syncPlan && !state.syncPlan)$('sync-text').checked=false
  winState=state
  if(first) {
    fillWindowSettings(state)
    if(state.syncPlan || state.syncNotice)$('window-tabs').querySelector('[data-win=sync]').click()
  }
  windowRows(first)
  if(state.notice)message(state.notice,true)
}
window.updateWindowTool=()=>{
  $('windows').classList.toggle('syncing',!!store.syncing)
  $('windows-label').textContent=store.syncing?'同步中':'窗口管理'
  if(tool==='windows'&&$('utility').open&&!utilityBusy)loadWindows().catch(e=>message(errText(e),true))
}
window.openWindowTools=()=>{
  if($('utility').open||$('sheet').open)return
  openTool('windows','窗口管理')
  $('win-scope').replaceChildren()
  $('window-tabs').firstElementChild.click()
  perform(()=>loadWindows(true))
}
$('windows').onclick=window.openWindowTools
async function saveWindowOptions() {
  const windowOptions=readWindowSettings()
  winState=await getLocal('saveWindows',{windowOptions})
  windowRows()
}
$('window-save').onclick=()=>perform(async()=>{
  await saveWindowOptions()
  if(winState.conflicts.length)message('设置已保存，以下快捷键未能注册：'+winState.conflicts.join('、'),true)
  else message('窗口设置已保存。')
})
function runWindows(command) {
  perform(async()=>{
    if(command==='arrange')await saveWindowOptions()
    const targets=winState.items.filter(item=>item.phase==='running'&&($('win-scope').value==='all'||ids.includes(item.id))).map(item=>item.id)
    if(!targets.length)throw new Error('没有可操作的运行窗口。')
    if(chosenLayout==='main'&&command==='arrange') {
      const lead=$('win-main').value
      targets.sort((a,b)=>Number(b===lead)-Number(a===lead))
    }
    const result=await getLocal('windowAction',{command,ids:targets,layout:winState.options.plan})
    await loadWindows()
    message(result)
  })
}
for(const key of ['arrange','minimize','restore','undo','reset'])$('win-'+key).onclick=()=>runWindows(key)
$('win-save-position').onclick=()=>runWindows('remember')
