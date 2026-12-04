import { useState } from 'react';
import { useT } from '../i18n';
import { FileTransferPanel } from '../surfaces/FileTransferPanel';
import { listConnections } from '../state/connections';
import { Screen } from './Screen';
import {
  initialSessionSubView,
  selectSessionSubView,
  type SessionSubView,
} from './sessionSubView';
import { useTerminals, type TermTab } from './store';
import { WebServicePanel } from './WebServicePanel';

/// One terminal tab's content. SSH tabs keep terminal / files / web-service
/// sub-views (SFTP and local forwards ride the SSH session); local shells show
/// only the terminal. `<Screen>` mounts immediately and stays mounted across
/// sub-view switches; Files and Web services mount lazily on first visit and
/// stay mounted (CSS-hidden) so switching back to Terminal never loses the
/// remote/local directory state, listing, scroll position, or form inputs.
/// (tmux control was removed on desktop — redundant with native panes; the
/// director drives shells directly.)
///
/// Embedded agent web UIs (`kimi web`, later opencode, …) used to live here as a
/// terminal sub-tab. They moved to the assistant panel as **local-agent options**
/// (AgentCompanion, source = Local): a web-UI agent is parallel to the local
/// shell and remote SSH, not a view of a terminal session.
export function SessionView({
  tab,
  visible = true,
  onReconnect,
  reconnecting,
}: {
  tab: TermTab;
  visible?: boolean;
  onReconnect?: () => void;
  reconnecting?: boolean;
}): JSX.Element {
  const t = useT();
  const [subView, setSubView] = useState(initialSessionSubView);
  const view = subView.active;
  const setView = (next: SessionSubView): void => setSubView((current) => selectSessionSubView(current, next));
  const isSsh = tab.kind === 'ssh';
  const markActivity = useTerminals((s) => s.markActivity);
  const saved = tab.connId === undefined ? undefined : listConnections().find((connection) => connection.id === tab.connId);
  const sshHost = saved === undefined ? tab.title : `${saved.username}@${saved.host}:${saved.port}`;

  return (
    <div className="session-view">
      {isSsh && (
        <div className="session-subtabs">
          <button className={view === 'term' ? 'tab active' : 'tab'} onClick={() => setView('term')}>
            {t('term.terminal')}
          </button>
          <button className={view === 'files' ? 'tab active' : 'tab'} onClick={() => setView('files')}>
            {t('term.files')}
          </button>
          <button className={view === 'web' ? 'tab active' : 'tab'} onClick={() => setView('web')}>
            {t('term.webServices')}
          </button>
        </div>
      )}
      <div className="session-body">
        <div className={view === 'term' ? 'term-view' : 'term-view hidden'}>
          <Screen
            kind={tab.kind}
            sessionId={tab.sessionId}
            onReconnect={onReconnect}
            reconnecting={reconnecting}
            onActivity={() => markActivity(tab.id)}
          />
        </div>
        {isSsh && subView.mounted.files && (
          <div className={view === 'files' ? 'term-view' : 'term-view hidden'}>
            <FileTransferPanel sessionId={tab.sessionId} active={visible && view === 'files'} />
          </div>
        )}
        {isSsh && subView.mounted.web && (
          <div className={view === 'web' ? 'term-view' : 'term-view hidden'}>
            <WebServicePanel sessionId={tab.sessionId} sshHost={sshHost} />
          </div>
        )}
      </div>
    </div>
  );
}
