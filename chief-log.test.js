import test from 'node:test';
import assert from 'node:assert/strict';
import {parseChiefNews,collectChiefNews} from './chief-log.js';

const at='2026-12-01T13:00:17.000Z';
const now=Date.parse(at)+1000;
const line=(city,text) => '[16:00:17] [Гос.Новости Полиция '+city+'] {ffffff}Test_Chief: '+text;

test('only official police updates about an ongoing or completed activity become candidates', () => {
  for (const [city,department] of [['Лос Сантос','LSPD'],['Сан-Фиерро','SFPD'],['Лас Вентурас','LVPD']]) {
    const row=parseChiefNews(line(city,'Собеседование началось!'),at,now);
    assert.deepEqual(row,{department,author:'Test_Chief',kind:'interview',at,evidence:'Собеседование началось!'});
  }
  for (const message of ['Прямо сейчас начинается лекция','МП завершилось','Ride Along проводится','Конкурс продолжается','Выставка окончена'])
    assert.equal(parseChiefNews(line('Лос Сантос',message),at,now)?.kind,'event');
  for (const message of ['В 16:10 состоится собеседование','Конкурс отменён','Лекция не проводится','Всю смену в патруле','ДОД началось, но отменено'])
    assert.equal(parseChiefNews(line('Лос Сантос',message),at,now),null);
  assert.equal(parseChiefNews('[16:00:17] [Гос.Новости Мэрия Лос Сантос] Test: Собеседование началось',at,now),null);
  assert.equal(parseChiefNews(line('Лос Сантос','МП началось'),at,now+86400001),null);
  assert.equal(parseChiefNews(line('Лос Сантос','МП началось'),'2026-12-01T13:00:20Z',now),null);
});

test('police event reports are recognized in all three departments', () => {
  for (const [city,department] of [['Лос Сантос','LSPD'],['Сан-Фиерро','SFPD'],['Лас Вентурас','LVPD']]) {
    for (const message of [
      'МП: «Полицейские будни»',
      'Отчёт — Ride Along: 12 участников',
      'Департамент проводит лекцию.',
      'Провёл мероприятие для жителей.',
      'Выставка проведена.',
      'Завершили маршрут массовым патрулированием.',
    ]) {
      const row = parseChiefNews(line(city,message),at,now);
      assert.equal(row?.department,department,message);
      assert.equal(row?.kind,'event',message);
    }
    for (const message of [
      'МП: конкурс состоится в 18:00.',
      'Лекция пройдёт завтра.',
      'МП: выставка перенесена.',
      'Лекция не   проведена.',
      'Патруль: стартуем через 15 минут.',
    ]) assert.equal(parseChiefNews(line(city,message),at,now),null,message);
  }
});

test('collector rejects unauthorized requests and sends only a digest to the database', async () => {
  const valid='a'.repeat(64), args=[];
  const request = {
    req:{headers:{}},res:{setHeader(){}},
    bodyJson:async()=>({lines:[]}),rpc:async (...call)=>{args.push(call);return 0;},
    send:(_res,status)=>assert.equal(status,200),HttpError:class extends Error { constructor(status,message){ super(message); this.status=status; } }
  };
  await assert.rejects(collectChiefNews(request),/ключ сборщика/);
  request.req.headers.authorization='Bearer '+valid;
  await collectChiefNews(request);
  assert.equal(args[0][0],'pd_ingest_chief_news');
  assert.match(args[0][1].p_token_hash,/^[0-9a-f]{64}$/);
  assert.notEqual(args[0][1].p_token_hash,valid);
});
