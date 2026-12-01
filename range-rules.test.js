import test from 'node:test';
import assert from 'node:assert/strict';
import {replayRange,targetPosition} from './range-rules.mjs';

const round = {duration:15,speed:2.1,targets:[{slot:1,hp:1,armor:1},{slot:2,hp:1,armor:0}]};
const shot = (slot,time) => [time,...targetPosition(slot,time,round.speed)];

test('the replay awards each target once after armor and health are depleted', () => {
  assert.deepEqual(replayRange(round,[shot(1,0),shot(1,65),shot(1,130),shot(2,195)]),[1,2]);
  assert.deepEqual(replayRange(round,[shot(1,0),[65,0,0]]),[]);
});

test('the replay rejects rapid fire, invalid coordinates and shots outside the round', () => {
  for (const shots of [[shot(1,-1)],[shot(1,0),shot(1,20)],[shot(1,15000)],[[0,0,-.1]],[[0,'0',0]]])
    assert.equal(replayRange(round,shots),null);
});
