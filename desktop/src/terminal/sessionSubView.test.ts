import assert from 'node:assert/strict';
import { test } from 'node:test';
import {
  initialSessionSubView,
  selectSessionSubView,
  shouldLoadRemoteDir,
} from './sessionSubView.ts';

test('starts on terminal without eagerly mounting files or web sub-views', () => {
  const state = initialSessionSubView();
  assert.deepEqual(state, {
    active: 'term',
    mounted: { term: true, files: false, web: false },
  });
});

test('switching files -> terminal -> files keeps files mounted so directory state survives', () => {
  const openedFiles = selectSessionSubView(initialSessionSubView(), 'files');
  assert.equal(openedFiles.active, 'files');
  assert.deepEqual(openedFiles.mounted, { term: true, files: true, web: false });

  const backToTerm = selectSessionSubView(openedFiles, 'term');
  assert.equal(backToTerm.active, 'term');
  assert.deepEqual(backToTerm.mounted, { term: true, files: true, web: false });

  const backToFiles = selectSessionSubView(backToTerm, 'files');
  assert.equal(backToFiles.active, 'files');
  assert.deepEqual(backToFiles.mounted, { term: true, files: true, web: false });
  assert.equal(selectSessionSubView(backToFiles, 'files'), backToFiles);
});

test('switching through web services preserves both files and web mounted flags', () => {
  const s1 = selectSessionSubView(initialSessionSubView(), 'files');
  const s2 = selectSessionSubView(s1, 'web');
  const s3 = selectSessionSubView(s2, 'term');
  assert.equal(s3.active, 'term');
  assert.deepEqual(s3.mounted, { term: true, files: true, web: true });
});

test('shouldLoadRemoteDir avoids reloading when returning to the same remote dir', () => {
  const loaded = { sessionId: 's1', dir: '/var/log/app' };

  assert.equal(
    shouldLoadRemoteDir({ active: true, sessionId: 's1', dir: '.', loaded: null }),
    true,
    'initial open loads remote directory',
  );
  assert.equal(
    shouldLoadRemoteDir({ active: false, sessionId: 's1', dir: '/var/log/app', loaded }),
    false,
    'hidden panel does not fetch',
  );
  assert.equal(
    shouldLoadRemoteDir({ active: true, sessionId: 's1', dir: '/var/log/app', loaded }),
    false,
    'returning to files keeps existing directory listing without refetching',
  );
  assert.equal(
    shouldLoadRemoteDir({ active: true, sessionId: 's1', dir: '/var/log/app/sub', loaded }),
    true,
    'navigating to a new directory loads it',
  );
  assert.equal(
    shouldLoadRemoteDir({ active: false, sessionId: 's2', dir: '/var/log/app', loaded }),
    false,
    'reconnect while hidden defers SFTP fetch until files becomes visible',
  );
  assert.equal(
    shouldLoadRemoteDir({ active: true, sessionId: 's2', dir: '/var/log/app', loaded }),
    true,
    'returning to files after reconnect reloads preserved dir on the new session',
  );
  assert.equal(
    shouldLoadRemoteDir({ active: true, sessionId: 's1', dir: '/var/log/app', loaded: null }),
    true,
    'returning to files after background upload or prior error reloads preserved dir',
  );
});
