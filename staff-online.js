import {createHash} from 'node:crypto';

export async function collectStaffOnline({req,res,rpc,bodyJson,send,HttpError}) {
  const match = /^Bearer ([0-9a-f]{64})$/.exec(req.headers.authorization||'');
  if (!match) throw new HttpError(401,'Введите ключ сборщика');
  const {count} = await bodyJson(req,1024) || {};
  if (!Number.isInteger(count) || count<0 || count>1004)
    throw new HttpError(400,'Некорректное число сотрудников в сети');
  await rpc('pd_record_staff_online',{
    p_token_hash:createHash('sha256').update(match[1]).digest('hex'),
    p_count:count
  },{errors:{PT401:'Ключ сборщика недействителен'}});
  res.setHeader('Cache-Control','no-store, private');
  send(res,200,{ok:true});
}
