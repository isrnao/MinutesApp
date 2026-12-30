const select = (s) => document.querySelector(s);
const selectAll = (s) => document.querySelectorAll(s);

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

// 質問を選ぶと、議事録の画面で答えが書いてある場所を囲む。
const questions = selectAll('.questions button');
questions.forEach((question) =>
  question.addEventListener('click', () => {
    const spot = question.dataset.spot;
    questions.forEach((el) => el.setAttribute('aria-pressed', String(el === question)));
    selectAll('[data-answer]').forEach((el) => (el.hidden = el.dataset.answer !== spot));
    select('.doc-view').dataset.view = spot;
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
const cats = selectAll('.cat-states button');
const motion = select('#cat-motion');
const reduced = window.matchMedia('(prefers-reduced-motion: reduce)');
let moving = !reduced.matches;

function setMotion(enabled) {
  moving = enabled;
  selectAll('.cat-states source').forEach((source) => {
    source.media = moving ? 'all' : 'not all';
  });
  motion.textContent = moving ? '動きを止める' : '動きを再生';
}

cats.forEach((cat) =>
  cat.addEventListener('click', () => {
    cats.forEach((el) => el.setAttribute('aria-pressed', String(el === cat)));
    select('#cat-title').textContent = cat.textContent.trim();
    select('#cat-note').textContent = cat.dataset.note;
  }),
);
motion.addEventListener('click', () => setMotion(!moving));
reduced.addEventListener('change', (event) => setMotion(!event.matches));
setMotion(moving);
motion.hidden = false;
