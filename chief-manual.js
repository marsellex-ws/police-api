import {createHash} from 'node:crypto';
import {parseChiefNews} from './chief-log.js';
import {matchesAhkPlayer} from './chief-online.js';

const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export async function collectChiefManual({req,res,rpc,bodyJson,send,HttpError}) {
  const match = /^Bearer ([0-9a-f]{64})$/.exec(req.headers.authorization||'');
  if (!match) throw new HttpError(401,'Введите ключ сборщика');
  const {requestId,department,account,news,player} = (await bodyJson(req,8192)) || {};
  if (typeof requestId!=='string' || !uuid.test(requestId) ||
      !['LSPD','SFPD','LVPD'].includes(department) || typeof account!=='string' || !/^[0-9]{1,20}$/.test(account) ||
      Boolean(news)===Boolean(player)) throw new HttpError(400,'Некорректная ручная команда');

  let candidate;
  if (news) {
    candidate = parseChiefNews(news.line,news.at);
    if (!candidate || candidate.department!==department) throw new HttpError(422,'Госновость не распознана');
  } else {
    if (!matchesAhkPlayer(player)) throw new HttpError(422,'Игрок не подтверждён в списке Platinum');
    candidate = {author:player.nickname,kind:'online',evidence:'Platinum [РУЧНАЯ ПРОВЕРКА] ID '+player.id};
  }

  const result = await rpc('pd_credit_manual_chief',{
    p_token_hash:createHash('sha256').update(match[1]).digest('hex'),
    p_request:requestId,p_department:department,p_account:account,p_author:candidate.author,p_kind:candidate.kind,
    p_evidence:candidate.evidence
  },{errors:{PT401:'Ключ сборщика недействителен',PT409:'Проверьте назначение шефа и номер аккаунта'}});
  res.setHeader('Cache-Control','no-store, private');
  send(res,200,{ok:true,...result});
}
