'use strict'

function engineOptions(control,selectedKey,batch=false,follow=false) {
  const entries=[]
  if(batch)entries.push(new Option('保持原内核',''))
  if(follow)entries.push(new Option('跟随管理器默认','default'))
  entries.push(new Option('跟随系统 Chrome 稳定版','stable'))
  for(const item of store.engines||[]) {
    const label=item.title+' '+item.version+(item.managed?' · 已保存':' · 系统')
    entries.push(new Option('锁定 '+label,item.key))
  }
  if(!entries.some(option=>option.value===selectedKey))entries.push(new Option('缺少版本 · '+selectedKey,selectedKey))
  control.replaceChildren(...entries)
  control.value=selectedKey
}

let releases=[]
function engineButton(text,handler,kind='') {
  const button=el('button',kind,text)
  button.type='button'
  button.onclick=()=>{if(!utilityBusy)handler(button)}
  return button
}
function engineRow(title,subtitle) {
  const line=el('div','engine-row')
  const info=el('div','engine-info'), actions=el('div','engine-actions')
  info.append(el('strong','',title),el('p','hint',subtitle))
  line.append(info,actions)
  return {line,info,actions}
}
function confirmEngine(button,text,handler) {
  if(button.dataset.ready==='yes') {
    handler()
    return
  }
  const original=button.textContent
  button.dataset.ready='yes'
  button.textContent=text
  setTimeout(()=>{delete button.dataset.ready;button.textContent=original},6000)
}
function showInstalled() {
  const all=store.engines||[]
  const current=store.engineDefault||'stable'
  engineOptions($('engine-default'),current)
  $('engine-count').textContent='已发现 '+all.length+' 个版本'
  const rows=all.map(item=>{
    const pinned=store.profiles.filter(p=>p.options?.engine===item.key).length
    const defaultChoice=current===item.key || (current==='stable'&&item.family==='stable'&&item.system)
    const origin=item.system&&item.managed?'系统及本机副本':item.managed?'本机副本':'系统安装'
    const {line,info,actions}=engineRow(item.title+' '+item.version,
      [defaultChoice?'默认':'',origin,pinned+' 个环境锁定'].filter(Boolean).join(' · '))
    if(defaultChoice) line.classList.add('default-engine')
    if(item.check) {
      const result=item.check
      const note=el('p','engine-outcome'+(result.passed?' ok':' bad'),
        [result.passed?'检测通过':'检测失败',result.protocolVersion?'CDP '+result.protocolVersion:'',
          ...(result.adjustments||[]),result.message].filter(Boolean).join(' · '))
      note.title=stamp(result.checkedAt)
      info.append(note)
    }
    actions.append(engineButton('兼容性检测',()=>engineOperation('engineTest',item.key,'正在使用临时空目录检测，稍后自动关闭测试进程…','检测已通过。')))
    if(!item.managed && item.family!=='testing')actions.append(engineButton('保存副本',()=>engineOperation('engineCopy',item.key,'正在校验签名并复制应用…','已保存独立版本，可在环境中锁定。')))
    if(item.managed) {
      const remove=engineButton('移除',b=>confirmEngine(b,'移到废纸篓',()=>engineOperation('engineRemove',item.key,'正在检查版本引用…','已移除内核副本。')),'engine-remove')
      const inUse=pinned||current===item.key||store.templates?.some(t=>t.options?.engine===item.key)||store.profiles.some(p=>p.state!=='idle'&&p.engine?.key===item.key)
      remove.disabled=!!inUse
      if(inUse)remove.title='请先关闭相关环境，解除环境和模板的版本锁定，并选择其他默认内核。'
      actions.append(remove)
    }
    return line
  })
  if(!all.length)rows.push(el('p','hint','未发现内核。可从本机导入，或到「官方版本」下载安装。'))
  $('engine-local-list').replaceChildren(...rows)
  $('engine-status').textContent=[...(store.engineWarnings||[]),'兼容性检测使用临时空目录，不访问现有环境。移除只处理管理器保存的副本。'].join(' ')
}
function showReleases() {
  const rows=releases.map(item=>{
    const key='testing@'+item.version
    const present=store.engines?.some(e=>e.key===key&&e.managed)
    const {line,actions}=engineRow(item.channel+' · '+item.version,'Chrome for Testing · macOS')
    const button=engineButton(present?'已安装':'下载',b=>confirmEngine(b,'确认下载',()=>engineOperation('engineDownload',key,
      '正在下载和校验 '+item.version+'，可能需要几分钟。请保持管理器开启。','已安装。请在本机内核中检测后使用。')))
    button.disabled=!!present
    actions.append(button)
    return line
  })
  $('engine-release-list').replaceChildren(...rows)
}
async function auditEngines() {
  $('engine-audit-count').textContent='正在核对资料版本…'
  const rows=await getLocal('engineAudit')
  const names=new Map(store.profiles.map(p=>[p.id,p.name]))
  const priority={blocked:0,change:1,new:2,ready:3}
  const labels={blocked:'已阻止',change:'将变更',new:'未使用',ready:'可使用'}
  const count=state=>rows.filter(row=>row.state===state).length
  $('engine-audit-count').textContent=rows.length+' 个环境 · '+count('blocked')+' 个受阻 · '+count('change')+' 个将变更'
  $('engine-audit-list').replaceChildren(...rows.sort((a,b)=>priority[a.state]-priority[b.state]).map(item=>{
    const {line,info,actions}=engineRow(names.get(item.id)||'环境',item.title)
    info.append(el('p','hint',item.detail))
    actions.append(el('span','engine-tag '+item.state,labels[item.state]))
    return line
  }))
}
async function engineRefresh() {
  await invoke('engineRefresh')
  showInstalled()
  showReleases()
}
function engineOperation(action,engineKey,working,done) {
  return perform(async()=>{
    let timer
    if(action==='engineDownload') {
      $('engine-download').hidden=false
      $('engine-bytes').textContent='正在连接官方源…'
      $('engine-progress').removeAttribute('value')
      $('engine-cancel').disabled=false
      const tick=async()=>{
        try {
          const [bytes,total]=await getLocal('engineProgress')
          if(bytes==null||$('engine-download').hidden)return
          $('engine-bytes').textContent=bytes<0?'正在解包并校验完整性…':size(bytes)+(total>0?' / '+size(total):'')
          if(total>0)$('engine-progress').value=Math.min(1,bytes/total)
          else $('engine-progress').removeAttribute('value')
        } catch {}
      }
      timer=setInterval(tick,900)
    }
    message(working)
    try {
      await getLocal(action,{engineKey})
      await engineRefresh()
      message(done)
    } catch(error) {
      await engineRefresh()
      throw error
    } finally {
      clearInterval(timer)
      $('engine-download').hidden=true
    }
  })
}
$('engine-cancel').onclick=async()=>{
  $('engine-cancel').disabled=true
  try { await getLocal('engineCancel');message('正在取消并清理临时文件…') }
  catch(e) { $('engine-cancel').disabled=false;message(errText(e),true) }
}
function showEnginePanel(key) {
  message()
  for(const b of $('engine-tabs').children) {
    const active=b.dataset.panel===key
    b.classList.toggle('active',active)
    $('engine-'+b.dataset.panel).hidden=!active
  }
  if(key==='installed')showInstalled()
  if(key==='online')showReleases()
  if(key==='compat')perform(auditEngines)
}
$('engines').onclick=()=>{
  openTool('engines','内核管理')
  showEnginePanel('installed')
  perform(engineRefresh)
}
for(const button of $('engine-tabs').children)button.onclick=()=>{if(!utilityBusy)showEnginePanel(button.dataset.panel)}
$('engine-rescan').onclick=()=>perform(engineRefresh)
$('engine-audit').onclick=()=>perform(auditEngines)
$('engine-choose').onclick=()=>engineOperation('engineDefault',$('engine-default').value,'正在检测默认内核…','已更新默认内核，运行中的环境不变。')
$('engine-import').onclick=()=>engineOperation('engineImport',undefined,'请选择可信的 Chrome 或 Chromium 应用，随后将校验签名并复制。','')
$('engine-fetch').onclick=()=>perform(async()=>{
  message('正在获取官方版本目录…')
  releases=await getLocal('engineReleases')
  showReleases()
  message()
})
