// Called by Chrome in a separate JavaScript world on one top-level document.
// No page globals, page-provided selectors or executable event payloads.
(function (options) {
  'use strict'
  const allowed=()=>window===top && self.origin===options.origin && /^https?:$/.test(location.protocol)
  if(!allowed())return null

  function ordinaryField(node) {
    if(!(node instanceof HTMLTextAreaElement ||
         (node instanceof HTMLInputElement && ['text','search'].includes(node.type))))return false
    if(node.readOnly || node.disabled || node.matches(':autofill') ||
       !['','on','off'].includes(node.autocomplete) || getComputedStyle(node).webkitTextSecurity!=='none')return false
    const hints=[node.name,node.id,node.placeholder,node.getAttribute('aria-label'),node.inputMode].join(' ')
    return !/pass|pwd|pin|otp|secret|token|auth|verif|captcha|code|card|cvc|cvv|credit|email|phone|numeric|account|login|user|密码|口令|验证码|手机|邮箱|账号|卡号|密钥|助记词/i.test(hints)
  }
  function clickable(node) {
    if(!(node instanceof HTMLElement) || node.matches(':disabled') ||
       node.closest('[contenteditable],iframe,object,embed,[inert]'))return false
    const control=node.closest('label')?.control || node
    if(control instanceof HTMLTextAreaElement)return ordinaryField(control)
    if(control instanceof HTMLInputElement)
      return ['button','submit','reset','checkbox','radio'].includes(control.type) || ordinaryField(control)
    return true
  }
  function visible(node) {
    return !!node && !!node.getClientRects().length && getComputedStyle(node).visibility==='visible'
  }

  // Baidu serves both classic and chat search, sometimes in the same document.
  // Match only the displayed, paired controls. No URL or hidden field is copied.
  const searchPairs=[['#chat-textarea','chat-submit-button'],['input#kw,input[name="wd"]','su']]
  function fieldRank(field) {
    if(!visible(field) || !ordinaryField(field) || field.closest('[inert],[aria-hidden="true"]'))return 0
    const r=field.getBoundingClientRect()
    const left=Math.max(0,r.left), right=Math.min(innerWidth,r.right)
    const top=Math.max(0,r.top), bottom=Math.min(innerHeight,r.bottom)
    if(right-left<2 || bottom-top<2 || getComputedStyle(field).pointerEvents==='none')return 0
    // A layout can remain in the DOM with a full-sized box under an invisible
    // ancestor. Client rectangles alone cannot distinguish it from the editor.
    for(let n=field;n;n=n.parentElement)if(Number(getComputedStyle(n).opacity)===0)return 0
    const hit=document.elementFromPoint((left+right)/2,(top+bottom)/2)===field
    return 1+(hit?4:0)+(document.activeElement===field?2:0)
  }
  function searchControls(target) {
    if(!options.baidu)return null
    let best=null, score=0
    for(const [selector,buttonID] of searchPairs) {
      const button=document.getElementById(buttonID)
      for(const field of document.querySelectorAll(selector)) {
        if(target && field!==target && button!==target)continue
        if(buttonID==='su' && field.name && field.name!=='wd')continue
        const rank=fieldRank(field)
        if(rank>score) {
          best={field,button}
          score=rank
        }
      }
    }
    return best
  }

  // A named ancestor can survive a change to the surrounding layout. Compare
  // only a structural signature, never send a selector, element text or URL.
  function signature(id) {
    let key=2166136261
    for(let i=0;i<id.length;i++)key=Math.imul(key^id.charCodeAt(i),16777619)
    return key>>>0
  }
  const resultLinks='#content_left h3 a[href],#content_left .c-title a[href]'
  const resultKey=node=>signature(node.textContent.replace(/\s+/g,'').toLowerCase())
  function describe(node) {
    if(options.baidu && node.matches(resultLinks) && node.textContent.trim())
      return {result:resultKey(node)}
    const path=[], tags=[]
    let anchor=null
    while(node && node!==document.documentElement) {
      if(!node.parentElement || path.length>=64)return null
      if(!anchor && node.id)anchor={key:signature(node.id),depth:path.length}
      path.push(Array.prototype.indexOf.call(node.parentElement.children,node))
      tags.push(node.localName)
      node=node.parentElement
    }
    if(!node)return null
    return {path:path.reverse(),tags:tags.reverse(),anchor}
  }
  function locate(event) {
    if(options.baidu && event.result!==undefined) {
      const matches=Array.from(document.querySelectorAll(resultLinks))
        .filter(node=>visible(node) && resultKey(node)===event.result)
      return matches.length===1?matches[0]:null
    }
    if(event.root)return document.scrollingElement
    if(event.searchPart)return searchControls()?.[event.searchPart]
    let node=document.documentElement, start=0
    if(event.anchor) {
      start=event.path.length-event.anchor.depth
      const tag=event.tags[start-1], key=event.anchor.key
      const same=n=>n.localName===tag && n.id && signature(n.id)===key
      const direct=event.path.slice(0,start).reduce((n,i)=>n?.children[i],node)
      if(direct && same(direct))node=direct
      else {
        const candidates=Array.from(document.querySelectorAll('[id]')).filter(same)
        if(candidates.length!==1)return null
        node=candidates[0]
      }
    }
    for(let i=start;i<event.path.length;i++) {
      node=node.children[event.path[i]]
      if(!node || node.localName!==event.tags[i])return null
    }
    return node
  }
  if(options.binding) {
    const emit=self[options.binding]
    if(typeof emit!=='function')return null
    const controller=new AbortController()
    const listener={capture:true,passive:true,signal:controller.signal}
    const usable=e=>e.isTrusted && allowed() && !document.hidden && (e.type==='scroll' || document.hasFocus())
    function focused(e) {
      if(e.isTrusted && allowed() && !document.hidden && document.hasFocus())
        emit(JSON.stringify({kind:'focus'}))
    }
    addEventListener('focus',e=>{if(e.target===window)focused(e)},listener)
    document.addEventListener('visibilitychange',focused,listener)
    function send(node,kind,extra) {
      const pair=kind==='scroll'?null:searchControls(node)
      const target=pair?{searchPart:node===pair.field?'field':'button'}:
        kind==='scroll' && node===document.scrollingElement?{root:true}:describe(node)
      if(target)emit(JSON.stringify({...target,kind,...extra}))
    }
    let submittedAt=-Infinity
    function search(pair) {
      if(pair.field.value.length<=8192)send(pair.field,'search',{value:pair.field.value})
    }
    if(options.clicks)addEventListener('click',e=>{
      if(!usable(e) || e.button!==0 || e.ctrlKey || e.altKey || e.metaKey || e.shiftKey)return
      if(!(e.target instanceof Element))return
      const node=e.target.closest('a,button,input,textarea,select,[role="button"]') || e.target
      // A label also generates a native click on its control. Mirror only that
      // second click so nested checkboxes don't toggle twice.
      const label=node.closest('label')
      if(label?.control && label.control!==node && !node.matches('a,button'))return
      if(!clickable(node))return
      const pair=options.text && searchControls(node)
      if(pair && node===pair.button) {
        // Native submit can produce a second, keyboard-generated click.
        if(e.detail===0 && performance.now()-submittedAt<500)return
        search(pair)
      } else send(node,'click',{type:node.type || ''})
    },listener)
    if(options.scroll)addEventListener('scroll',e=>{
      if(!usable(e))return
      const node=e.target===document ? document.scrollingElement : e.target
      if(!(node instanceof HTMLElement) || node.matches('input,textarea,[contenteditable]'))return
      const fraction=(n,max)=>max>0 ? Math.max(0,Math.min(1,n/max)) : 0
      send(node,'scroll',{x:fraction(node.scrollLeft,node.scrollWidth-node.clientWidth),
                          y:fraction(node.scrollTop,node.scrollHeight-node.clientHeight)})
    },listener)
    if(options.text) {
      // An IME candidate window may temporarily blur the page. Track only a
      // trusted edit in a plain field, never intermediate keystrokes or keys.
      let composing=null, ending=null
      function publish(node) {
        if(controller.signal.aborted || !allowed() || !node.isConnected ||
           !ordinaryField(node) || node.value.length>8192)return
        send(node,'text',{type:node.type,value:node.value})
      }
      addEventListener('compositionstart',()=>{
        composing=null
        ending=null
      },listener)
      addEventListener('input',e=>{
        if(!e.isTrusted || !(e instanceof InputEvent) || !allowed() || document.hidden)return
        const node=e.target
        if(node!==document.activeElement && composing?.node!==node && ending!==node)return
        if(!ordinaryField(node) || node.value.length>8192)return
        composing=null
        if(e.isComposing && e.inputType!=='insertFromComposition' && ending!==node)
          composing={node,value:node.value}
        else publish(node)
      },listener)
      addEventListener('compositionend',e=>{
        const last=composing, node=e.target
        // Chrome sometimes marks compositionend untrusted. Such an event may
        // confirm an existing trusted value, never introduce one itself.
        if(!e.isTrusted && !(last?.node===node && last.value===node.value))return
        if(node!==document.activeElement && last?.node!==node)return
        composing=null
        ending=node
        publish(node)
        setTimeout(()=>{if(ending===node)ending=null},0)
      },listener)
      addEventListener('change',e=>{
        if(!e.isTrusted || composing?.node!==e.target)return
        composing=null
        publish(e.target)
      },listener)
      addEventListener('blur',e=>{
        const edit=composing
        if(edit?.node===e.target)setTimeout(()=>{if(composing===edit)composing=null},500)
      },listener)
      // Only emit the submit action on a recognized search box, never keys.
      if(options.clicks)addEventListener('keydown',e=>{
        if(e.key!=='Enter' || e.isComposing || e.keyCode===229 || e.repeat ||
           e.ctrlKey || e.altKey || e.metaKey || e.shiftKey || !usable(e))return
        const pair=searchControls(e.target)
        if(!pair || pair.field!==e.target || e.target!==document.activeElement)return
        submittedAt=performance.now()
        search(pair)
      },listener)
    }
    const stop=()=>controller.abort()
    addEventListener('pagehide',stop,listener)
    return stop
  }

  // Edit just this validated control, without making the follower's window
  // frontmost. Check the value again after the page's own input handlers run.
  let previous, userEdited=false, watch
  function clearWatch() {
    watch?.abort()
    watch=null
    previous=undefined
    userEdited=false
  }
  function writeField(node,event) {
    const value=event.value
    if(event.check) {
      if(node.value===value)return true
      if(userEdited || (node.value && signature(node.value)!==previous) ||
         (document.activeElement!==node && document.activeElement!==document.body))return 'edited'
      if(event.check==='verify')return 'notRetained'
    }
    clearWatch()
    if(document.activeElement!==node)node.focus({preventScroll:true})
    if(document.activeElement!==node || !node.isConnected || !ordinaryField(node))return 'unmatched'
    const before=node.value
    previous=signature(before)
    if(before!==value) {
      if(node.maxLength>=0 && value.length>node.maxLength)return 'notRetained'
      const start=value.startsWith(before)?before.length:0
      node.setSelectionRange(start,before.length)
      if(document.activeElement!==node || !ordinaryField(node))return 'unmatched'
      const added=value.slice(start)
      let applied=false
      try { applied=document.execCommand(value?'insertText':'delete',false,added) } catch {}
      if(!applied && node.value===before && node.isConnected && ordinaryField(node)) {
        node.value=value
        node.dispatchEvent(new InputEvent('input',{bubbles:true,composed:true,
          inputType:'insertReplacementText',data:value}))
      }
    }
    if(event.kind==='text') {
      // During the short repair window, a local edit takes precedence.
      watch=new AbortController()
      node.addEventListener('input',e=>{if(e.isTrusted)userEdited=true},
        {capture:true,signal:watch.signal})
      const current=watch
      setTimeout(()=>{if(watch===current)clearWatch()},1500)
    }
    return node.isConnected && node.value===value?true:'notRetained'
  }
  return event=>{
    if(!event){clearWatch();return}
    if(!allowed())return false
    if(!event.check && event.kind!=='scroll')clearWatch()
    if(document.hidden && !event.onlyTab)return 'hidden'
    const node=locate(event)
    if(!node)return 'unmatched'
    if(event.kind==='scroll' && options.scroll) {
      const scroller=event.root?window:node
      scroller.scrollTo({left:event.x*(node.scrollWidth-node.clientWidth),
                         top:event.y*(node.scrollHeight-node.clientHeight),behavior:'instant'})
      return true
    }
    if(!visible(node) || (!event.searchPart && (node.type || '')!==event.type))return 'unmatched'
    if(event.kind==='click' && options.clicks && clickable(node)) {
      node.focus({preventScroll:true})
      node.click()
      return true
    }
    const submit=event.kind==='search' && event.searchPart==='field' && options.clicks
    if((event.kind==='text' || submit) && options.text && ordinaryField(node)) {
      const result=writeField(node,event)
      if(event.check==='verify')clearWatch()
      if(result!==true)return result
      if(submit) {
        const button=searchControls(node)?.button
        if(!visible(button) || !clickable(button))return 'unmatched'
        button.click()
      }
      return true
    }
    return 'unmatched'
  }
})
