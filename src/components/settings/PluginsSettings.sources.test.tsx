// @vitest-environment happy-dom
import { act } from 'react';
import { createRoot, type Root } from 'react-dom/client';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

vi.mock('@tauri-apps/api/core', () => ({ invoke: vi.fn(), convertFileSrc: (p: string) => p }));
vi.mock('@tauri-apps/api/event', () => ({ listen: vi.fn(async () => () => {}) }));
vi.mock('../../stores/AppStore', () => ({
  useAppStore: (selector: (state: { addToast: () => void }) => unknown) =>
    selector({ addToast: vi.fn() }),
}));
vi.mock('../../plugins-ui/registry', () => ({ usePluginUiRegistry: () => ({ settingsPanels: {} }) }));
vi.mock('../plugins/PluginConsentModal', () => ({ default: () => null }));
vi.mock('../plugins/PluginDetailOverlay', () => ({ default: () => null }));
vi.mock('../plugins/PluginPanelRenderer', () => ({ default: () => null }));
vi.mock('../plugins/TierBadge', () => ({ default: () => null }));
vi.mock('../plugins/OfficialBadge', () => ({ default: () => null }));
vi.mock('../plugins/PluginIcon', () => ({ default: () => null }));
vi.mock('../plugins/InstalledBadge', () => ({ default: () => null }));
vi.mock('framer-motion', async () => {
  const React = await import('react');
  const passthrough = ({ children }: { children?: React.ReactNode }) =>
    React.createElement(React.Fragment, null, children);
  const motion = new Proxy({}, {
    get: () => ({ children, className }: { children?: React.ReactNode; className?: string }) =>
      React.createElement('div', { className }, children),
  });
  return { motion, AnimatePresence: passthrough };
});

import { invoke } from '@tauri-apps/api/core';
import type { IndexEntry, SourceInfo, SourceListing } from '../../types/plugins';
import PluginsSettings from './PluginsSettings';

const CLEANFEED_URL =
  'https://raw.githubusercontent.com/MrCool-888/streamnook-cleanfeed/refs/heads/main/index.json';
const cleanFeedSource: SourceInfo = {
  url: CLEANFEED_URL,
  name: 'Twitch CleanFeed by MrCool-888',
  operator: 'MrCool-888',
  fingerprint: 'pinned-key',
  official: false,
};
const cleanFeedEntry: IndexEntry = {
  id: 'community.mrcool-888.cleanfeed',
  name: 'Twitch CleanFeed',
  version: '1.2.15',
  tier: 'C',
  description: 'Clean plugin marketplace feed',
  homepage: null,
  host_min: '0.0.0',
  released_at: null,
  author: { name: 'MrCool-888', pubkey: 'pubkey' },
  artifact: { url: 'https://example.org/plugin.zip', sha256: 'hash', signature_url: 'https://example.org/plugin.sig' },
};

let host: HTMLElement;
let root: Root;

beforeEach(() => {
  vi.mocked(invoke).mockReset();
  host = document.createElement('div');
  document.body.appendChild(host);
  root = createRoot(host);
});

afterEach(() => {
  act(() => root.unmount());
  host.remove();
});

const click = (button: HTMLButtonElement | null) =>
  act(() => {
    if (!button) throw new Error('Expected button was not rendered');
    button.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
  });

const settle = () =>
  act(async () => {
    for (let i = 0; i < 6; i++) await new Promise((resolve) => setTimeout(resolve, 0));
  });

const buttonsNamed = (label: string) =>
  Array.from(host.querySelectorAll('button')).filter((button) => button.textContent?.trim() === label);

describe('PluginsSettings source recovery', () => {
  it('shows the pinned source returned for an already-saved URL even when the source snapshot is stale and installed refresh fails', async () => {
    let sourceSnapshots = 0;
    let finishSourceRefresh: (sources: SourceInfo[]) => void = () => {};
    const sourceRefresh = new Promise<SourceInfo[]>((resolve) => { finishSourceRefresh = resolve; });
    vi.mocked(invoke).mockImplementation((async (command: string) => {
      if (command === 'plugins_list') throw new Error('installed list unavailable');
      if (command === 'plugins_sources') return sourceSnapshots++ === 0 ? [] : sourceRefresh;
      if (command === 'plugins_add_source') return cleanFeedSource;
      if (command === 'plugins_browse_source') {
        return { entries: [cleanFeedEntry], unavailableHere: 0, platform: 'android-aarch64' } satisfies SourceListing;
      }
      return null;
    }) as typeof invoke);

    act(() => root.render(<PluginsSettings />));
    await settle();

    click(buttonsNamed('sources')[0] ?? null);
    expect(host.textContent).not.toContain(cleanFeedSource.name);
    click(buttonsNamed('Add a community source')[0] ?? null);

    const input = host.querySelector<HTMLInputElement>('input[aria-label="Source index URL"]');
    act(() => {
      if (!input) throw new Error('Source URL input was not rendered');
      const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value')?.set;
      setter?.call(input, CLEANFEED_URL);
      input.dispatchEvent(new Event('input', { bubbles: true }));
      input.dispatchEvent(new Event('change', { bubbles: true }));
    });
    click(buttonsNamed('Add source')[0] ?? null);
    click(buttonsNamed('Add source')[1] ?? null);
    await settle();

    expect(invoke).toHaveBeenCalledWith('plugins_add_source', { url: CLEANFEED_URL });
    expect(host.textContent).toContain(cleanFeedSource.name);
    expect(host.textContent).toContain(CLEANFEED_URL);

    await act(async () => finishSourceRefresh([cleanFeedSource]));
    click(buttonsNamed('discover')[0] ?? null);
    await settle();
    expect(host.textContent).toContain('CleanFeed');
    const cleanFeedCard = Array.from(host.querySelectorAll('button')).find((button) =>
      button.textContent?.includes('CleanFeed'),
    );
    expect(cleanFeedCard?.textContent).toContain('Get');
  });
});
