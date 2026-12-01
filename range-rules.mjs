const anchors = [[.2,.23],[.75,.26],[.43,.53],[.64,.20],[.29,.68],[.79,.67],[.52,.40]];

export function targetPosition(slot, time, speed) {
  const [x,y] = anchors[slot - 1];
  const phase = slot * 1.7 + time / 1000 * speed;
  return [x + .072 * Math.sin(phase), y + .064 * Math.cos(phase * .73)];
}

export function targetHit(targets, time, speed, x, y) {
  let nearest = null;
  let distance = 1;
  for (const target of targets) {
    if (target.health <= 0) continue;
    const [cx,cy] = targetPosition(target.slot,time,speed);
    const gap = Math.hypot((cx-x)/.043,(cy-y)/.082);
    if (gap < distance) {
      nearest = target;
      distance = gap;
    }
  }
  return nearest;
}

export function replayRange(round, shots) {
  const targets = round.targets.map(target => ({...target,health:target.hp+target.armor}));
  const wins = [];
  let previous = -65;
  for (const shot of shots) {
    if (!Array.isArray(shot) || shot.length !== 3) return null;
    const [time,x,y] = shot;
    if (!Number.isInteger(time) || time-previous < 65 ||
        time >= round.duration*1000 || !Number.isFinite(x) || !Number.isFinite(y) ||
        x < 0 || x > 1 || y < 0 || y > 1) return null;
    previous = time;
    const target = targetHit(targets,time,round.speed,x,y);
    if (target && --target.health === 0) wins.push(target.slot);
  }
  return wins;
}
