const time = new Intl.DateTimeFormat('ru-RU',{timeZone:'Europe/Moscow',hour:'2-digit',minute:'2-digit',hourCycle:'h23'});
const number = new Intl.NumberFormat('ru-RU',{maximumFractionDigits:1,useGrouping:false});
const reasons = {interview:'собеседование',event:'мероприятие',online:'онлайн'};
const permanentErrors = new Map([
  [7,'У ключа сообщества нет доступа к сообщениям'],
  [15,'ВК запретил отправку сообщения'],
  [100,'ВК отклонил параметры сообщения'],
  [900,'Получатель ограничил сообщения'],
  [901,'Получатель не разрешил сообществу писать'],
  [902,'Настройки приватности получателя запрещают сообщения'],
  [917,'Сообщество не может написать получателю']
]);

export function chiefVkMessage(job) {
  const name = job.nickname.replace(/[\s_]+/g,' ').trim();
  return `${name} начислено ${number.format(job.points)} АШ за ${reasons[job.kind]} в ${time.format(new Date(job.happened_at))} МСК`;
}

export async function saveChiefVk({req,res,rpc,bodyJson,send,HttpError}) {
  const {enabled,recipients,token,version} = (await bodyJson(req,8000)) || {};
  if (typeof enabled !== 'boolean' || !Number.isInteger(version) || version<1 || version>=2147483647 ||
    !Array.isArray(recipients) || recipients.length>50 || recipients.some(id=>typeof id!=='string'||!/^[1-9][0-9]{0,14}$/.test(id)) ||
    (token!=null && (typeof token!=='string' || !/^[A-Za-z0-9_.-]{16,512}$/.test(token))))
    throw new HttpError(400,'Проверьте ключ и список получателей');
  const settings = await rpc('pd_save_chief_vk',{
    p_enabled:enabled,p_recipients:[...new Set(recipients)],p_token:token??null,p_version:version
  },{errors:{PT400:'Укажите ключ сообщества и получателей',PT409:'Настройки уже изменились. Обновите форму.'}});
  res.setHeader('Cache-Control','no-store, private');
  send(res,200,{ok:true,settings});
}

async function sendVk(job,token,fetchImpl) {
  try {
    const body = new URLSearchParams({v:'5.199',access_token:token,user_id:String(job.recipient),
      random_id:String(job.id),message:chiefVkMessage(job)});
    const response = await fetchImpl('https://api.vk.com/method/messages.send',{
      method:'POST',body,redirect:'error',signal:AbortSignal.timeout(4500)
    });
    const data = await response.json().catch(()=>null);
    const item = Array.isArray(data?.response)
      ? data.response.find(entry=>String(entry.peer_id)===String(job.recipient))
      : null;
    if (response.ok && ((Number.isInteger(data?.response) && data.response>0) ||
        (item && !item.error && (item.message_id>0 || item.conversation_message_id>0)))) return ['sent',null];
    const code = data?.error?.error_code ?? item?.error?.error_code;
    if (permanentErrors.has(code)) return ['failed',`ВК ${code} · ${permanentErrors.get(code)}`];
    return ['retry',code===5?'ВК 5 · проверьте ключ сообщества':
      Number.isInteger(code)?`ВК ${code}`:`Ответ ВК ${response.status}`];
  } catch {
    return ['retry','ВК временно недоступен'];
  }
}

export async function dispatchChiefVk({req,res,rpc,send,HttpError,fetchImpl=fetch}) {
  const match = /^Bearer ([a-f0-9]{64})$/.exec(req.headers.authorization||'');
  if (!match) throw new HttpError(401,'Требуется ключ отправки');
  const {token,jobs} = await rpc('pd_claim_chief_vk',{p_dispatch_key:match[1]},
    {errors:{PT401:'Недействительный ключ отправки'}});
  for (const [index,job] of jobs.entries()) {
    if (index>0) await new Promise(resolve=>setTimeout(resolve,350));
    const [result,error] = await sendVk(job,token,fetchImpl);
    await rpc('pd_finish_chief_vk',{p_id:job.id,p_attempt:job.attempts,p_result:result,p_error:error});
  }
  res.setHeader('Cache-Control','no-store, private');
  send(res,200,{ok:true,processed:jobs.length});
}
