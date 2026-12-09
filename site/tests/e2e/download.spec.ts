import { test, expect, openHome, stableFeed, downloadURL } from './fixtures';

const oldDownloadURL = 'https://github.com/kimchanhyung98/openusage/releases/download/v0.14.3/OpenUsage-0.14.3.dmg';
const oldItem = `<item>
  <sparkle:version>1422</sparkle:version><sparkle:shortVersionString>0.14.3</sparkle:shortVersionString>
  <enclosure url="${oldDownloadURL}" length="1048576"/>
</item>`;

test('download links accept releases preserved from before the rename', async ({ page }) => {
  const feed = stableFeed.replace(/<item>[\s\S]*?<\/item>/, oldItem);
  await page.route('**/appcast.xml', (route) => route.fulfill({ contentType: 'application/xml', body: feed }));
  await openHome(page);
  await expect(page.locator('[data-download]').first()).toHaveAttribute('href', oldDownloadURL);
  await expect(page.locator('[data-release-label]')).toHaveText('v0.14.3 릴리즈');
});

test('download links select the newest release across both repository names', async ({ page }) => {
  const feed = stableFeed.replace('</channel>', `${oldItem}</channel>`);
  await page.route('**/appcast.xml', (route) => route.fulfill({ contentType: 'application/xml', body: feed }));
  await openHome(page);
  await expect(page.locator('[data-download]').first()).toHaveAttribute('href', oldDownloadURL);
});

test('download links select the latest stable release and exclude other channels', async ({ page }) => {
  const feed = stableFeed.replace('</channel>', `<item>
    <sparkle:channel>nightly</sparkle:channel><sparkle:version>9999</sparkle:version>
    <sparkle:shortVersionString>0.99.9</sparkle:shortVersionString>
    <enclosure url="https://github.com/kimchanhyung98/egasu/releases/download/nightly/egasu.dmg" length="1048576"/>
  </item></channel>`);
  await page.route('**/appcast.xml', (route) => route.fulfill({ contentType: 'application/xml', body: feed }));
  await openHome(page);
  await expect(page.locator('#install [data-release-label]')).toHaveCount(1);
  for (const link of await page.locator('[data-download]').all()) await expect(link).toHaveAttribute('href', downloadURL);
  await expect(page.locator('[data-release-label]')).toHaveText('v0.99.2 릴리즈');
});

test('closing section shows the latest version on the release link next to the DMG download', async ({ page }) => {
  await page.route('**/appcast.xml', (route) => route.fulfill({ contentType: 'application/xml', body: stableFeed }));
  await openHome(page);
  const download = page.locator('#install [data-download]');
  const releases = page.locator('#install [data-releases]');
  await expect(download).toHaveAttribute('href', downloadURL);
  // 릴리스 목록 링크는 appcast 승격 대상이 아님.
  await expect(releases).toHaveAttribute('href', 'https://github.com/kimchanhyung98/egasu/releases');
  await expect(releases).toHaveText('v0.99.2 릴리즈');
  // 조작 가능한 미리보기와 기능 시연 모두 같은 최신 정식 버전 표시.
  await expect(page.locator('[data-app-version]')).toHaveText(['egasu 0.99.2', 'egasu 0.99.2']);
  // 버전은 릴리즈 버튼에만 표시.
  await expect(page.locator('#install .closing-copy')).toHaveText('남은 한도부터 비용, 토큰, 초기화 예측까지. 여러 서비스와 계정을 메뉴 막대 한곳에서 확인하세요.');
  await expect(page.locator('#install')).not.toContainText(/v0\.99\.2(?! 릴리즈)/);
  const [first, second] = [(await download.boundingBox())!, (await releases.boundingBox())!];
  expect(second.x).toBeGreaterThan(first.x + first.width);
  expect(Math.abs(second.y - first.y)).toBeLessThan(1);
  await expect(page.locator('[data-releases]')).toHaveCount(1);
});

test('download links order promotion suffixes numerically', async ({ page }) => {
  const revisedURL = downloadURL.replace('v0.99.2', 'v0.99.3');
  const earlier = stableFeed.replace('<sparkle:version>992<', '<sparkle:version>992.2<');
  const newer = oldItem.replace('1422', '992.10').replace('>0.14.3<', '>0.99.3<').replace(oldDownloadURL, revisedURL);
  await page.route('**/appcast.xml', route => route.fulfill({
    contentType: 'application/xml', body: earlier.replace('</channel>', newer + '</channel>')
  }));
  await openHome(page);
  await expect(page.locator('[data-download]').first()).toHaveAttribute('href', revisedURL);
  await expect(page.locator('[data-release-label]')).toHaveText('v0.99.3 릴리즈');
});

for (const invalid of [
  { label: 'a malformed build suffix', build: '9999.5x', version: '0.99.9', url: downloadURL.replace('0.99.2', '0.99.9') },
  { label: 'a prerelease without a channel', build: '9999', version: '0.99.9-rc.1', url: downloadURL.replace('0.99.2', '0.99.9-rc.1') },
  { label: 'a URL escaping the release directory', build: '9999', version: '0.99.9', url: downloadURL.replace('v0.99.2/egasu.dmg', '../../../../other/repository') },
  { label: 'an old URL escaping the release directory', build: '9999', version: '0.99.9', url: oldDownloadURL.replace('v0.14.3/OpenUsage-0.14.3.dmg', '../../../../other/repository') },
]) {
  test(`download links ignore ${invalid.label}`, async ({ page }) => {
    const feed = stableFeed.replace('</channel>', `<item>
      <sparkle:version>${invalid.build}</sparkle:version><sparkle:shortVersionString>${invalid.version}</sparkle:shortVersionString>
      <enclosure url="${invalid.url}" length="1048576"/>
    </item></channel>`);
    await page.route('**/appcast.xml', (route) => route.fulfill({ contentType: 'application/xml', body: feed }));
    await openHome(page);
    await expect(page.locator('[data-release-label]')).toHaveText('v0.99.2 릴리즈');
    await expect(page.locator('[data-download]').first()).toHaveAttribute('href', downloadURL);
  });
}

for (const failure of ['http', 'xml', 'body-timeout'] as const) {
  test.describe(`unavailable feed: ${failure}`, () => {
    test.use({ expectXMLParserCsp: failure === 'xml' });
    test(`download keeps the release-page fallback after ${failure}`, async ({ page }) => {
      if (failure === 'body-timeout') {
        await page.clock.install();
        await page.addInitScript(() => {
          const original = window.fetch;
          window.fetch = (input, options) => {
            if (input !== '/appcast.xml') return original(input, options);
            return Promise.resolve(new Response(new ReadableStream({
              start(controller) {
                options?.signal?.addEventListener('abort', () => controller.error(options.signal?.reason), { once: true });
              },
            }), { headers: { 'Content-Type': 'application/xml' } }));
          };
        });
      } else {
        await page.route('**/appcast.xml', (route) => route.fulfill({ status: failure === 'http' ? 503 : 200, contentType: 'application/xml', body: '<broken' }));
      }
      const notice = page.waitForEvent('console', (message) => message.text().includes('egasu release metadata unavailable'));
      await openHome(page);
      if (failure === 'body-timeout') await page.clock.fastForward(5001);
      await notice;
      for (const link of await page.locator('[data-download]').all()) {
        await expect(link).toHaveAttribute('href', 'https://github.com/kimchanhyung98/egasu/releases/latest');
      }
      await expect(page.locator('[data-release-label]')).toHaveText('GitHub 릴리즈');
      await expect(page.locator('[data-app-version]')).toHaveText(['egasu', 'egasu']);
    });
  });
}
