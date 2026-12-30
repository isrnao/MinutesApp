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

// 冒頭のバッジが帯の高さまで隠れたら、同じバッジの入った帯を画面の上に出す。
const dock = select('.dock');
const firstBadge = select('.offer .badge');
function setDock() {
  const stuck = firstBadge.getBoundingClientRect().bottom < 64;
  if (stuck === dock.classList.contains('stuck')) return;
  setMenu(false);
  dock.classList.toggle('stuck', stuck);
}
addEventListener('scroll', setDock, { passive: true });
addEventListener('resize', setDock);
setDock();

// 質問を選ぶと、議事録の画面で答えが書いてある場所を囲む。選んだ質問の線（site.css）が伸びきったら、次へ進む。
const ask = select('.ask');
const questions = [...selectAll('.questions button')];
function choose(question, byHand) {
  const spot = question.dataset.spot;
  select('.answers').ariaLive = byHand ? 'polite' : 'off';
  questions.forEach((el) => el.setAttribute('aria-pressed', String(el === question)));
  selectAll('[data-answer]').forEach((el) => (el.hidden = el.dataset.answer !== spot));
  select('.doc-view').dataset.view = spot;
}
questions.forEach((question, index) => {
  question.addEventListener('click', () => choose(question, true));
  question.addEventListener('animationend', () => choose(questions[(index + 1) % questions.length], false));
});
new IntersectionObserver(([entry]) => ask.classList.toggle('in-view', entry.isIntersecting)).observe(ask);

// 動画は、半分以上見えている間だけ自動で流す。手で止めたときと、OSで動きを減らしているときは流さない。
const film = select('.film');
const movie = select('.film video');
const play = select('.film-play');
let wanted = !matchMedia('(prefers-reduced-motion: reduce)').matches;
const start = () => movie.play().catch(() => {});
movie.controls = false;
play.hidden = false;
for (const type of ['play', 'pause']) {
  movie.addEventListener(type, () => {
    film.classList.toggle('playing', !movie.paused);
    play.setAttribute('aria-label', movie.paused ? 'デモを再生' : 'デモを一時停止');
  });
}
play.addEventListener('click', () => {
  wanted = movie.paused;
  if (wanted) start();
  else movie.pause();
});
new IntersectionObserver(
  ([entry]) => {
    if (!entry.isIntersecting) movie.pause();
    else if (wanted) start();
  },
  { threshold: 0.5 },
).observe(film);
select('[data-demo]').addEventListener('click', (event) => {
  if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;
  wanted = true;
  movie.currentTime = 0;
  start();
});

const cats = selectAll('.cat-states button');
cats.forEach((cat) =>
  cat.addEventListener('click', () => {
    cats.forEach((el) => el.setAttribute('aria-pressed', String(el === cat)));
    select('#cat-title').textContent = cat.textContent.trim();
    select('#cat-note').textContent = cat.dataset.note;
  }),
);
