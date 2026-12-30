const select = (s) => document.querySelector(s);
const wave = select('.waveform');
for (const level of [
  1, 2, 4, 2, 5, 7, 4, 9, 5, 3, 2, 4, 3, 6, 8, 9, 4, 6, 3, 1, 3, 6, 9, 7, 4, 5, 3, 2, 4, 6, 4, 2, 3, 1,
]) {
  const bar = document.createElement('i');
  bar.style.height = level * 10 + '%';
  wave.append(bar);
}

const menu = select('#toggle');
function setMenu(open) {
  menu.setAttribute('aria-expanded', String(open));
  select('#main-nav').classList.toggle('open', open);
}
menu.addEventListener('click', () => setMenu(menu.getAttribute('aria-expanded') !== 'true'));
document.addEventListener('click', (e) => {
  if (!menu.contains(e.target)) setMenu(false);
});
document.addEventListener('keydown', (e) => {
  if (e.key === 'Escape' && menu.getAttribute('aria-expanded') === 'true') {
    setMenu(false);
    menu.focus();
  }
});

// 発言を選ぶと、同じ会議の出力（examples/weekly/sample.md）のタスクと期限の日を示す。
const fields = ['#work', '#owner', '#due', '#context'].map(select);
const tasks = [
  { day: '16', text: fields.map((el) => el.textContent) },
  {
    day: '11',
    text: [
      'サーバーラック追加の見積書を送付する',
      '原',
      '金曜（2026-12-11）',
      'ラックの追加は部長の承認待ちなので、タスクは見積書の送付だけです。',
    ],
  },
  {
    day: '31',
    text: [
      '背景写真を冬の景色に差し替える',
      '森',
      '今月末（2026-12-31）',
      '会議は12月10日なので、「今月末」に12月31日を添えています。',
    ],
  },
];
const days = document.querySelectorAll('.month td');
const choices = document.querySelectorAll('.quotes button');
choices.forEach((choice, index) =>
  choice.addEventListener('click', () => {
    choices.forEach((el) => el.setAttribute('aria-pressed', String(choice === el)));
    fields.forEach((el, i) => (el.textContent = tasks[index].text[i]));
    days.forEach((el) => el.classList.toggle('due', el.textContent === tasks[index].day));
  }),
);

// 再生前は表紙の文字に操作バーを重ねない。JS無効時は標準操作を残す。
const movie = select('#demo video');
const play = select('.film-play');
play.hidden = false;
movie.controls = false;
const startDemo = () => {
  movie.controls = true;
  movie.play().catch(() => {
    play.hidden = false;
  });
};
play.addEventListener('click', startDemo);
movie.addEventListener('play', () => {
  play.hidden = true;
});
movie.addEventListener('ended', () => {
  play.hidden = false;
});
select('[data-demo]').addEventListener('click', (event) => {
  if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;
  startDemo();
});

// 初回は picture で OS 設定に合う画像だけを読み込む。
const cats = document.querySelectorAll('.cat-states button');
const motion = select('#cat-motion');
const reduced = window.matchMedia('(prefers-reduced-motion: reduce)');
let moving = !reduced.matches;

function previewCat(cat) {
  cats.forEach((el) => el.setAttribute('aria-pressed', String(el === cat)));
  select('#cat-preview').replaceChildren(cat.querySelector('picture').cloneNode(true));
  select('#cat-title').textContent = cat.textContent.trim();
  select('#cat-note').textContent = cat.dataset.note;
}

function setMotion(enabled) {
  moving = enabled;
  document.querySelectorAll('.cat-states source, .voice source').forEach((source) => {
    source.media = moving ? 'all' : 'not all';
  });
  previewCat(select('.cat-states button[aria-pressed="true"]'));
  motion.textContent = moving ? '動きを止める' : '動きを再生';
}

cats.forEach((cat) => cat.addEventListener('click', () => previewCat(cat)));
motion.addEventListener('click', () => setMotion(!moving));
reduced.addEventListener('change', (event) => setMotion(!event.matches));
setMotion(moving);
motion.hidden = false;
