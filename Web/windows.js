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
function windowRows() {
  const all=winState.items.filter(x=>x.phase==='running')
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
$('win-scope').onchange=windowRows
async function loadWindows(first=false) {
  const ticket=++windowTicket
  const state=await getLocal('windowStatus')
  if(ticket!==windowTicket || tool!=='windows')return
  winState=state
  if(first)fillWindowSettings(state)
  windowRows()
  if(state.notice)message(state.notice,true)
}
window.updateWindowTool=()=>{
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
