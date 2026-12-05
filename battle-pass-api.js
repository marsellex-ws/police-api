const root='/api/portal/battle-pass/';
const writeActions=new Set(['submit','reroll','premium','claim','open','choose','review']);
const uuid=/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;
const numberId=value=>Number.isSafeInteger(value)&&value>0&&value<=2147483647;
const errors={
  PT400:'Проверьте данные операции',PT403:'Нет прав на эту операцию',
  PT404:'Запись не найдена',PT409:'Действие больше недоступно. Обновите данные пропуска.',
  PT422:'Своё задание проверяет другой администратор'
};

export async function handleBattlePass({req,res,url,identity,rpc,bodyJson,send,HttpError}){
  if(!url.pathname.startsWith(root))return false;
  const action=url.pathname.slice(root.length);
  if(req.method!=='POST'||!(writeActions.has(action)||action==='heartbeat'))throw new HttpError(404,'Действие не найдено');
  const user=await identity(req);
  if(action==='heartbeat'){
    const result=await rpc('pd_battle_pass_heartbeat',{p_login:user.login});
    res.setHeader('Cache-Control','no-store, private');
    send(res,200,result);
    return true;
  }
  if(action==='review'&&!user.is_admin)throw new HttpError(403,'Недостаточно прав');
  const input=await bodyJson(req,4500);
  if(!input||typeof input!=='object'||Array.isArray(input))throw new HttpError(400,'Проверьте данные операции');
  let data;
  if(action==='review'){
    if(!uuid.test(input.id)||!['approved','rejected'].includes(input.choice)||typeof input.revision!=='string'||
      input.revision.length>40||!Number.isFinite(Date.parse(input.revision)))throw new HttpError(400,'Выберите заявку и решение');
    const note=typeof input.note==='string'?input.note.trim().slice(0,500):'';
    if(input.choice==='rejected'&&!note)throw new HttpError(400,'Укажите причину отклонения');
    data={id:input.id,choice:input.choice,revision:input.revision,note};
  }else{
    if(!numberId(input.season))throw new HttpError(400,'Выберите сезон');
    data={season:input.season};
    if(action==='submit'||action==='reroll'){
      if(!numberId(input.slot)||input.slot>7||!numberId(input.task)||
         typeof input.day!=='string'||!/^\d{4}-\d{2}-\d{2}$/.test(input.day)||!Number.isFinite(Date.parse(input.day)))
        throw new HttpError(400,'Выберите задание');
      Object.assign(data,{slot:input.slot,task:input.task,day:input.day});
      if(action==='submit'){
        try{
          if(typeof input.evidence!=='string'||input.evidence.length>1500)throw Error();
          const proof=new URL(input.evidence);
          if(proof.protocol!=='https:'||proof.username||proof.password||proof.href.length>1500)throw Error();
          data.evidence=proof.href;
        }catch{throw new HttpError(400,'Укажите корректную HTTPS-ссылку на доказательства');}
      }
    }
    if(action==='claim'||action==='open'){
      if(!numberId(input.id))throw new HttpError(400,'Выберите награду');
      data.id=input.id;
    }
    if(action==='open'){
      if(!uuid.test(input.request))throw new HttpError(400,'Неверный номер открытия');
      data.request=input.request;
    }
    if(action==='choose'){
      if(!uuid.test(input.id)||!['coins','xp'].includes(input.choice))throw new HttpError(400,'Выберите награду');
      Object.assign(data,{id:input.id,choice:input.choice});
    }
  }
  const result=await rpc('pd_battle_pass_write',{p_login:user.login,p_action:action,p_data:data},{errors});
  res.setHeader('Cache-Control','no-store, private');
  send(res,200,result);
  return true;
}
