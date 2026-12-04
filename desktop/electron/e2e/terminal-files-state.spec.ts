import { test, expect, _electron as electron, type ElectronApplication, type Page } from '@playwright/test';
import path from 'node:path';
import fs from 'node:fs';
import os from 'node:os';

// Drive the real Electron renderer with mocked SSH/SFTP/localfs IPC handlers to
// verify that switching Files -> Terminal -> Files keeps both panes' directory
// state, listing, selection, and scroll offset without reloading `.`.
test.describe.configure({ mode: 'serial' });

let app: ElectronApplication;
let page: Page;
let userDataDir = '';

test.beforeAll(async () => {
  userDataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'tp-e2e-files-state-'));
  fs.mkdirSync(path.join(userDataDir, 'migration'));
  fs.writeFileSync(
    path.join(userDataDir, 'migration', 'state-v1.json'),
    JSON.stringify({
      version: 1,
      exportedAt: new Date().toISOString(),
      data: {
        connections: JSON.stringify([
          {
            id: 'files-host',
            name: 'Files host',
            host: 'files.invalid',
            port: 22,
            username: 'tester',
            authMethod: 'password',
            keyId: null,
            tmuxPath: null,
            group: null,
            createdAt: '2026-09-10T00:00:00Z',
            lastConnectedAt: null,
            deepLinkId: null,
          },
        ]),
      },
    }),
  );

  app = await electron.launch({
    args: [
      '--no-sandbox',
      '--disable-gpu',
      '--password-store=basic',
      `--user-data-dir=${userDataDir}`,
      path.resolve(__dirname, '../out/main.cjs'),
    ],
    env: {
      ...process.env,
      TERMIPOD_DIST: path.resolve(__dirname, '../../dist'),
      TERMIPOD_E2E: '1',
    },
  });
  page = await app.firstWindow();
  await page.waitForLoadState('domcontentloaded');

  await app.evaluate(({ ipcMain }) => {
    const state = globalThis as unknown as {
      sftpListCalls: Array<{ id: string; path: string }>;
      localListCalls: string[];
    };
    state.sftpListCalls = [];
    state.localListCalls = [];

    const manyFiles = Array.from({ length: 60 }, (_, idx) => ({
      name: `item-${String(idx + 1).padStart(2, '0')}.txt`,
      is_dir: false,
      size: 1024 + idx,
      modified_ms: 1_700_000_000_000 + idx * 1000,
      mode: 0o100644,
    }));

    const remoteTree: Record<string, Array<{ name: string; is_dir: boolean; size: number; modified_ms: number; mode: number }>> = {
      '.': [
        { name: 'workspace', is_dir: true, size: 0, modified_ms: 1_700_000_000_000, mode: 0o040755 },
        { name: 'root.txt', is_dir: false, size: 12, modified_ms: 1_700_000_000_000, mode: 0o100644 },
      ],
      './workspace': [
        { name: 'deep', is_dir: true, size: 0, modified_ms: 1_700_000_000_000, mode: 0o040755 },
      ],
      './workspace/deep': manyFiles,
    };

    const localTree: Record<string, { path: string; parent: string | null; entries: Array<{ name: string; path: string; is_dir: boolean; size: number; modified_ms: number; mode: number }>; truncated: boolean }> = {
      '/home/tester': {
        path: '/home/tester',
        parent: '/home',
        entries: [
          { name: 'downloads', path: '/home/tester/downloads', is_dir: true, size: 0, modified_ms: 1_700_000_000_000, mode: 0o040755 },
        ],
        truncated: false,
      },
      '/home/tester/downloads': {
        path: '/home/tester/downloads',
        parent: '/home/tester',
        entries: [
          { name: 'report.pdf', path: '/home/tester/downloads/report.pdf', is_dir: false, size: 4096, modified_ms: 1_700_000_000_000, mode: 0o100644 },
        ],
        truncated: false,
      },
    };

    ipcMain.removeHandler('bridge:invoke');
    ipcMain.handle('bridge:invoke', async (_event, cmd: string, args: { key?: string; id?: string; path?: string }) => {
      if (cmd === 'ssh_connect') return 's-files-1';
      if (cmd === 'ssh_close' || cmd === 'ssh_resize' || cmd === 'ssh_write') return null;
      if (cmd === 'ssh_forward_list') return [];
      if (cmd === 'sftp_list') {
        const dir = args.path ?? '.';
        state.sftpListCalls.push({ id: args.id ?? '', path: dir });
        return remoteTree[dir] ?? [];
      }
      if (cmd === 'localfs_home') return '/home/tester';
      if (cmd === 'localfs_list') {
        const dir = args.path ?? '/home/tester';
        state.localListCalls.push(dir);
        return localTree[dir] ?? { path: dir, parent: null, entries: [], truncated: false };
      }
      if (cmd === 'keychain_get') {
        return args.key === 'secretstore.v1'
          ? JSON.stringify({ 'password_files-host': 'test-password' })
          : 'test-password';
      }
      if (cmd === 'keychain_is_windows') return false;
      // Use DOM rendering, matching the macOS terminal and working without GPU.
      if (cmd === 'platform_os') return 'macos';
      return null;
    });
  });

  const dialog = page.getByRole('dialog', { name: 'Add a hub' });
  await dialog.waitFor({ state: 'visible', timeout: 10_000 }).catch(() => undefined);
  if (await dialog.isVisible()) await dialog.getByRole('button', { name: 'Close' }).click();
  await page.locator('[data-job="terminal"]').click();
  await expect(page.locator('.term-nav-quick')).toBeVisible();
});

test.afterAll(async () => {
  await app?.close();
  if (userDataDir) fs.rmSync(userDataDir, { recursive: true, force: true });
});

test('switching Files -> Terminal -> Files preserves remote/local directory, listing, selection, and scroll', async () => {
  await page.locator('.term-nav-quick').click();
  await expect(page.locator('.session-subtabs')).toBeVisible();

  // Opening Terminal must not eagerly invoke sftp_list before Files is opened.
  expect(
    await app.evaluate(() => (globalThis as unknown as { sftpListCalls: unknown[] }).sftpListCalls.length),
  ).toBe(0);

  const subtabs = page.locator('.session-subtabs');
  await subtabs.getByRole('button', { name: 'Files' }).click();

  const localPane = page.locator('.sftp-pane').nth(0);
  const remotePane = page.locator('.sftp-pane').nth(1);
  await expect(remotePane.locator('.sftp-path')).toHaveValue('.');
  await expect(remotePane.getByRole('button', { name: 'workspace' })).toBeVisible();
  await expect(localPane.locator('.sftp-path')).toHaveValue('/home/tester');

  // Navigate deeper on both panes, select a remote file, and scroll down.
  await localPane.getByRole('button', { name: 'downloads' }).dblclick();
  await expect(localPane.locator('.sftp-path')).toHaveValue('/home/tester/downloads');
  await expect(localPane.getByRole('button', { name: 'report.pdf' })).toBeVisible();

  await remotePane.getByRole('button', { name: 'workspace' }).dblclick();
  await expect(remotePane.locator('.sftp-path')).toHaveValue('./workspace');
  await remotePane.getByRole('button', { name: 'deep' }).dblclick();
  await expect(remotePane.locator('.sftp-path')).toHaveValue('./workspace/deep');
  await expect(remotePane.getByRole('button', { name: 'item-01.txt' })).toBeVisible();

  await remotePane.getByRole('button', { name: 'item-15.txt' }).click();
  await expect(remotePane.locator('.sftp-row.selected')).toContainText('item-15.txt');

  const remoteList = remotePane.locator('.sftp-list');
  const scrollBeforeSwitch = await remoteList.evaluate((el) => {
    el.scrollTop = 240;
    el.dispatchEvent(new Event('scroll'));
    return el.scrollTop;
  });
  expect(scrollBeforeSwitch).toBeGreaterThan(0);

  const sftpCountBeforeSwitch = await app.evaluate(
    () => (globalThis as unknown as { sftpListCalls: unknown[] }).sftpListCalls.length,
  );
  const localCountBeforeSwitch = await app.evaluate(
    () => (globalThis as unknown as { localListCalls: unknown[] }).localListCalls.length,
  );

  // Switch to Terminal, then to Web services, then back to Files.
  await subtabs.getByRole('button', { name: 'Terminal' }).click();
  await expect(page.locator('.sftp-panel')).toBeHidden();
  await subtabs.getByRole('button', { name: 'Web services' }).click();
  await expect(page.locator('.web-service-panel')).toBeVisible();
  await subtabs.getByRole('button', { name: 'Files' }).click();
  await expect(page.locator('.sftp-panel')).toBeVisible();

  // Both panes must retain their paths, entries, selection, and scroll offset
  // with zero redundant SFTP/localfs reload calls.
  await expect(remotePane.locator('.sftp-path')).toHaveValue('./workspace/deep');
  await expect(remotePane.locator('.sftp-row.selected')).toContainText('item-15.txt');
  await expect(localPane.locator('.sftp-path')).toHaveValue('/home/tester/downloads');
  await expect(localPane.getByRole('button', { name: 'report.pdf' })).toBeVisible();

  const restoredScrollTop = await remoteList.evaluate((el) => el.scrollTop);
  expect(restoredScrollTop).toBe(scrollBeforeSwitch);

  // Switching away to another workbench job, hiding the dock, and returning to
  // Terminal must also preserve the Files state and scroll offset.
  await page.locator('[data-job="fleet"]').click();
  await page.locator('button[title="Show / hide the terminal dock"]').click();
  await expect(page.locator('.sftp-panel')).toBeHidden();
  await page.locator('[data-job="terminal"]').click();
  await expect(page.locator('.sftp-panel')).toBeVisible();
  await expect(remotePane.locator('.sftp-path')).toHaveValue('./workspace/deep');
  await expect(remotePane.locator('.sftp-row.selected')).toContainText('item-15.txt');
  expect(await remoteList.evaluate((el) => el.scrollTop)).toBe(scrollBeforeSwitch);

  expect(
    await app.evaluate(() => (globalThis as unknown as { sftpListCalls: unknown[] }).sftpListCalls.length),
  ).toBe(sftpCountBeforeSwitch);
  expect(
    await app.evaluate(() => (globalThis as unknown as { localListCalls: unknown[] }).localListCalls.length),
  ).toBe(localCountBeforeSwitch);
});
