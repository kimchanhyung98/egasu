import { test, expect, openHome } from './fixtures';

const stages = ['menu-bar', 'dashboard', 'statistics', 'reset-watch', 'soft-limit', 'accounts'];

function contrastRatio(text: string, background: string): number {
  const luminance = (rgb: string) => {
    const channels = rgb.match(/^rgb\((\d+), (\d+), (\d+)\)$/);
    if (!channels) throw new Error(`Expected an opaque RGB color, got ${rgb}`);
    const [r, g, b] = channels.slice(1).map(channel => {
      const value = Number(channel) / 255;
      return value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055) ** 2.4;
    });
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
  };
  const [dark, light] = [luminance(text), luminance(background)].sort((a, b) => a - b);
  return (light + 0.05) / (dark + 0.05);
}

test('unselected feature tabs and tour captions meet minimum text contrast', async ({ page }) => {
  await openHome(page);
  const tour = page.locator('[data-feature-tour]');
  await tour.locator('[data-tour-tab="reset-watch"]').click();
  const description = tour.locator('[data-tour-description="reset-watch"]');
  const labels = [
    tour.locator('[data-tour-tab="dashboard"][aria-selected="false"]'),
    description.locator('p:not(.tour-note)'),
    description.locator('.tour-note'),
  ];
  for (const label of labels) {
    await expect(label).toBeVisible();
    const { text, background } = await label.evaluate(element => {
      let surface = element;
      while (getComputedStyle(surface).backgroundColor === 'rgba(0, 0, 0, 0)' && surface.parentElement) {
        surface = surface.parentElement;
      }
      return { text: getComputedStyle(element).color, background: getComputedStyle(surface).backgroundColor };
    });
    expect.soft(contrastRatio(text, background), await label.innerText()).toBeGreaterThanOrEqual(4.5);
  }
});

test('Escape completes a running tour when focus remains outside the section', async ({ page }) => {
  await page.emulateMedia({ reducedMotion: 'no-preference' });
  await openHome(page);
  await page.locator('[data-tour-tab="accounts"]').click();
  await page.evaluate(() => (document.activeElement as HTMLElement)?.blur());
  await page.keyboard.press('Escape');
  await expect(page.locator('[data-feature-tour]')).toHaveAttribute('data-tour-phase', 'account-added');
});

test('all tour tabs support keyboard navigation without moving the page', async ({ page }) => {
  await openHome(page);
  const tour = page.locator('[data-feature-tour]');
  await tour.scrollIntoViewIfNeeded();
  const first = tour.locator('[data-tour-tab="menu-bar"]');
  await first.click();
  await first.focus();
  const y = await page.evaluate(() => scrollY);
  const mock = tour.locator('[data-tour-mock]');
  await expect(mock).toHaveAttribute('inert', '');
  await expect(mock).toHaveAttribute('aria-hidden', 'true');
  await expect(mock.locator('[data-dashboard-panel="Priority"] [data-line-id][data-provider="antigravity"]')).toHaveCount(0);
  for (const stage of stages) {
    if (stage !== 'menu-bar') await page.keyboard.press('ArrowRight');
    await expect(tour).toHaveAttribute('data-tour-stage', stage);
    await expect(tour.locator(`[data-tour-tab="${stage}"]`)).toBeFocused();
    await expect(tour.locator(`[data-tour-description="${stage}"]`)).toBeVisible();
    await expect(page.locator('#feature-stage')).toHaveAttribute('aria-labelledby', `tab-${stage}`);
    expect(await page.evaluate(() => scrollY)).toBe(y);
    if (['dashboard', 'statistics', 'reset-watch', 'soft-limit'].includes(stage)) {
      const allUsage = stage === 'reset-watch' || stage === 'soft-limit';
      const selected = allUsage ? 'All Usage' : 'Priority';
      const other = allUsage ? 'Priority' : 'All Usage';
      const activeTab = mock.locator(`[role="tab"][data-dashboard-tab="${selected}"]`);
      const inactiveTab = mock.locator(`[role="tab"][data-dashboard-tab="${other}"]`);
      await expect(activeTab).toHaveAttribute('aria-selected', 'true');
      await expect(activeTab).toHaveAttribute('tabindex', '0');
      await expect(inactiveTab).toHaveAttribute('aria-selected', 'false');
      await expect(inactiveTab).toHaveAttribute('tabindex', '-1');
      await expect(mock.locator(`[data-dashboard-panel="${selected}"]`)).toBeVisible();
      await expect(mock.locator(`[data-dashboard-panel="${other}"]`)).toBeHidden();
    }
  }
  await page.keyboard.press('Home');
  await expect(first).toBeFocused();
  await page.keyboard.press('End');
  await expect(tour.locator('[data-tour-tab="accounts"]')).toBeFocused();
});

test('all tour tabs switch on click without moving the page', async ({ page }) => {
  await openHome(page);
  const tour = page.locator('[data-feature-tour]');
  await tour.locator('[data-tour-tab="menu-bar"]').scrollIntoViewIfNeeded();
  const y = await page.evaluate(() => scrollY);
  for (const stage of stages) {
    const tab = tour.locator(`[data-tour-tab="${stage}"]`);
    await tab.click();
    await expect(tour).toHaveAttribute('data-tour-stage', stage);
    await expect(tab).toHaveAttribute('aria-selected', 'true');
    await expect(tour.locator(`[data-tour-description="${stage}"]`)).toBeVisible();
    await expect(page.locator('#feature-stage')).toHaveAttribute('aria-labelledby', `tab-${stage}`);
    expect(await page.evaluate(() => scrollY)).toBe(y);
  }
});

test('the tour cursor moves to the demonstrated controls', async ({ page }) => {
  test.skip((page.viewportSize()?.width ?? 0) <= 680, 'The tour cursor is hidden at 680px and below.');
  await page.emulateMedia({ reducedMotion: 'no-preference' });
  await openHome(page);
  const tour = page.locator('[data-feature-tour]');
  const cursor = tour.locator('[data-tour-cursor]');
  // 전환 중간값 대신 최종 위치를 바로 비교.
  await cursor.evaluate((element: HTMLElement) => element.style.setProperty('transition', 'none'));
  await tour.locator('[data-tour-tab="accounts"]').click();
  await expect.poll(() => cursor.evaluate((element: HTMLElement) => {
    if (!element.classList.contains('is-visible')) return 'hidden';
    const { e, f } = new DOMMatrixReadOnly(getComputedStyle(element).transform);
    const x = parseFloat(element.style.getPropertyValue('--cursor-x'));
    const y = parseFloat(element.style.getPropertyValue('--cursor-y'));
    return Math.abs(e - x) < 1 && Math.abs(f - y) < 1 ? 'at-target' : `${e},${f} -> ${x},${y}`;
  })).toBe('at-target');
});

test('the tour starts when a tall feature section fills a short viewport', async ({ page }) => {
  await page.setViewportSize({ width: 900, height: 280 });
  await openHome(page);
  const tour = page.locator('[data-feature-tour]');
  // 섹션 바로 위에서 작은 단계로 스크롤해 실제 스크롤처럼 관찰 콜백 확인.
  await tour.evaluate((element) => scrollTo(0, element.getBoundingClientRect().top + scrollY - innerHeight));
  for (let step = 0; step < 12; step += 1) {
    await page.evaluate(() => scrollBy(0, 30));
    await page.waitForTimeout(50);
  }
  await expect(tour).toHaveAttribute('data-tour-caption-visible', '');
  await expect(tour.locator('[data-tour-description="menu-bar"]')).toBeVisible();
});

test('animated account onboarding completes and interrupted tours settle cleanly', async ({ page }) => {
  await page.emulateMedia({ reducedMotion: 'no-preference' });
  await openHome(page);
  const tour = page.locator('[data-feature-tour]');
  const account = tour.locator('[data-tour-tab="accounts"]');
  await account.click();
  await expect(tour).toHaveAttribute('data-tour-phase', 'account-added', { timeout: 15_000 });
  await expect(tour.locator('[data-tour-account]')).toBeVisible();
  await expect(tour.locator('[data-tour-sheet]')).toBeHidden();
  await account.click();
  await expect(tour).toHaveAttribute('data-tour-phase', 'opening-options');
  await tour.locator('[data-tour-tab="soft-limit"]').click();
  await expect(tour).toHaveAttribute('data-tour-phase', 'soft-limit');
  await expect(tour.locator('[data-tour-sheet]')).toBeHidden();
  await account.click();
  await account.focus();
  await page.keyboard.press('Escape');
  await expect(tour).toHaveAttribute('data-tour-phase', 'account-added');
  await expect(tour.locator('[data-tour-account]')).toBeVisible();
  await expect(tour.locator('[data-tour-cursor]')).not.toHaveClass(/is-visible/);
  await expect(tour).not.toHaveAttribute('data-tour-error');
});
