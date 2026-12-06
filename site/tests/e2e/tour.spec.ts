import { test, expect, openHome } from './fixtures';

const stages = ['menu-bar', 'dashboard', 'statistics', 'reset-watch', 'soft-limit', 'accounts'];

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
