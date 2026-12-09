/// Page de contrôle servie par `WebControlServer`. Les textes venant des émetteurs (titres, journal) sont
/// toujours insérés avec `textContent`, jamais en HTML.
nonisolated enum WebPage {
    static let html = #"""
<!doctype html><html lang="fr"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="apple-mobile-web-app-capable" content="yes">
<title>rSonos</title>
<style>
:root{color-scheme:light dark;--bg:#f2f2f7;--card:#fff;--fg:#1c1c1e;--mute:#8e8e93;--acc:#0a84ff;--ok:#30d158;--ko:#ff453a;--warn:#ff9f0a}
@media(prefers-color-scheme:dark){:root{--bg:#000;--card:#1c1c1e;--fg:#f2f2f7}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:15px -apple-system,system-ui,sans-serif}
main{max-width:560px;margin:0 auto;padding:16px;display:grid;gap:12px}
.card{background:var(--card);border-radius:16px;padding:16px;display:grid;gap:12px}
h1{font-size:22px;margin:0}h2{font-size:18px;margin:0}
.row{display:flex;gap:10px;align-items:center;justify-content:space-between}
.mute{color:var(--mute);font-size:13px}.big{font-weight:600}
.dot{width:10px;height:10px;border-radius:50%;background:var(--mute);flex:none}
.on{background:var(--ok)}.stream{background:var(--acc)}.pause{background:var(--warn)}.err{background:var(--ko)}
button{font:inherit;padding:9px 16px;border-radius:10px;border:0;background:var(--bg);color:var(--fg);cursor:pointer}
button.primary{background:var(--acc);color:#fff}
.seg{display:grid;grid-template-columns:repeat(3,1fr);gap:4px;background:var(--bg);padding:3px;border-radius:11px}
.seg button{padding:7px;border-radius:9px;background:transparent}.seg button.sel{background:var(--card);font-weight:600}
input[type=range]{flex:1;accent-color:var(--acc)}
.np{display:flex;gap:12px;align-items:center}.np img{width:72px;height:72px;border-radius:10px;object-fit:cover;background:var(--bg)}
.ctl{display:flex;justify-content:center;gap:14px}
details pre{max-height:240px;overflow:auto;font:12px ui-monospace,monospace;white-space:pre-wrap;color:var(--mute)}
</style></head><body><main>
<div class="row"><div><h1>rSonos</h1><div class="mute" id="build"></div></div><button id="toggle" class="primary">…</button></div>
<div class="mute" id="status">Connexion…</div>
<div id="groups" style="display:grid;gap:12px"></div>
<div class="card"><details><summary>Journal</summary><pre id="log"></pre></details></div>
</main><script>
const $=i=>document.getElementById(i);let S=null,busy=false,dragging=false;
const MODES=[['airplay1','AirPlay 1'],['airplay2','AirPlay 2'],['hybrid','Hybride']];
const mmss=t=>Math.floor(t/60)+':'+String(Math.floor(t%60)).padStart(2,'0');
const el=(tag,cls,txt)=>{const e=document.createElement(tag);if(cls)e.className=cls;if(txt!=null)e.textContent=txt;return e};
async function cmd(c){await fetch('/api/command',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(c)});refresh()}
$('toggle').onclick=()=>cmd({action:S&&S.active?'stop':'start'});
function card(g){
 const box=el('div','card'),head=el('div','row'),title=el('div');
 title.append(el('h2',null,g.name),el('div','mute',g.detail));
 head.append(title,el('span','dot '+(g.streaming?(g.paused?'pause':'stream'):g.failed?'err':S.active?'on':'')));
 box.append(head);
 if(g.streaming){const np=el('div','np');
  if(g.artwork){const i=el('img');i.alt='';i.src='/api/artwork?id='+encodeURIComponent(g.id)+'&v='+g.artwork;np.append(i)}
  const t=el('div');t.append(el('div','big',g.title||'Lecture en cours'));
  if(g.artist)t.append(el('div','mute',g.artist));if(g.album)t.append(el('div','mute',g.album));
  if(g.elapsed!=null)t.append(el('div','mute',mmss(g.elapsed)+(g.duration?' / '+mmss(g.duration):'')));
  np.append(t);box.append(np);
  if(g.canControl){const c=el('div','ctl');
   [['⏮','previous','Précédent'],[g.paused?'▶':'⏸','playpause','Lecture ou pause'],['⏭','next','Suivant']].forEach(([l,v,a])=>{
    const b=el('button',null,l);b.setAttribute('aria-label',a);b.onclick=()=>cmd({action:'control',id:g.id,value:v});c.append(b)});
   box.append(c)}}
 if(g.volume!=null){const r=el('div','row'),s=el('input'),v=el('span','mute',String(g.volume));
  s.type='range';s.min=0;s.max=100;s.value=g.volume;s.setAttribute('aria-label','Volume '+g.name);
  s.oninput=()=>{dragging=true;v.textContent=s.value};s.onchange=()=>{dragging=false;cmd({action:'volume',id:g.id,value:+s.value})};
  r.append(el('span','mute','Volume'),s,v);box.append(r)}
 const seg=el('div','seg');MODES.forEach(([v,l])=>{const b=el('button',g.mode==v?'sel':null,l);b.onclick=()=>cmd({action:'mode',id:g.id,value:v});seg.append(b)});
 box.append(seg,el('div','mute',g.status+(g.sonosStatus?' · '+g.sonosStatus:'')+(g.diagnostics?' · '+g.diagnostics:'')));
 return box}
function render(s){S=s;
 $('build').textContent=s.build;$('status').textContent=s.status;
 $('toggle').textContent=s.active?'Arrêter':'Démarrer';
 if(!dragging)$('groups').replaceChildren(...s.groups.map(card));
 $('log').textContent=s.log.map(l=>l.time+' '+l.text).join('\n')}
async function refresh(){if(busy)return;busy=true;try{render(await (await fetch('/api/status')).json())}catch(e){$('status').textContent='Hors ligne'}busy=false}
refresh();setInterval(refresh,1000);
</script></body></html>
"""#
}
