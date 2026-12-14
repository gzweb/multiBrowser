'use strict'
const restrictions={geolocation:'定位',camera:'摄像头',microphone:'麦克风',notifications:'通知'}
const presets={automatic:'跟随代理',japan:'东京 · ja-JP',usa:'纽约 · en-US',taiwan:'台北 · zh-TW'}
const presetTitle=key=>presets[key]||presets.automatic
const blockedTitle=keys=>keys?.length?keys.map(k=>restrictions[k]).join('、'):'由 Chrome 管理'
const stamp=value=>value?new Date(value*1000).toLocaleString('zh-CN',{hour12:false}):'暂无'
async function getLocal(action,values={}) {
  return JSON.parse(await window.webkit.messageHandlers.local.postMessage(JSON.stringify({action,...values})))
}

function templateOptions(select,first) {
  select.replaceChildren(new Option(first,''))
  for(const [key,label] of Object.entries(presets)) select.add(new Option('预设 · '+label,key))
  for(const item of store.templates||[]) select.add(new Option(item.name,item.id))
}
function settingsFor(key) {
  if(Object.hasOwn(presets,key)) return {preset:key,scheme:({japan:'light',usa:'dark',taiwan:'light'})[key]}
  return store.templates?.find(t=>t.id===key)?.options
}
function optionForm(name,data={},batch=false) {
  const root=$(name+'-options')
  const fields=el('div','fields config-fields')
  const select=(label,key,choices,value)=>{
    const group=el('label','',label), control=el('select')
    control.id=name+'-'+key
    for (const [id,title] of Object.entries(choices))control.add(new Option(title,id))
    control.value=value??''
    group.append(control)
    fields.append(group)
  }
  const regionOptions=batch?{'':'保持原设置',...presets}:presets
  select('网页地区','preset',regionOptions,data.preset??(batch?'':'automatic'))
  select('网页配色','scheme',{'':batch?'保持原设置':'独立生成或保留',light:'浅色',dark:'深色'},data.scheme)
  for(const [key,title] of [['width','窗口宽度'],['height','窗口高度']]) {
    const group=el('label','',title), control=el('input')
    control.id=name+'-'+key
    control.type='number'
    control.placeholder=batch?'留空保持原尺寸':'留空独立生成或保留'
    control.value=data[key]??''
    group.append(control)
    fields.append(group)
  }
  const caption=el('label','inline permission-title')
  const privacy=el('div','permission-list')
  if(batch) {
    const enabled=el('input')
    enabled.id='apply-privacy'
    enabled.type='checkbox'
    enabled.checked=Array.isArray(data.blocked)
    enabled.onchange=()=>privacy.hidden=!enabled.checked
    enabled.onchange()
    caption.append(enabled,'替换所选环境的网站权限')
  } else caption.textContent='阻止网站使用'
  for(const [key,title] of Object.entries(restrictions)){
    const box=el('input'),label=el('label','inline')
    box.type='checkbox'
    box.value=key
    box.checked=!!data.blocked?.includes(key)
    label.append(box,title)
    privacy.append(label)
  }
  const kernel=el('label','tool-field','浏览器内核'),versions=el('select')
  versions.id=name+'-engine'
  engineOptions(versions,data.engine??(batch?'':'default'),batch,true)
  kernel.append(versions)
  const tip=el('p','hint')
  const refresh=()=>{
    const key=versions.value,previous=name==='editor'?editing?.engine?.previous:null
    const current=(store.engines||[]).find(item=>item.key===key)
    const missing=key.includes('@')&&!current
    tip.classList.toggle('engine-error',missing)
    tip.textContent=(missing?'本机缺少所选内核，请先安装或改选其他版本。':key.includes('@')?'锁定完整版本。系统内核建议先在「内核管理」保存副本。':'选择完整版本可以锁定内核。')+
      (previous?' 资料版本 '+previous+'，无法降级打开。':'')
  }
  versions.onchange=refresh
  refresh()
  root.replaceChildren(kernel,tip,fields,caption,privacy,el('p','hint','勾选表示阻止，未勾选时沿用 Chrome 权限。固定地区会覆盖网页语言、时区和定位，不改变代理出口。'))
}
function readOptions(name) {
  const read=key=>$(name+'-'+key).value
  const width=read('width'), height=read('height')
  if(Boolean(width)!==Boolean(height))throw new Error('请同时填写窗口宽度和高度，或同时留空。')
  if(width&&(!Number.isInteger(+width)||!Number.isInteger(+height)||+width<800||+width>4096||+height<600||+height>2160))
    throw new Error('窗口宽度应为 800–4096，高度应为 600–2160。')
  const blocked=[...$(name+'-options').querySelectorAll('.permission-list input:checked')].map(node=>node.value)
  return {engine:read('engine')||undefined,width:width?+width:undefined,height:height?+height:undefined,scheme:read('scheme')||undefined,
    preset:read('preset')||undefined,blocked:name==='setup'&&tool==='batch'&&!$('apply-privacy').checked?undefined:blocked}
}
function prepareEditor(profile) {
  templateOptions($('form-template'),'自定义')
  optionForm('editor',profile?.options)
  $('report-tab').click()
  $('record-history').replaceChildren()
  $('record-fields').replaceChildren()
}
$('form-template').onchange=()=>{
  const settings=settingsFor($('form-template').value)
  if(!settings) return
  const options={...readOptions('editor'),...settings}
  optionForm('editor',options)
  if(settings.strictProxy!==undefined)$('strict-proxy').checked=settings.strictProxy
}
function tab(history) {
  $('live-view').hidden=history
  $('record-view').hidden=!history
  $('report-tab').classList.toggle('active',!history)
  $('record-tab').classList.toggle('active',history)
}
$('report-tab').onclick=()=>tab(false)
$('record-tab').onclick=async ()=>{
  tab(true)
  const id=editing?.id
  $('record-fields').replaceChildren()
  $('record-history').textContent='读取中…'
  try {
    const record=await getLocal('profileRecord',{id})
    if(editing?.id!==id)return
    const field=(k,v)=>$('record-fields').append(el('dt','',k),el('dd','',v))
    field('创建时间',record.createdAt?stamp(record.createdAt):'旧环境 · 创建时间未知')
    field('配置版本','v'+record.version)
    field('最近体检',record.lastChecked?stamp(record.lastChecked)+(record.lastReview?' · 需复查':''):'待首次体检')
    if(record.device) {
      const d=record.device
      field('浏览器','Chrome '+d.browser+' · '+d.system)
      field('屏幕与设备',d.screen+' · '+d.hardware)
      field('网页地区',d.language+' · '+d.zone)
    }
    $('record-history').replaceChildren(...record.history.map(event=>{
      const line=el('div','record-event')
      line.append(el('time','',stamp(event.time)),el('span','',event.text))
      return line
    }))
  } catch(error) { $('record-history').textContent=errText(error) }
}

let tool='', editingTemplate, ids=[], utilityBusy=false, usageTimer, lastUsage=[], removePending=false
function message(value='',error=false) {
  $('utility-message').hidden=!value
  $('utility-message').classList.toggle('bad',error)
  $('utility-message').textContent=value
  if(value)$('utility-message').scrollIntoView({block:'nearest'})
}
function openTool(next,title) {
  tool=next
  ids=[...selected]
  $('utility-title').textContent=title
  $('setup-tool').hidden=!['batch','templates'].includes(next)
  $('resource-tool').hidden=next!=='resources'
  $('backup-tool').hidden=next!=='backups'
  $('engine-tool').hidden=next!=='engines'
  $('window-tool').hidden=$('window-save').hidden=next!=='windows'
  $('window-tool').hidden=next!=='windows'
  $('window-save').hidden=next!=='windows'
  $('utility-save').hidden=$('setup-tool').hidden
  $('remove-template').hidden=true
  message()
  $('utility').showModal()
  $('utility').querySelector('.modal-content').scrollTop=0
}
function setupTool() {
  const batch=tool==='batch',key=$('tool-template').value
  editingTemplate=store.templates?.find(t=>t.id===key)
  const settings=settingsFor(key)||{}
  $('template-name-label').hidden=batch
  $('template-name').value=editingTemplate?.name||''
  $('batch-group-label').hidden=!batch
  $('batch-note').hidden=!batch
  const unavailable=store.profiles.filter(p=>ids.includes(p.id)&&(active(p)||p.busy)).length
  $('batch-note').textContent=unavailable?'有 '+unavailable+' 个环境正在使用，请先关闭或取消选择。':'所选环境将一起更新，代理和指纹编号保持不变。'
  $('utility-save').disabled=batch&&(!ids.length||!!unavailable)
  $('utility-save').textContent=batch?'应用到 '+ids.length+' 个环境':editingTemplate?'保存修改':'保存模板'
  $('remove-template').hidden=batch||!editingTemplate
  $('remove-template').textContent='删除模板'
  removePending=false
  $('setup-label').textContent=batch?'套用模板':'管理模板'
  $('setup-help').textContent=batch?'只修改本次指定的项目。':'模板保存窗口、地区、配色、权限和代理保护，不包含任何登录信息。'
  const strict=$('tool-strict')
  strict.replaceChildren(new Option('标准保护','standard'),new Option('严格保护','strict'))
  if(batch) strict.add(new Option('保持原设置',''),0)
  strict.value=settings.strictProxy===undefined&&batch?'':settings.strictProxy?'strict':'standard'
  optionForm('setup',settings,batch)
  message()
}
function openSetup(batch) {
  openTool(batch?'batch':'templates',batch?'批量设置':'环境模板')
  templateOptions($('tool-template'),batch?'自定义设置':'新建模板')
  $('batch-group').value=''
  setupTool()
}
$('tool-template').onchange=setupTool
$('templates').onclick=()=>openSetup(false)
$('batch-settings').onclick=()=>openSetup(true)
async function perform(work) {
  if(utilityBusy)return
  utilityBusy=true
  $('utility').classList.add('working')
  message()
  try { await work() } catch(error) {message(errText(error),true)}
  finally {utilityBusy=false;$('utility').classList.remove('working')}
}
$('utility-save').onclick=()=>perform(async()=>{
  const strict=$('tool-strict').value
  const options={...readOptions('setup'),strictProxy:strict?strict==='strict':undefined}
  if(tool==='batch') {
    const group=$('batch-group').value.trim()||undefined
    if(!group&&!Object.values(options).some(v=>v!==undefined))throw new Error('请选择要修改的设置。')
    await invoke('configure',{ids,options,group})
    $('utility').close()
    notify('已更新 '+ids.length+' 个环境')
  } else {
    const name=$('template-name').value.trim()
    if(!name)throw new Error('请填写模板名称。')
    await invoke('saveTemplate',{id:editingTemplate?.id,name,options})
    $('utility').close()
    notify('模板已保存')
  }
})
$('remove-template').onclick=()=>{
  if(!removePending) {removePending=true;$('remove-template').textContent='确认删除';message('删除后不会更改已应用此模板的环境。');return}
  perform(async()=>{
    await invoke('deleteTemplate',{id:editingTemplate.id})
    $('utility').close()
    notify('已删除模板')
  })
}
$('utility-close').onclick=$('utility-x').onclick=()=>{if(!utilityBusy)$('utility').close()}
$('utility').oncancel=e=>{if(utilityBusy)e.preventDefault()}
$('utility').onclose=()=>{clearTimeout(usageTimer);tool='';lastUsage=[];ids=[]}

function size(bytes) {
  if(bytes==null)return '—'
  if(!bytes)return '0 MB'
  return bytes>=1073741824?(bytes/1073741824).toFixed(2)+' GB':(bytes/1048576).toFixed(1)+' MB'
}
function showUsage() {
  const profiles=new Map(store.profiles.map(p=>[p.id,p.name]))
  const key=$('usage-sort').value
  const ordered=lastUsage.slice().sort((a,b)=>(b[key]??-1)-(a[key]??-1))
  $('usage-list').replaceChildren(...ordered.map(item=>{
    const tr=el('tr')
    for(const v of [profiles.get(item.id)||'—',item.processes||'—',item.cpu==null?'—':item.cpu.toFixed(1)+'%',size(item.memory),size(item.disk)])tr.append(el('td','',v))
    return tr
  }))
  const sum=key=>lastUsage.reduce((total,row)=>total+(row[key]||0),0)
  $('usage-summary').textContent=lastUsage.length?sum('processes')+' 个进程 · 内存 '+size(sum('memory'))+' · 磁盘 '+size(sum('disk')):'暂无环境'
}
let usageRun=0
async function usage(refresh=false) {
  clearTimeout(usageTimer)
  const run=++usageRun
  $('usage-refresh').disabled=true
  try {
    const rows=await getLocal('resources',{refresh})
    if(tool!=='resources'||run!==usageRun)return
    lastUsage=rows
    showUsage()
    $('usage-time').textContent='最近采样 '+new Date().toLocaleTimeString('zh-CN')
    message()
  } catch(error) { if(tool==='resources')message(errText(error),true) }
  finally {
    if(tool==='resources'&&run===usageRun) {
      $('usage-refresh').disabled=false
      usageTimer=setTimeout(()=>usage(),5000)
    }
  }
}
$('resources').onclick=()=>{
  openTool('resources','资源监控')
  $('usage-summary').textContent='正在统计…'
  $('usage-list').replaceChildren()
  usage()
}
$('usage-sort').onchange=showUsage
$('usage-refresh').onclick=()=>usage(true)

async function backupState() {
  const state=await getLocal('backupStatus')
  if(tool!=='backups')return
  $('backup-frequency').value=String(state.days)
  $('schedule-state').textContent=state.message || (state.busy?'备份任务进行中…':state.days?
    '上次完成 '+stamp(state.last)+' · 下次 '+stamp(state.next)+(state.waiting?' · 等待 '+state.waiting+' 个环境关闭':''):'尚未启用自动备份')
  const closed=store.profiles.filter(p=>!active(p)&&!p.busy)
  $('export-choice').replaceChildren(new Option('全部已关闭环境（'+closed.length+'）','idle'))
  if(ids.length)$('export-choice').add(new Option('仅选中环境（'+ids.length+'）','chosen'),0)
  $('export-choice').value=ids.length?'chosen':'idle'
  $('export-scope').textContent='单个备份请在列表勾选一个环境。备份时环境必须已关闭。'
  $('export-backup').disabled=(!ids.length&&!closed.length)||state.busy
}
function openBackups() {
  openTool('backups','备份与迁移')
  backupState().catch(e=>message(errText(e),true))
}
$('backups').onclick=$('backup-chosen').onclick=openBackups
function backupTask(action) {
  perform(async()=>{
    const chosen=$('export-choice').value==='chosen'?ids:store.profiles.filter(p=>!active(p)&&!p.busy).map(p=>p.id)
    message('请在系统窗口中操作。文件处理期间请保持管理器开启。')
    const result=await getLocal(action,{ids:action==='backupExport'?chosen:undefined,days:Number($('backup-frequency').value)})
    if(action==='backupImport'&&result) {await invoke('state');switchView('all');ids=[]}
    await backupState()
    message(result)
  })
}
$('export-backup').onclick=()=>backupTask('backupExport')
$('restore-backup').onclick=()=>backupTask('backupImport')
$('save-schedule').onclick=()=>backupTask('backupPlan')
$('reveal-backups').onclick=()=>backupTask('backupFolder')
