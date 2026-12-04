/// Pure state helpers for `SessionView` sub-tab switching (`term` | `files` | `web`)
/// and `FileTransferPanel` remote-listing invalidation. Kept DOM-free so `node --test`
/// can exercise every transition directly.

export type SessionSubView = 'term' | 'files' | 'web';

export interface SessionSubViewState {
  active: SessionSubView;
  mounted: Record<SessionSubView, boolean>;
}

/** Terminal mounts immediately; SSH-only sub-views mount lazily on first visit
 *  and stay mounted (CSS-hidden) for the tab's lifetime so switching back to
 *  Terminal never discards the remote/local directory state or listing. */
export function initialSessionSubView(): SessionSubViewState {
  return {
    active: 'term',
    mounted: { term: true, files: false, web: false },
  };
}

export function selectSessionSubView(
  current: SessionSubViewState,
  next: SessionSubView,
): SessionSubViewState {
  if (current.active === next && current.mounted[next]) return current;
  return {
    active: next,
    mounted: current.mounted[next] ? current.mounted : { ...current.mounted, [next]: true },
  };
}

export interface LoadedRemoteListing {
  sessionId: string;
  dir: string;
}

/** Whether `FileTransferPanel` needs to fetch `dir` over SFTP now. Returns false
 *  while the panel is CSS-hidden or when `(sessionId, dir)` is already loaded,
 *  so switching Files → Terminal → Files never resets or unnecessarily reloads
 *  the remote directory, while reconnects (`sessionId` change), directory
 *  navigation (`dir` change), and post-upload/error invalidations (`loaded = null`)
 *  still fetch as soon as the panel is visible. */
export function shouldLoadRemoteDir(params: {
  active: boolean;
  sessionId: string;
  dir: string;
  loaded: LoadedRemoteListing | null;
}): boolean {
  if (!params.active) return false;
  return params.loaded?.sessionId !== params.sessionId || params.loaded.dir !== params.dir;
}
