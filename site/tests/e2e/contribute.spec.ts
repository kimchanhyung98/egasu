import { readFile } from 'node:fs/promises';
import { test, expect, openHome } from './fixtures';

const contributionButtonName = /^(Contribute with ai: copy prompt|Contribute: prompt)$/;

test('contribution button copies one line without a requirements field and reports clipboard success', async ({ page }) => {
  await page.addInitScript(() => {
    Object.defineProperty(navigator, 'clipboard', {
      value: {
        writeText: (value: string) => {
          Reflect.set(window, 'copiedPrompt', value);
          return new Promise<void>((resolve) => Reflect.set(window, 'finishPromptCopy', resolve));
        },
      },
    });
  });
  await openHome(page);
  await expect(page.locator('#top [data-copy-prompt]')).toHaveCount(0);
  await expect(page.locator('.hero-nav [data-copy-prompt]')).toHaveCount(1);
  await expect(page.locator('#install [data-copy-prompt]')).toHaveCount(0);
  await expect(page.locator('.hero-nav [data-download]')).toHaveCount(0);
  await expect(page.locator('[data-download]')).toHaveCount(2);
  await expect(page.locator('#contribute input, #contribute textarea')).toHaveCount(0);
  const prompt = page.locator('#join-prompt');
  const button = page.getByRole('button', { name: contributionButtonName });
  await expect(button.locator('.copy-label')).toHaveText('Contribute with ai: copy prompt');
  const narrow = page.viewportSize()!.width <= 420;
  await expect(button).toHaveAccessibleName(narrow ? 'Contribute: prompt' : 'Contribute with ai: copy prompt');
  if (narrow) {
    await expect(button.locator('.copy-label')).toBeHidden();
    await expect(button.locator('.copy-label-short')).toBeVisible();
    await expect(button.locator('.copy-label-short')).toHaveText('Contribute: prompt');
  }
  await expect(page.locator('[data-contributors], .join-info')).toHaveCount(0);
  const contributionBounds = (await button.boundingBox())!;
  // GitHub 링크는 복사 버튼 오른쪽의 아이콘이며 모든 폭에서 표시.
  const github = page.locator('.hero-nav a[href="https://github.com/kimchanhyung98/egasu"]');
  await expect(github).toBeVisible();
  await expect(github).toHaveAccessibleName('GitHub');
  const githubBounds = (await github.boundingBox())!;
  expect(githubBounds.x).toBeGreaterThan(contributionBounds.x + contributionBounds.width);
  expect(Math.abs(githubBounds.y + githubBounds.height / 2 - contributionBounds.y - contributionBounds.height / 2)).toBeLessThan(1);
  const status = page.locator('#join-copy-status');
  const value = await prompt.textContent();
  expect(value).toBe('Read https://egasu.chanhyung.kim/contribute.txt and follow its instructions.');
  await expect(prompt).toBeHidden();
  await button.focus();
  await expect(page.locator('#join-info-text code')).toHaveText(value!);
  const panelBounds = await page.locator('#join-info-text').boundingBox();
  await button.press('Enter');
  await expect(button).toBeDisabled();
  await expect(page.locator('#join-info-text')).toBeVisible();
  await expect(status).toHaveText('클릭하여 프롬프트 복사');
  await expect(page.locator('.info-check-icon')).toBeHidden();
  expect(await page.evaluate(() => Reflect.get(window, 'copiedPrompt'))).toBe(value);
  await page.evaluate(() => Reflect.get(window, 'finishPromptCopy')());
  await expect(status).toHaveText('복사했습니다');
  await expect(page.locator('#join-info-heading')).toHaveText('복사했습니다');
  await expect(page.locator('.info-check-icon')).toBeVisible();
  await expect(page.locator('.info-copy-icon')).toBeHidden();
  await expect(page.locator('#join-info-text')).toBeVisible();
  expect(await page.locator('#join-info-text').boundingBox()).toEqual(panelBounds);
  await expect(page.locator('.copy-feedback')).toBeHidden();
  await expect(button).toBeEnabled();
  await expect(button).toBeFocused();
  await expect(prompt).toBeHidden();
  await button.press('Escape');
  await expect(page.locator('#join-info-text')).toBeHidden();
  await button.evaluate((element: HTMLButtonElement) => element.blur());
  await button.focus();
  await expect(status).toHaveText('클릭하여 프롬프트 복사');
  await expect(page.locator('.info-copy-icon')).toBeVisible();
  await expect(page.locator('.info-check-icon')).toBeHidden();
});

test('only the header button and code block copy the prompt', async ({ page, isMobile }) => {
  await page.addInitScript(() => {
    Reflect.set(window, 'promptCopyCount', 0);
    Object.defineProperty(navigator, 'clipboard', { value: {
      writeText: async (value: string) => {
        Reflect.set(window, 'copiedPrompt', value);
        Reflect.set(window, 'promptCopyCount', Reflect.get(window, 'promptCopyCount') + 1);
      },
    } });
  });
  await openHome(page);
  const button = page.getByRole('button', { name: contributionButtonName });
  const panel = page.locator('#join-info-text');
  if (isMobile) await button.tap();
  else await button.hover();
  await expect(panel).toBeVisible();
  for (const selector of ['.info-heading', '.info-description']) {
    if (isMobile) await panel.locator(selector).tap();
    else await panel.locator(selector).click();
    await expect(panel).toBeVisible();
    expect(await page.evaluate(() => Reflect.get(window, 'promptCopyCount'))).toBe(0);
  }
  const padding = { position: { x: 20, y: 8 } };
  if (isMobile) await panel.locator('.info-content').tap(padding);
  else await panel.locator('.info-content').click(padding);
  await expect(panel).toBeVisible();
  expect(await page.evaluate(() => Reflect.get(window, 'promptCopyCount'))).toBe(0);
  const codeButton = panel.getByRole('button', { name: '클릭하여 프롬프트 복사', exact: true });
  if (isMobile) await codeButton.tap({ position: { x: 8, y: 8 } });
  else await codeButton.click({ position: { x: 8, y: 8 } });
  await expect(panel).toBeVisible();
  await expect(page.locator('#join-copy-status')).toHaveText('복사했습니다');
  await expect(panel.locator('.info-description')).toBeVisible();
  await expect(page.locator('.copy-feedback')).toBeHidden();
  expect(await page.evaluate(() => Reflect.get(window, 'promptCopyCount'))).toBe(1);
  expect(await page.evaluate(() => Reflect.get(window, 'copiedPrompt'))).toBe('Read https://egasu.chanhyung.kim/contribute.txt and follow its instructions.');
});

test('the code block supports keyboard navigation and copies with Enter', async ({ page, browserName }) => {
  await page.addInitScript(() => {
    Object.defineProperty(navigator, 'clipboard', { value: {
      writeText: async (value: string) => { Reflect.set(window, 'copiedPrompt', value); },
    } });
  });
  await openHome(page);
  await page.getByRole('button', { name: contributionButtonName }).focus();
  // WebKit 기본 키보드 탐색은 Option+Tab으로 버튼 포함.
  await page.keyboard.press(browserName === 'webkit' ? 'Alt+Tab' : 'Tab');
  const codeButton = page.getByRole('button', { name: '클릭하여 프롬프트 복사', exact: true });
  await expect(codeButton).toBeFocused();
  const prompt = 'Read https://egasu.chanhyung.kim/contribute.txt and follow its instructions.';
  await expect(codeButton).toHaveAccessibleDescription(`${prompt} 클릭하여 프롬프트 복사`);
  await codeButton.press('Enter');
  await expect(page.locator('#join-info-text')).toBeVisible();
  await expect(codeButton).toBeFocused();
  await expect(page.locator('#join-copy-status')).toHaveText('복사했습니다');
  expect(await page.evaluate(() => Reflect.get(window, 'copiedPrompt'))).toBe(prompt);
  await codeButton.press('Escape');
  await expect(page.locator('#join-info-text')).toBeHidden();
  await expect(page.getByRole('button', { name: contributionButtonName })).toBeFocused();
});

for (const outcome of ['success', 'failure']) {
  test(`pending copy preserves navigation focus after ${outcome}`, async ({ page, browserName }) => {
    await page.addInitScript((outcome) => {
      Object.defineProperty(navigator, 'clipboard', { value: {
        writeText: () => new Promise<void>((resolve, reject) => {
          Reflect.set(window, 'finishPromptCopy', () => outcome === 'success' ? resolve() : reject(new Error('Clipboard denied')));
        }),
      } });
    }, outcome);
    await openHome(page);
    const button = page.getByRole('button', { name: contributionButtonName });
    await button.focus();
    await button.press('Enter');
    await expect(button).toBeDisabled();
    await page.keyboard.press(browserName === 'webkit' ? 'Alt+Tab' : 'Tab');
    // 헤더 버튼 다음 초점은 오른쪽 GitHub 아이콘.
    const next = page.locator('.hero-nav-right .nav-icon');
    await expect(next).toBeFocused();
    const selection = await page.evaluate(() => window.getSelection()?.toString());
    await page.evaluate(() => Reflect.get(window, 'finishPromptCopy')());
    await expect(button).toBeEnabled();
    await expect(next).toBeFocused();
    expect(await page.evaluate(() => window.getSelection()?.toString())).toBe(selection);
    if (outcome === 'failure') await expect(page.locator('#join-prompt')).toBeVisible();
    else await expect(page.locator('#join-copy-status')).toHaveText('복사했습니다');
  });
}

test('pending copy failure preserves a selection made outside the panel', async ({ page }) => {
  await page.addInitScript(() => {
    Object.defineProperty(navigator, 'clipboard', { value: {
      writeText: () => new Promise<void>((_, reject) => {
        Reflect.set(window, 'finishPromptCopy', () => reject(new Error('Clipboard denied')));
      }),
    } });
  });
  await openHome(page);
  const button = page.getByRole('button', { name: contributionButtonName });
  await button.focus();
  await button.press('Enter');
  await expect(button).toBeDisabled();
  const heading = page.locator('#top h1');
  await page.mouse.click(6, 6);
  await heading.selectText();
  await expect(page.locator('#join-info-text')).toBeHidden();
  const selection = await page.evaluate(() => window.getSelection()?.toString());
  expect(selection?.length).toBeGreaterThan(0);
  expect(await page.evaluate(() => document.activeElement === document.body)).toBe(true);
  await page.evaluate(() => Reflect.get(window, 'finishPromptCopy')());
  await expect(button).toBeEnabled();
  await expect(page.locator('#join-prompt')).toBeVisible();
  expect(await page.evaluate(() => document.activeElement === document.body)).toBe(true);
  expect(await page.evaluate(() => window.getSelection()?.toString())).toBe(selection);
});

test('touch previews the prompt before copying and dismisses it outside the panel', async ({ page, isMobile }) => {
  test.skip(!isMobile, 'Touch interaction');
  await page.addInitScript(() => {
    Object.defineProperty(navigator, 'clipboard', { value: {
      writeText: async (value: string) => { Reflect.set(window, 'copiedPrompt', value); },
    } });
  });
  await openHome(page);
  const button = page.getByRole('button', { name: contributionButtonName });
  const tooltip = page.locator('#join-info-text');
  for (const width of [320, 360, 390, 430]) {
    await page.setViewportSize({ width, height: 740 });
    const brand = (await page.locator('.hero-nav .brand-link').boundingBox())!;
    const action = (await button.boundingBox())!;
    expect(action.x - brand.x - brand.width).toBeGreaterThanOrEqual(12);
    expect(Math.abs(action.y + action.height / 2 - brand.y - brand.height / 2)).toBeLessThan(1);
    // 소수점 배치의 부동소수점 오차 허용.
    expect(action.height).toBeGreaterThan(43.99);
    await button.tap();
    await expect(tooltip).toBeVisible();
    const bounds = (await tooltip.boundingBox())!;
    expect(bounds.x).toBeGreaterThanOrEqual(0);
    expect(bounds.x + bounds.width).toBeLessThanOrEqual(width);
    expect(await page.evaluate(() => Reflect.get(window, 'copiedPrompt'))).toBeUndefined();
    await page.touchscreen.tap(6, 6);
    await expect(tooltip).toBeHidden();
  }
  await page.setViewportSize({ width: 568, height: 240 });
  await button.tap();
  await expect(tooltip).toBeVisible();
  const bounds = (await tooltip.boundingBox())!;
  expect(bounds.y + bounds.height).toBeLessThanOrEqual(240);
  await tooltip.locator('code').tap();
  expect(await page.evaluate(() => Reflect.get(window, 'copiedPrompt'))).toBe('Read https://egasu.chanhyung.kim/contribute.txt and follow its instructions.');
  await expect(tooltip).toBeVisible();
  await expect(page.locator('#join-copy-status')).toHaveText('복사했습니다');
  await page.touchscreen.tap(6, 6);
  await expect(tooltip).toBeHidden();
  await page.evaluate(() => Reflect.deleteProperty(window, 'copiedPrompt'));
  await button.tap();
  await expect(tooltip).toBeVisible();
  expect(await page.evaluate(() => Reflect.get(window, 'copiedPrompt'))).toBeUndefined();
  await button.tap();
  await expect(tooltip).toBeVisible();
  await expect(page.locator('#join-info-heading')).toHaveText('복사했습니다');
  expect(await page.evaluate(() => Reflect.get(window, 'copiedPrompt'))).toBe('Read https://egasu.chanhyung.kim/contribute.txt and follow its instructions.');
});

for (const failure of ['denied', 'unavailable']) {
  test(`contribution prompt remains selectable when clipboard is ${failure}`, async ({ page }) => {
    await page.addInitScript((failure) => {
      Object.defineProperty(navigator, 'clipboard', {
        value: failure === 'unavailable' ? undefined : {
          writeText: async () => { throw new Error('Clipboard permission denied'); },
        },
      });
    }, failure);
    await openHome(page);
    const prompt = page.locator('#join-prompt');
    await expect(prompt).toBeHidden();
    const button = page.getByRole('button', { name: contributionButtonName });
    if (failure === 'unavailable') {
      await button.focus();
      await page.getByRole('button', { name: '클릭하여 프롬프트 복사', exact: true }).click();
    } else {
      await button.click();
    }
    await expect(page.locator('#join-copy-error')).toHaveText('복사하지 못했습니다. 아래 문장을 직접 복사해 주세요.');
    await expect(prompt).toBeVisible();
    await expect(prompt).toBeFocused();
    expect(await page.evaluate(() => window.getSelection()?.toString())).toBe(await prompt.textContent());
  });
}

test('public contribution instructions serve the current text file', async ({ request }) => {
  const response = await request.get('/contribute.txt');
  expect(response.ok()).toBe(true);
  expect(response.headers()['content-type']).toMatch(/^text\/plain/);
  const source = await readFile(new URL('../../public/contribute.txt', import.meta.url), 'utf8');
  expect(await response.text()).toBe(source);
});

test('public contribution instructions display English Markdown without encoding artifacts', async ({ page }) => {
  const source = await readFile(new URL('../../public/contribute.txt', import.meta.url), 'utf8');
  expect(source).toMatch(/^# /);
  expect(source).toMatch(/^[\x20-\x7E\n]+$/);
  await page.goto('/contribute.txt');
  expect(await page.locator('body').innerText()).toBe(source);
});

test('contribution explanation opens from the copy button on hover or focus and closes with Escape', async ({ page, isMobile }) => {
  await openHome(page);
  const button = page.getByRole('button', { name: contributionButtonName });
  const tooltip = page.locator('#join-info-text');
  await expect(tooltip).toBeHidden();
  await button.focus();
  await expect(tooltip).toBeVisible();
  await expect(tooltip.locator('code')).toHaveText('Read https://egasu.chanhyung.kim/contribute.txt and follow its instructions.');
  await expect(tooltip.locator('.info-description')).toHaveText('AI에 붙여넣으면 기능 추가부터 버그 수정, PR 생성까지 진행합니다.');
  await button.press('Escape');
  await expect(tooltip).toBeHidden();
  await button.evaluate((element: HTMLButtonElement) => element.blur());
  if (isMobile) await button.focus();
  else await button.hover();
  await expect(tooltip).toBeVisible();
  const bounds = (await tooltip.boundingBox())!;
  expect(bounds.x).toBeGreaterThanOrEqual(0);
  expect(bounds.x + bounds.width).toBeLessThanOrEqual(page.viewportSize()!.width);
  expect(bounds.y).toBeGreaterThanOrEqual(0);
  if (!isMobile) {
    await page.mouse.move(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2);
    await expect(tooltip).toBeVisible();
  }
  await page.keyboard.press('Escape');
  await expect(tooltip).toBeHidden();
});

test.describe('without JavaScript', () => {
  test.use({ javaScriptEnabled: false });
  test('the one-line prompt remains readable without JavaScript or an input field', async ({ page }) => {
    await page.goto('/');
    const prompt = page.locator('#join-prompt');
    await expect(prompt).toBeVisible();
    await expect(prompt).toHaveText('Read https://egasu.chanhyung.kim/contribute.txt and follow its instructions.');
    await expect(page.locator('#contribute input, #contribute textarea')).toHaveCount(0);
    await expect(page.locator('[data-copy-prompt]')).toHaveCount(1);
    await expect(page.locator('[data-copy-prompt]')).toBeHidden();
  });
});
