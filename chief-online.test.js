import test from 'node:test';
import assert from 'node:assert/strict';
import {playerDialogStatus,collectChiefOnline} from './chief-online.js';

test('Platinum dialog confirms exact nickname and current game ID, independently of VIP',()=>{
  const state=title=>playerDialogStatus('Qiwi_Erinaceous',1,title);
  assert.equal(state('Qiwi Erinaceous [1]'), 'active');
  assert.equal(state('{FFFFFF}Qiwi Erinaceous [1] {33FF33}VIP'), 'active');
  assert.equal(state('Qiwi Erinaceous [1] VIP Отошёл 1ч:54м:23с'), 'afk');
  assert.equal(state('Qiwi Erinaceous [1] Отошел 2м:00с'), 'afk');
  assert.equal(state('Qiwi Erinaceous [12] VIP'), 'unknown');
  assert.equal(state('Qiwi ErinaceousX [1] VIP'), 'unknown');
  assert.equal(state('Qiwi Erinaceous [1] какой-то статус'), 'unknown');
});

test('only active, matching entries are passed to the hourly credit RPC',async()=>{
  const hour=Math.floor(Date.now()/3600000);
  const valid={department:'LVPD',account:'123',nickname:'Test Chief',id:0,caption:'Test Chief [0]'};
  const afk={...valid,department:'LSPD',caption:'Test Chief [0] Отошёл 2м'};
  let response;
  await collectChiefOnline({
    req:{method:'POST',headers:{authorization:'Bearer '+'a'.repeat(64)}},
    res:{setHeader(){}},
    bodyJson:async()=>({hour,players:[valid,afk,{...valid,id:1}]}),
    rpc:async(name,params)=>{
      assert.equal(name,'pd_credit_platinum_chiefs');
      assert.deepEqual(params.p_active,[{department:'LVPD',account:'123',nickname:'Test Chief'}]);
      assert.equal(params.p_hour,new Date(hour*3600000).toISOString());
      return 1;
    },
    send:(_res,status,value)=>{ assert.equal(status,200); response=value; }
  });
  assert.equal(response.credited,1);
});

test('AHK presence accepts ID zero only with a matching observed player name',async()=>{
  const hour=Math.floor(Date.now()/3600000);
  const player={department:'LVPD',account:'123',nickname:'Test Chief',id:0,observedNickname:'test_chief'};
  await collectChiefOnline({
    req:{method:'POST',headers:{authorization:'Bearer '+'a'.repeat(64)}},
    res:{setHeader(){}},
    bodyJson:async()=>({hour,source:'ahk-player-list',players:[
      player,{...player,department:'LSPD',id:-1},{...player,department:'SFPD',observedNickname:'Test Chief Jr'}
    ]}),
    rpc:async(name,params)=>{
      assert.equal(name,'pd_credit_platinum_chiefs');
      assert.deepEqual(params.p_active,[{department:'LVPD',account:'123',nickname:'Test Chief'}]);
      return 1;
    },
    send:(_res,status,value)=>{ assert.equal(status,200); assert.equal(value.credited,1); }
  });
});
