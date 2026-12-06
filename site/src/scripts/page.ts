// 페이지 셸 동작: 등장 모션.

/** 첫 화면 순차 등장과 스크롤 위치에 따른 그룹 등장. 숨김 상태는 html.js에서만 적용(base.css). */
export function initReveals(): void {
  const show = (element: Element): void => element.classList.add('is-visible');
  requestAnimationFrame(() => {
    document.querySelectorAll('[data-reveal-hero]').forEach(show);
    window.setTimeout(() => document.querySelectorAll('.hero-section .reveal-fade').forEach(show), 150);
    window.setTimeout(() => document.querySelectorAll('[data-reveal-device]').forEach(show), 300);
  });

  const groups = document.querySelectorAll<HTMLElement>('[data-reveal-group]');
  const revealGroup = (group: HTMLElement): void => {
    group.querySelectorAll<HTMLElement>('[data-reveal-step]').forEach((item) => {
      const step = Number(item.dataset.revealStep ?? '0');
      window.setTimeout(() => show(item), step * 40);
    });
  };
  if (!('IntersectionObserver' in window)) {
    groups.forEach(revealGroup);
    return;
  }
  const observer = new IntersectionObserver((entries) => {
    for (const entry of entries) {
      if (!entry.isIntersecting) continue;
      revealGroup(entry.target as HTMLElement);
      observer.unobserve(entry.target);
    }
  }, { threshold: 0.15 });
  groups.forEach((group) => observer.observe(group));
}
