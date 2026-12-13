// Two sites' pictures of one page compared, in an empty page of the browser that took them.
// `a` and `again` are the same site twice: what differs between those two changes by itself (a
// clock, an animation, a random order) and is never said of `b`. Each has its picture (`png`)
// and what was on it (`look`). Answers what a person would say is different, with its place in
// both pictures, and both pictures made smaller for the report.
(async ({ a, again, b, width }) => {
  const { compared, whole, gapOf, boxOf } = differences;
  const CELL = 8;
  const open = async (png) => {
    const image = new Image();
    image.src = `data:image/png;base64,${png}`;
    await image.decode();
    const canvas = Object.assign(document.createElement("canvas"), { width: image.width, height: image.height });
    const paint = canvas.getContext("2d", { willReadFrequently: true });
    paint.drawImage(image, 0, 0);
    return { canvas, width: image.width, height: image.height, data: paint.getImageData(0, 0, image.width, image.height).data };
  };
  const [first, second, other] = await Promise.all([a.png, again.png, b.png].map(open));
  const unlike = (one, at, two, to) => Math.abs(one.data[at] - two.data[to]) > 10 || Math.abs(one.data[at + 1] - two.data[to + 1]) > 10 || Math.abs(one.data[at + 2] - two.data[to + 2]) > 10;
  const cells = { across: Math.ceil(width / CELL), down: Math.ceil(Math.max(first.height, second.height, other.height) / CELL) };
  const differing = (one, two) => {
    const found = new Uint8Array(cells.across * cells.down);
    for (let y = 0; y < Math.max(one.height, two.height); y++) {
      const row = Math.floor(y / CELL) * cells.across;
      for (let x = 0; x < width; x++) {
        const at = (y * width + x) * 4;
        if (y >= one.height || y >= two.height || unlike(one, at, two, at)) found[row + Math.floor(x / CELL)] = 1;
      }
    }
    return found;
  };
  const byItself = differing(first, second);
  const restless = compared(a.look, again.look, { width, height: first.height });
  const restlessBoxes = [...restless.gone, ...restless.come, ...restless.look.map(([was]) => was), ...restless.pairs.filter(([was, is]) => was[2] !== is[2] || was[3] !== is[3]).map(([was]) => was)].map(boxOf);
  const touch = (one, two) => one.x < two.x + two.width && two.x < one.x + one.width && one.y < two.y + two.height && two.y < one.y + one.height;
  const calm = (box) => !restlessBoxes.some((one) => touch(one, box));

  // How much of two equal boxes is different, what changes by itself left out. Exact where
  // nothing moved; a moved one lies between pixels, so it is judged by the mean of small squares.
  const share = (was, is) => {
    const moved = was.x !== is.x || was.y !== is.y;
    const step = moved ? 6 : 1;
    let [bad, all] = [0, 0];
    for (let y = 0; y + step <= was.height; y += step) for (let x = 0; x + step <= was.width; x += step) {
      const [ax, ay, bx, by] = [was.x + x, was.y + y, is.x + x, is.y + y];
      if (ax < 0 || bx < 0 || ax + step > width || bx + step > width || ay < 0 || by < 0 || ay + step > first.height || by + step > other.height) continue;
      if (byItself[Math.floor(ay / CELL) * cells.across + Math.floor(ax / CELL)]) continue;
      all++;
      if (!moved) {
        if (unlike(first, (ay * width + ax) * 4, other, (by * width + bx) * 4)) bad++;
        continue;
      }
      const sums = [0, 0, 0];
      for (let dy = 0; dy < step; dy++) for (let dx = 0; dx < step; dx++) for (let c = 0; c < 3; c++) sums[c] += first.data[((ay + dy) * width + ax + dx) * 4 + c] - other.data[((by + dy) * width + bx + dx) * 4 + c];
      if (sums.some((sum) => Math.abs(sum) > 30 * step * step)) bad++;
    }
    return all === 0 ? 0 : bad / all;
  };

  const found = compared(a.look, b.look, { width, height: Math.max(first.height, other.height) });
  const gone = found.gone.filter((one) => calm(boxOf(one)));
  const come = found.come.filter((one) => calm(boxOf(one)));
  const different = found.pairs.filter(([was, is]) => {
    if (!calm(boxOf(was))) return false;
    if (was[6] !== is[6] || Math.abs(was[4] - is[4]) > 1 || Math.abs(was[5] - is[5]) > 1) return true;
    // Beside something gone or new only the edge it shared differs.
    if ([...gone, ...come].some((one) => touch({ x: one[2] - 4, y: one[3] - 4, width: one[4] + 8, height: one[5] + 8 }, boxOf(was)))) return false;
    // Words that moved part of a pixel are drawn anew: their style above says enough.
    if (was[0] === "text" && (was[2] !== is[2] || was[3] !== is[3])) return false;
    return share(boxOf(was), boxOf(is)) > 0.01;
  });
  const said = [];
  const add = (kind, name, before, after, now) => said.push({ kind, name, before, after, now });
  // One text in the place of another: it reads differently, nothing went.
  for (const one of [...gone]) {
    if (one.count > 1 || one[0] !== "text") continue;
    const at = come.findIndex((other) => other.count === 1 && other[0] === "text" && other[6] === one[6] && Math.abs(other[2] - one[2]) < 3 && Math.abs(other[3] - one[3]) < 3);
    if (at < 0) continue;
    const [other] = come.splice(at, 1);
    gone.splice(gone.indexOf(one), 1);
    add("reads", one[1], boxOf(one), boxOf(other), other[1]);
  }
  for (const one of gone) add(one.count > 1 ? "section gone" : "gone", one[1] || one[0], boxOf(one), gapOf(boxOf(one), found.pairs));
  const back = found.pairs.map(([was, is]) => [is, was]);
  for (const one of come) add(one.count > 1 ? "section new" : "new", one[1] || one[0], gapOf(boxOf(one), back), boxOf(one));
  // All of a box looks different: the box does.
  const wasOf = new Map(different.map(([was, is]) => [is, was]));
  for (const one of whole(b.look, different.map(([, is]) => is))) {
    const inside = [...wasOf].filter(([is]) => touch(boxOf(is), boxOf(one))).map(([, was]) => boxOf(was));
    const x = Math.min(...inside.map((box) => box.x));
    const y = Math.min(...inside.map((box) => box.y));
    add("look", one[1] || one[0], { x, y, width: Math.max(...inside.map((box) => box.x + box.width)) - x, height: Math.max(...inside.map((box) => box.y + box.height)) - y }, boxOf(one));
  }

  // What is around the pieces: a border, a background, a shadow. The inner box is named, not
  // every one around it.
  const told = () => said.flatMap((one) => [one.before, one.after]).filter(Boolean);
  const numberOf = new Map(b.look.list.map((one, at) => [one, at]));
  const toOther = new Map(found.pairs.map(([was, is]) => [a.look.list.indexOf(was), numberOf.get(is)]));
  const theirs = new Map();
  for (const box of b.look.boxes) {
    const key = `${box[0]},${box[1] - 1}`;
    theirs.set(key, [...(theirs.get(key) ?? []), box]);
  }
  const order = new Map();
  const boxes = a.look.boxes.map((box) => {
    const key = `${toOther.get(box[0])},${toOther.get(box[1] - 1)}`;
    const at = order.get(key) ?? 0;
    order.set(key, at + 1);
    return [box, theirs.get(key)?.[at]];
  });
  for (const [was, is] of boxes.reverse()) {
    if (!is || is[5] === 0 || was[4] !== is[4] || was[5] !== is[5]) continue;
    const [before, after] = [boxOf(was), boxOf(is)];
    if (!calm(before) || told().some((one) => touch(one, before) || touch(one, after))) continue;
    if (share(before, after) > 0.004) add("look", was[6], before, after);
  }

  // Nothing moved and still some spot differs: something no list holds.
  const still = first.height === other.height && found.pairs.every(([was, is]) => was[3] === is[3]);
  if (still) {
    const left = differing(first, other);
    const covered = told();
    for (let at = 0; at < left.length; at++) {
      if (!left[at]) continue;
      const box = { x: (at % cells.across) * CELL, y: Math.floor(at / cells.across) * CELL, width: CELL, height: CELL };
      if (byItself[at] || !calm(box) || covered.some((one) => touch({ x: one.x - 12, y: one.y - 12, width: one.width + 24, height: one.height + 24 }, box))) left[at] = 0;
    }
    for (let at = 0; at < left.length; at++) {
      if (!left[at]) continue;
      const spot = { x1: cells.across, y1: cells.down, x2: 0, y2: 0, count: 0 };
      const next = [at];
      left[at] = 0;
      while (next.length) {
        const here = next.pop();
        const [x, y] = [here % cells.across, Math.floor(here / cells.across)];
        Object.assign(spot, { x1: Math.min(spot.x1, x), y1: Math.min(spot.y1, y), x2: Math.max(spot.x2, x), y2: Math.max(spot.y2, y), count: spot.count + 1 });
        for (let dy = -2; dy <= 2; dy++) for (let dx = -2; dx <= 2; dx++) {
          const [nx, ny] = [x + dx, y + dy];
          const to = ny * cells.across + nx;
          if (nx >= 0 && ny >= 0 && nx < cells.across && ny < cells.down && left[to]) {
            left[to] = 0;
            next.push(to);
          }
        }
      }
      const box = { x: spot.x1 * CELL, y: spot.y1 * CELL, width: (spot.x2 - spot.x1 + 1) * CELL, height: (spot.y2 - spot.y1 + 1) * CELL };
      if (spot.count > 1) add("spot", "", box, box);
    }
  }
  const small = (picture) => picture.canvas.toDataURL("image/jpeg", 0.8).split(",")[1];
  const moved = found.moved.filter(([x, y]) => x || y);
  return { said: said.slice(0, 60), more: Math.max(0, said.length - 60), moved, restless: restlessBoxes.length, before: small(first), after: small(other), heights: [first.height, other.height] };
})
