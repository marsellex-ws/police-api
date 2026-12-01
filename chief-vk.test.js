import test from 'node:test';
import assert from 'node:assert/strict';
import {chiefVkMessage,dispatchChiefVk,saveChiefVk} from './chief-vk.js';

class HttpError extends Error {
  constructor(status,message) { super(message); this.status=status; }
}
const job={id:861500003,recipient:314159,nickname:'Morgan_Miller',kind:'interview',points:'7.0',
  happened_at:'2026-12-01T13:00:00Z',attempts:1};

test('chief notifications use the approved one-line Moscow format',()=>{
  assert.equal(chiefVkMessage(job),'Morgan Miller начислено 7 АШ за собеседование в 16:00 МСК');
  assert.equal(chiefVkMessage({...job,kind:'event',points:5}),'Morgan Miller начислено 5 АШ за мероприятие в 16:00 МСК');
  assert.equal(chiefVkMessage({...job,kind:'online',points:.5}),'Morgan Miller начислено 0,5 АШ за онлайн в 16:00 МСК');
});

test('dispatcher refuses anonymous requests and repeats delivery with the same VK random id',async()=>{
  const results=[];
  let responseError=true,attempt=1;
  const args={
    req:{headers:{}},res:{setHeader(){}},HttpError,send:()=>{},
    rpc:async (name,payload)=>{
      if(name==='pd_claim_chief_vk') return {token:'mock_community_key',jobs:[{...job,attempts:attempt}]};
      results.push(['finish',payload]);
    },
    fetchImpl:async (url,{body})=>{
      assert.equal(url,'https://api.vk.com/method/messages.send');
      assert.equal(body.get('user_id'),String(job.recipient));
      assert.equal(body.get('random_id'),String(job.id));
      assert.equal(body.get('message'),chiefVkMessage(job));
      results.push(['sent_id',body.get('random_id')]);
      if(responseError)throw Error('Network failed');
      return {ok:true,json:async()=>({response:[{peer_id:job.recipient,message_id:42}]})};
    }
  };
  await assert.rejects(dispatchChiefVk(args),{status:401});
  args.req.headers.authorization='Bearer '+'a'.repeat(64);
  await dispatchChiefVk(args);
  responseError=false;attempt=2;
  await dispatchChiefVk(args);
  assert.equal(results[0][1],results[2][1]);
  assert.equal(results[1][1].p_result,'retry');
  assert.equal(results[3][1].p_result,'sent');
  assert.equal(results[3][1].p_attempt,2);
});

test('admin config validates recipients before changing the queue',async()=>{
  const args={req:{},res:{setHeader(){}},HttpError,
    bodyJson:async()=>({enabled:true,recipients:['bad-id'],version:1}),
    rpc:async()=>assert.fail('invalid input reached the database')};
  await assert.rejects(saveChiefVk(args),{status:400});
});
