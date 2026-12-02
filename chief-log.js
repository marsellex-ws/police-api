import {createHash,randomBytes} from 'node:crypto';

const cities = new Map([
  ['лос сантос','LSPD'],['сан фиерро','SFPD'],['лас вентурас','LVPD']
]);
const timestamp = new Intl.DateTimeFormat('en-GB',{timeZone:'Europe/Moscow',hour:'2-digit',
  minute:'2-digit',second:'2-digit',hourCycle:'h23'});

function words(pattern) {
  return new RegExp(`(?:^|[^\\p{L}\\p{N}])(?:${pattern})(?=$|[^\\p{L}\\p{N}])`,'iu');
}
const interview = words('собеседовани[еяюи]|набор(?:а|е|у)?|дод|день открытых дверей');
const event = words('мп|мероприяти(?:е|я|ю|и|ем)|конкурс(?:а|е|у|ом)?|лекци(?:я|ю|и|е|ей)|патрул(?:ь|я|ю|е|ём|ем|ировани[еяюи]|ированием)|выставк(?:[ауие]|ой)|ride[ -–]+along');
const conducted = words('нач[а-яё]*л(?:ся|ась|ось|ись|а|и)?|начинается|начинаем|стартовал(?:а|о|и)?|продолжается|ид[её]т|проходит|проводится|проводим|провели|прош[её]л(?:а|о|и)?|заверш[её]н[аоы]?|завершил[а-яё]*|завершилось|окончен[аоы]?|закончен[аоы]?|закончил[а-яё]*|состоял(?:ся|ась|ось|ись)|подош[её]л к концу');
const eventReport = words('провод(?:ит|ят|ил[аио]?)|пров[её]л[аио]?|провед[её]н[аоы]?|стартует|стартуем');
const eventHeading = /^(?:отч[её]т\s*[:–—-]\s*)?(?:мп|мероприятие|конкурс|лекция|патруль|выставка|ride[ -–]+along)\s*[:–—-]\s*\S/iu;
const cancelled = words('отмен[её]н[аоы]?|отмена|отменил[аио]?|перенес[её]н[аоы]?|переносится|не\\s+(?:состоится|состоял(?:ся|ась|ось|ись)|начал(?:ся|ась|ось|ись)|провод(?:ится|им|ит|ят)|пров[её]л[аио]?|провед[её]н[аоы]?|прош[её]л[аио]?)');
const scheduled = words('состоится|начн[её]тся|начн[её]м|буд(?:ет|ут|ем)\\s+(?:проводить|провед[её]н[аоы]?|проходить)|планируем|запланирован[аоы]?|завтра|через\\s+\\d+');

export function parseChiefNews(line,at,now=Date.now()) {
  if (typeof line !== 'string' || line.length>850 || typeof at !== 'string') return null;
  const time = Date.parse(at);
  if (!Number.isFinite(time) || time<now-86400000 || time>now+120000) return null;
  const clean = line.replace(/\{[a-z0-9]{3,8}\}/gi,'').trim();
  const match = /^\[(\d\d:\d\d:\d\d)\]\s*\[Гос\.\s*Новости\s+Полиция\s+([^\]]+)\]\s*([^:\[\]]{2,64}):\s*(.+)$/iu.exec(clean);
  if (!match || timestamp.format(time)!==match[1]) return null;
  const department = cities.get(match[2].trim().toLowerCase().replace(/[\s\-–]+/g,' '));
  const evidence = match[4].trim();
  if (!department || cancelled.test(evidence)) return null;
  const isInterview = interview.test(evidence);
  if (isInterview) {
    if (!conducted.test(evidence)) return null;
  } else {
    if (!event.test(evidence) || scheduled.test(evidence)) return null;
    if (!conducted.test(evidence) && !eventReport.test(evidence) && !eventHeading.test(evidence)) return null;
  }
  const kind = isInterview ? 'interview' : 'event';
  return {department,author:match[3].trim(),kind,at:new Date(time).toISOString(),evidence};
}

const hash = token => createHash('sha256').update(token).digest('hex');
export async function collectChiefNews({req,res,rpc,bodyJson,send,HttpError}) {
  const match = /^Bearer ([0-9a-f]{64})$/.exec(req.headers.authorization||'');
  if (!match) throw new HttpError(401,'Введите ключ сборщика');
  const lines = (await bodyJson(req,72000))?.lines;
  if (!Array.isArray(lines) || lines.length>50) throw new HttpError(400,'Некорректная пачка журнала');
  const now=Date.now();
  const candidates = lines.map(item=>parseChiefNews(item?.line,item?.at,now)).filter(Boolean);
  const credited = await rpc('pd_ingest_chief_news',{p_token_hash:hash(match[1]),p_candidates:candidates},
    {errors:{PT401:'Ключ сборщика недействителен'}});
  res.setHeader('Cache-Control','no-store, private');
  send(res,200,{ok:true,recognized:candidates.length,credited});
}

export async function rotateChiefCollector({supabase,res,send}) {
  const key = randomBytes(32).toString('hex');
  await supabase('POST','pd_chief_collector?on_conflict=id',
    {id:1,token_hash:hash(key),created_at:new Date().toISOString()},
    {prefer:'resolution=merge-duplicates,return=minimal'});
  res.setHeader('Cache-Control','no-store, private');
  send(res,200,{ok:true,key});
}
