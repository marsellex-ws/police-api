import {Buffer} from 'node:buffer';
import {createHash,timingSafeEqual} from 'node:crypto';

const departments = new Set(['LSPD','SFPD','LVPD']);
const cleanName = value => value.trim().replace(/[\s_]+/gu,'_').toLowerCase();
const validNick = /^[\p{L}\p{N}_ .'()-]{2,64}$/u;
const validId = id => Number.isInteger(id) && id>=0 && id<1004;

export function matchesAhkPlayer(row) {
  return validId(row?.id) && typeof row.nickname==='string' && validNick.test(row.nickname) &&
    typeof row.observedNickname==='string' && validNick.test(row.observedNickname) &&
    cleanName(row.nickname)===cleanName(row.observedNickname);
}

export function playerDialogStatus(nickname,id,caption) {
  if (!validId(id) || typeof caption!=='string' || caption.length>256) return 'unknown';
  const match = /^(.+?)\s*\[\s*(\d{1,4})\s*\]\s*(.*)$/u.exec(caption.replace(/\{[a-f0-9]{6}(?:[a-f0-9]{2})?\}/gi,'').trim());
  if (!match || Number(match[2])!==id || cleanName(match[1])!==cleanName(nickname)) return 'unknown';
  const suffix = match[3].replace(/^VIP\b\s*/i,'');
  if (/^Отош[её]л(?:\s|$)/iu.test(suffix)) return 'afk';
  return suffix === '' ? 'active' : 'unknown';
}

export async function collectChiefOnline({req,res,supabase,rpc,bodyJson,send,HttpError}) {
  const match = /^Bearer ([0-9a-f]{64})$/.exec(req.headers.authorization||'');
  if (!match) throw new HttpError(401,'Введите ключ сборщика');
  const digest = createHash('sha256').update(match[1]).digest('hex');
  res.setHeader('Cache-Control','no-store, private');

  if (req.method==='GET') {
    const [key] = await supabase('GET','pd_chief_collector?id=eq.1&select=token_hash');
    const stored = key?.token_hash;
    if (typeof stored!=='string' || !/^[0-9a-f]{64}$/.test(stored) ||
        !timingSafeEqual(Buffer.from(stored,'hex'),Buffer.from(digest,'hex'))) {
      throw new HttpError(401,'Ключ сборщика недействителен');
    }
    const roster = await supabase('GET','pd_portal_chiefs?select=department,nickname,account_number');
    const hour = Math.floor(Date.now()/3600000);
    const rows = roster.filter(row => departments.has(row.department) &&
      /^[0-9]{1,20}$/.test(row.account_number||'') && validNick.test(row.nickname||''));
    const body = [hour,...rows.map(row=>[row.department,row.account_number,row.nickname].join('\t'))].join('\n')+'\n';
    res.writeHead(200,{'Content-Type':'text/plain; charset=utf-8','Content-Length':Buffer.byteLength(body)});
    res.end(body);
    return;
  }

  const {hour,players,source='dialog'} = await bodyJson(req,8192) || {};
  if (!Number.isSafeInteger(hour) || hour!==Math.floor(Date.now()/3600000) ||
      !Array.isArray(players) || players.length>3 || !['dialog','ahk-player-list'].includes(source)) {
    throw new HttpError(400,'Некорректная проверка онлайна');
  }
  const active = players.filter(row => departments.has(row?.department) && typeof row.account==='string' &&
    /^[0-9]{1,20}$/.test(row.account) && typeof row.nickname==='string' && validNick.test(row.nickname) &&
    (source==='ahk-player-list'
      ? matchesAhkPlayer(row)
      : playerDialogStatus(row.nickname,row.id,row.caption)==='active'));
  const credited = await rpc('pd_credit_platinum_chiefs',{
    p_token_hash:digest,p_active:active.map(({department,account,nickname})=>({department,account,nickname})),
    p_hour:new Date(hour*3600000).toISOString()
  },{errors:{PT401:'Ключ сборщика недействителен'}});
  send(res,200,{ok:true,active:active.length,credited});
}
