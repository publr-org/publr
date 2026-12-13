// What two looks at a page do not share, in words a person would use: read by the report's
// page and by the comparison of two sites. A look is what `pieces` (`page.js`) answers.
const differences = (() => {
  // What is on the page in one picture and not in the other, what looks different, and how far
  // the rest moved. `before.list` and `after.list`: [kind, words, x, y, width, height, look];
  // `boxes`, what is around them: [first, after the last, x, y, width, height, name].
  const compared = (earlier, later, size) => {
    const [before, after] = [earlier.list, later.list];
    const name = (one) => `${one[0]}\n${one[1]}`;
    const [pairs, gone, come] = [[], [], []];
    // What both start and end with needs no search.
    let from = 0;
    while (from < Math.min(before.length, after.length) && name(before[from]) === name(after[from])) pairs.push([before[from], after[from++]]);
    let ends = 0;
    while (ends < Math.min(before.length, after.length) - from && name(before.at(-1 - ends)) === name(after.at(-1 - ends))) ends++;
    const [a, b] = [before.slice(from, before.length - ends), after.slice(from, after.length - ends)];
    const rows = Array.from({ length: a.length + 1 }, () => new Uint16Array(b.length + 1));
    for (let i = a.length - 1; i >= 0; i--) for (let j = b.length - 1; j >= 0; j--) rows[i][j] = name(a[i]) === name(b[j]) ? rows[i + 1][j + 1] + 1 : Math.max(rows[i + 1][j], rows[i][j + 1]);
    let [i, j] = [0, 0];
    while (i < a.length || j < b.length) {
      if (i < a.length && j < b.length && name(a[i]) === name(b[j])) pairs.push([a[i++], b[j++]]);
      else if (j >= b.length || (i < a.length && rows[i + 1][j] >= rows[i][j + 1])) gone.push(a[i++]);
      else come.push(b[j++]);
    }
    for (let at = ends; at > 0; at--) pairs.push([before.at(-at), after.at(-at)]);
    // The same thing elsewhere in the page's order has moved, not gone.
    for (const one of [...gone]) {
      const at = come.findIndex((other) => name(other) === name(one));
      if (at >= 0) pairs.push([gone.splice(gone.indexOf(one), 1)[0], come.splice(at, 1)[0]]);
    }
    const seen = (one) => one[3] + one[5] > 0 && one[3] < size.height && one[2] + one[4] > 0 && one[2] < size.width;
    const shifts = new Map();
    for (const [was, is] of pairs) {
      const by = `${is[2] - was[2]},${is[3] - was[3]}`;
      if ((seen(was) || seen(is)) && (Math.abs(is[2] - was[2]) > 1 || Math.abs(is[3] - was[3]) > 1)) shifts.set(by, (shifts.get(by) ?? 0) + 1);
    }
    return { pairs, gone: whole(earlier, gone).filter(seen), come: whole(later, come).filter(seen), look: pairs.filter(([was, is]) => seen(is) && was[6] !== is[6]), moved: [...shifts].sort((a, b) => b[1] - a[1]).map(([by, count]) => [...by.split(",").map(Number), count]) };
  };
  // Everything in a box gone: the box is, and it is named once, the largest there is.
  const whole = ({ list, boxes }, some) => {
    const left = new Set(some.map((one) => list.indexOf(one)));
    const found = [];
    for (const [first, last, x, y, width, height, name] of boxes) {
      let all = left.has(first);
      for (let at = first; all && at < last; at++) all = left.has(at);
      if (!all) continue;
      // One piece alone keeps what it is, with the place and the name of the box it fills.
      const [kind, look] = last - first === 1 ? [list[first][0], list[first][6]] : ["section", ""];
      found.push(Object.assign([kind, name, x, y, width, height, look], { count: last - first }));
      for (let at = first; at < last; at++) left.delete(at);
    }
    return [...found, ...[...left].map((at) => Object.assign([...list[at]], { count: 1 }))];
  };
  // Where a piece that is gone stood, on the page as it is now: the gap between what was above
  // and below it, or beside it, and is still there. Null when neither is.
  const gapOf = (box, pairs) => {
    const near = { above: null, below: null, left: null, right: null };
    const take = (side, distance, is) => {
      if (distance >= -2 && (near[side] === null || distance < near[side].distance)) near[side] = { distance, is };
    };
    const shared = (a, b, c, d) => Math.min(b, d) - Math.max(a, c);
    for (const [was, is] of pairs) {
      const [x, y, right, bottom] = [was[2], was[3], was[2] + was[4], was[3] + was[5]];
      if (shared(x, right, box.x, box.x + box.width) > 0) {
        take("above", box.y - bottom, is);
        take("below", y - box.y - box.height, is);
      }
      if (shared(y, bottom, box.y, box.y + box.height) > Math.min(was[5], box.height) / 2) {
        take("left", box.x - right, is);
        take("right", x - box.x - box.width, is);
      }
    }
    const thick = 0;
    if (near.left && near.right && near.left.distance < 80 && near.right.distance < 200) {
      const at = near.left.is[2] + near.left.is[4] + Math.min(near.left.distance + 4, (near.right.is[2] - near.left.is[2] - near.left.is[4]) / 2);
      return { x: at, y: near.left.is[3] + near.left.is[5] / 2 - box.height / 2, width: thick, height: box.height };
    }
    if (!near.above && !near.below) return null;
    const from = near.above ? near.above.is[3] + near.above.is[5] : near.below.is[3] - 32;
    const to = near.below ? near.below.is[3] : from + 32;
    return { x: box.x, y: to > from ? Math.max(to - 24, (from + to) / 2) : to, width: box.width, height: thick };
  };
  const boxOf = (one) => ({ x: one[2], y: one[3], width: one[4], height: one[5] });

  return { compared, whole, gapOf, boxOf };
})();
