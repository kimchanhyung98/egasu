import { type Locator } from '@playwright/test';
import { test, expect, openHome, openSettings, openAccounts } from './fixtures';

test('panel enlargement updates all screens immediately, fits narrow screens, and survives reloads', async ({ page }) => {
  await openHome(page);
  const app = page.locator('[data-mock]');
  const wide = (page.viewportSize()?.width ?? 0) >= 1024;
  const height = (element: Locator) => element.evaluate((node) => node.getBoundingClientRect().height);
  const width = () => app.evaluate((element) => element.getBoundingClientRect().width);
  const standardWidth = await width();
  if (wide) expect(standardWidth).toBeCloseTo(340, 1);
  const dashboardFooter = app.locator('[data-scr="dashboard"] .am-foot');
  const footerHeight = await height(dashboardFooter);

  await openAccounts(page);
  const accountsBar = app.locator('[data-scr="accounts"] .am-topbar');
  const accountsBarHeight = await height(accountsBar);
  await app.getByRole('button', { name: 'Back', exact: true }).click();
  await openSettings(page);
  await app.getByRole('tab', { name: 'Display', exact: true }).click();
  const zoom = app.getByRole('switch', { name: 'Enlarge Panel', exact: true });
  const settingsBar = app.locator('[data-scr="settings"] .am-topbar');
  const settingsBarHeight = await height(settingsBar);
  const switchHeight = await height(zoom);
  await expect(zoom).not.toBeChecked();

  const expectEnlarged = async (content: Locator, standardHeight: number) => {
    await expect.poll(() => height(app)).toBeLessThanOrEqual((wide ? 560 : 420) + 1);
    if (wide) {
      await expect.poll(width).toBeCloseTo(425, 1);
      await expect.poll(() => height(content)).toBeCloseTo(standardHeight * 1.25, 1);
    }
    await expect.poll(() => app.evaluate((element) => {
      const bounds = element.getBoundingClientRect();
      return bounds.left >= -1 && bounds.right <= document.documentElement.clientWidth + 1;
    })).toBe(true);
    expect(await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth))
      .toBeLessThanOrEqual(1);
  };

  await zoom.click();
  await expect(zoom).toBeChecked();
  await expectEnlarged(settingsBar, settingsBarHeight);
  if (wide) await expect.poll(() => height(zoom)).toBeCloseTo(switchHeight * 1.25, 1);

  await app.getByRole('button', { name: 'Back', exact: true }).click();
  await expect(app).toHaveAttribute('data-screen', 'dashboard');
  await expectEnlarged(dashboardFooter, footerHeight);
  await openAccounts(page);
  await expect(app).toHaveAttribute('data-screen', 'accounts');
  await expectEnlarged(accountsBar, accountsBarHeight);

  await page.reload();
  await expect(page.locator('html')).toHaveAttribute('data-ready', '1');
  await expectEnlarged(dashboardFooter, footerHeight);
  await openSettings(page);
  await app.getByRole('tab', { name: 'Display', exact: true }).click();
  await expect(zoom).toBeChecked();
  await expectEnlarged(settingsBar, settingsBarHeight);

  if (!wide) {
    const body = app.locator('[data-scr="settings"] .am-body');
    const lastContent = body.locator('[data-settings-panel="Display"] .am-group:visible').last();
    expect(await body.evaluate((element) => element.scrollHeight - element.clientHeight)).toBeGreaterThan(1);
    await body.evaluate((element) => { element.scrollTop = element.scrollHeight; });
    await expect.poll(() => body.evaluate((element) =>
      Math.abs(element.scrollHeight - element.clientHeight - element.scrollTop))).toBeLessThanOrEqual(1);
    const lastControl = lastContent.locator('.am-item button:enabled').last();
    await expect.poll(() => lastContent.evaluate((element) => {
      const body = element.closest('.am-body')!;
      const content = element.getBoundingClientRect();
      const viewport = body.getBoundingClientRect();
      return content.bottom <= viewport.bottom + 1 && content.bottom > viewport.top;
    })).toBe(true);
    await lastControl.scrollIntoViewIfNeeded();
    await expect.poll(() => lastControl.evaluate((element) => {
      const bounds = element.getBoundingClientRect();
      const body = element.closest('.am-body')!.getBoundingClientRect();
      const target = document.elementFromPoint(bounds.left + bounds.width / 2, bounds.top + bounds.height / 2);
      return bounds.top >= body.top - 1 && bounds.bottom <= body.bottom + 1
        && target !== null && element.contains(target);
    })).toBe(true);
  }

  await zoom.click();
  await expect(zoom).not.toBeChecked();
  await expect.poll(width).toBeCloseTo(standardWidth, 1);
  if (wide) await expect.poll(() => height(settingsBar)).toBeCloseTo(settingsBarHeight, 1);
  await page.reload();
  await expect(page.locator('html')).toHaveAttribute('data-ready', '1');
  await expect.poll(width).toBeCloseTo(standardWidth, 1);
  await openSettings(page);
  await app.getByRole('tab', { name: 'Display', exact: true }).click();
  await expect(zoom).not.toBeChecked();
});
