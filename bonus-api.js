import {randomInt} from 'node:crypto';
import {replayRange} from './range-rules.mjs';

const keys = ['simple','bronze','silver','gold','police','mythic','epic','legendary','money','loyal'];
const statuses = ['pending','issued','void'];
const kinds = ['item','money','pardon','perk'];
const uuid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;

function positiveId(value) {
  return Number.isSafeInteger(value) && value > 0;
}

function readCatalog(items, HttpError) {
  if (!Array.isArray(items) || items.length !== keys.length) throw new HttpError(400,'Нужны настройки всех десяти кейсов');
  let total = 0;
  const cases = keys.map(key => {
    const item = items.find(row => row?.key === key);
    if (!Number.isInteger(item?.chance) || item.chance < 1 || item.chance > 90 ||
        !Array.isArray(item.prizes) || item.prizes.length > 20)
      throw new HttpError(400,'Шанс должен быть от 1 до 90%, до 20 призов на кейс');
    total += item.chance;
    const allowed = key === 'money' ? ['money'] : key === 'loyal' ? ['pardon','perk'] : kinds;
    const prizes = item.prizes.map(prize => {
      if (!allowed.includes(prize?.kind)) throw new HttpError(400,'Этот тип приза недоступен для кейса');
      const clean = {kind:prize.kind};
      if (prize.kind === 'money') {
        if (!positiveId(prize.amount) || prize.amount > 1_000_000_000) throw new HttpError(400,'Введите сумму от 1 до 1 000 000 000 вирт');
        clean.amount = prize.amount;
        clean.title = new Intl.NumberFormat('ru-RU').format(prize.amount)+' вирт.';
      } else {
        clean.title = typeof prize.title === 'string' ? prize.title.trim() : '';
        if (!clean.title || clean.title.length > 120) throw new HttpError(400,'Название приза должно содержать от 1 до 120 символов');
      }
      clean.description = typeof prize.description === 'string' ? prize.description.trim() : '';
      clean.image_url = typeof prize.image_url === 'string' ? prize.image_url.trim() : '';
      if (clean.description.length > 1000 || clean.image_url.length > 1000 ||
          (clean.image_url && !/^https:\/\/[^\s]+$/i.test(clean.image_url)))
        throw new HttpError(400,'Проверьте описание и HTTPS-ссылку на изображение');
      return clean;
    });
    return {key,chance:item.chance,prizes};
  });
  if (total !== 100) throw new HttpError(400,'Сумма шансов должна быть ровно 100%');
  return cases;
}

export async function handleBonusRequest({req,res,url,identity,rpc,supabase,bodyJson,send,HttpError}) {
  const routes = {
    '/api/portal/profile/bonus/open':'POST',
    '/api/portal/profile/bonus/seen':'POST',
    '/api/portal/profile/bonus/range/start':'POST',
    '/api/portal/profile/bonus/range/finish':'POST',
    '/api/portal/admin/bonus/config':'PUT',
    '/api/portal/admin/bonus/status':'PUT'
  };
  if (routes[url.pathname] !== req.method) return false;
  const user = await identity(req);
  if (url.pathname.startsWith('/api/portal/admin/') && !['admin','developer'].includes(user.role))
    throw new HttpError(403,'Недостаточно прав');
  const action = url.pathname.split('/').at(-1);
  res.setHeader('Cache-Control','no-store, private');

  let result;
  if (action === 'open') {
    // Divisible by 1 through 20, so selection within any case has no modulo bias.
    result = await rpc('pd_open_case',{p_login:user.login,p_roll:randomInt(100),p_prize_roll:randomInt(232792560)},
      {errors:{PT409:"Кейс уже открыт сегодня или ещё настраивается"}});
  }
  if (action === 'start') {
    result = await rpc('pd_start_prize_range',{p_login:user.login},{errors:{PT409:'В тире пока нет призов'}});
    result.remaining_ms = Math.max(0,Date.parse(result.started_at)+result.duration*1000-Date.now());
  }
  if (action === 'finish') {
    const {id,shots} = await bodyJson(req,80000);
    if (!uuid.test(id) || !Array.isArray(shots) || shots.length > 1000)
      throw new HttpError(400,'Неверный результат тира');
    const query = new URLSearchParams({select:'id,started_at,duration,speed,targets,finished',id:'eq.'+id,login:'eq.'+user.login});
    const [round] = await supabase('GET','pd_range_sessions?'+query);
    if (!round) throw new HttpError(409,'Раунд уже завершён');
    const slots = replayRange(round,shots);
    if (!slots) throw new HttpError(400,'Не удалось подтвердить попадания');
    result = await rpc('pd_finish_prize_range',{p_login:user.login,p_id:id,p_slots:slots},{errors:{PT409:'Раунд больше недоступен или ещё не завершён'}});
  }
  if (action === 'seen') {
    const {ids} = await bodyJson(req,1024);
    if (!Array.isArray(ids) || !ids.length || ids.length > 25 || !ids.every(positiveId))
      throw new HttpError(400,'Некорректные номера уведомлений');
    const filters = new URLSearchParams({login:'eq.'+user.login,id:'in.('+ids.join(',')+')',seen:'is.false'});
    await supabase('PATCH','pd_bonus_notices?'+filters,{seen:true},{prefer:'return=minimal'});
  }
  if (action === 'config') {
    const {cases,version} = await bodyJson(req,480000);
    if (!positiveId(version)) throw new HttpError(400,'Некорректная версия настроек');
    const [saved] = await supabase('PATCH','pd_case_settings?id=eq.1&version=eq.'+version,
      {cases:readCatalog(cases,HttpError),version:version+1},{prefer:'return=representation'});
    if (!saved) throw new HttpError(409,'Настройки уже изменились. Откройте раздел заново');
    result = saved;
  }
  if (action === 'status') {
    const {id,version,status} = await bodyJson(req,512);
    if (!positiveId(id) || !positiveId(version) || !statuses.includes(status))
      throw new HttpError(400,'Некорректный статус приза');
    result = await rpc('pd_bonus_status',{p_id:id,p_version:version,p_status:status,p_admin:user.login},
      {errors:{PT404:'Приз не найден',PT409:'Статус изменился. Обновите список'}});
  }
  send(res,200,{ok:true,result});
  return true;
}
