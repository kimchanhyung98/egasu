import assert from 'node:assert/strict';
import test from 'node:test';
import { contributePrompt } from '../src/data/contribute.ts';

test('복사 프롬프트는 게시된 contribute.txt 경로를 가리킴', () => {
  assert.equal(contributePrompt, 'Read https://egasu.chanhyung.kim/contribute.txt and follow its instructions.');
});
