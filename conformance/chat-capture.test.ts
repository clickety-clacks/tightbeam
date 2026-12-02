import { readFileSync } from 'node:fs';
import { describe, expect, it, vi } from 'vitest';
import { createTightbeamAdapter } from '../src/runtime';
import type { ChatTransport, ConversationPage, ConversationRecord, SessionRecord, TargetProfile } from '../src/types';
import {
  decodePublic019Message,
  decodePublic019Notice,
  decodePublic019Session,
} from '../src/public019';

const capture = JSON.parse(readFileSync(process.env.CONFORMANCE_CAPTURE_PATH!, 'utf8')) as {
  session: Record<string, unknown>;
  sessionStatus: Record<string, unknown>;
  sessionFirehose: Record<string, unknown>;
  transcriptPage: { items: Record<string, unknown>[] };
  messages: {
    item: Record<string, unknown>;
    firehose: Record<string, unknown>;
    expectedProvider: string | null;
    expectedRestProvider: string | null;
  }[];
};

describe('pinned Gateway capture compatibility', () => {
  const sessionKey = String(capture.session.sessionKey);

  it('keeps an unknown retained identity readable and preserves unavailable capability', () => {
    const session = decodePublic019Session(capture.session, sessionKey);
    expect(session.harness).toBe('Archive.Adapter+7');
    expect(session.raw).toMatchObject({
      harness: 'Archive.Adapter+7',
      provider: 'Archive.Provider/1',
      capabilities: { setHarness: { supported: false, reason: 'resident harness is not enabled' } },
    });
    expect((capture.sessionStatus.display as Record<string, unknown>).credentialKind).toBeNull();
    expect(capture.sessionStatus.runtimeStatus).toBe('unknown');
    expect(capture.sessionStatus.modelCatalog).toEqual({ available: false, models: [] });
    expect((capture.sessionStatus.capabilities as Record<string, unknown>).canChangeModel).toBe(false);
  });

  it('decodes REST and Firehose transcript items with source-backed provider identity', () => {
    const pageItems = new Map(capture.transcriptPage.items.map((item) => [item.id, item]));
    for (const { item, firehose, expectedProvider, expectedRestProvider } of capture.messages) {
      const decoded = decodePublic019Message(item, sessionKey);
      expect(decoded.raw).toEqual(item);
      expect(decoded.raw.provider ?? null).toBe(expectedProvider);
      const restItem = pageItems.get(item.id);
      expect(restItem).toEqual({ ...item, provider: expectedRestProvider });
      expect(restItem?.provider ?? null).toBe(expectedRestProvider);
      const notice = decodePublic019Notice(firehose, sessionKey);
      expect(notice.operation).toBe('upsert');
      expect((firehose.payload as Record<string, unknown>)).toEqual(item);
    }
    expect(capture.messages.map(({ item }) => item.id)).toHaveLength(new Set(capture.messages.map(({ item }) => item.id)).size);
  });

  it('accepts an unknown identity notice without invalidating the session feed', () => {
    const notice = decodePublic019Notice(capture.sessionFirehose, sessionKey);
    expect(notice.operation).toBe('session');
    if (notice.operation === 'session') {
      expect(notice.session.raw).toMatchObject({
        harness: 'Archive.Adapter+7',
        provider: 'Archive.Provider/1',
      });
    }
  });

  it('keeps captured opaque rows once across live overlap and reconnect refresh', async () => {
    const records = capture.messages.map(({ firehose }) => {
      const notice = decodePublic019Notice(firehose, sessionKey);
      expect(notice.operation).toBe('upsert');
      if (notice.operation !== 'upsert') throw new Error('capture was not a message upsert');
      return notice.record;
    });
    const target = records.find((record) => record.kind === 'message' && record.raw.harness === 'Archive.Adapter+7');
    expect(target).toBeDefined();
    const capturedSession = decodePublic019Session(capture.session, sessionKey);
    let callbacks: Parameters<ChatTransport['openChanges']>[1] | undefined;
    const page = (items: readonly ConversationRecord[]): ConversationPage => ({
      records: items,
      oldestCursor: items[0]?.id ?? null,
      newestCursor: items.length ? `after:${items.at(-1)!.seq}` : null,
      hasOlder: false,
      hasNewer: false,
      coverage: 'captured-gateway-fixture',
    });
    const transport = {
      currentIdentity: () => ({ principalKey: 'fixture', deviceId: 'fixture' }),
      inspectTarget: async () => ({ identity: 'fixture-capture', capabilities: {
        newestTail: true, stableOlderCursor: true, retainedHistoryAcrossResets: true,
        orderedTransitions: true, snapshotCoverage: true, versionedNotices: true,
        humanSendDedupe: true, authoritativeTurnProvenance: true,
      } }),
      openChanges: async (_key: string, value: Parameters<ChatTransport['openChanges']>[1]) => {
        callbacks = value;
        return { close: () => { if (callbacks === value) callbacks = undefined; } };
      },
      readSession: async () => capturedSession as SessionRecord,
      // Include the captured opaque row in the authoritative snapshot so the
      // later duplicate live notice and reconnect refresh exercise overlap.
      readTail: async () => page(records),
      readAfter: async (_key: string, cursor: string) => page(records.filter((record) => record.seq > Number(cursor.slice('after:'.length)))),
      readOlder: async () => page([]),
      proveCoverage: () => true,
      sendHuman: async () => ({ outcome: 'accepted' as const }),
    } as unknown as ChatTransport;
    const profile: TargetProfile = { identity: 'fixture-capture', label: 'captured Gateway', capabilities: {
      newestTail: true, stableOlderCursor: true, retainedHistoryAcrossResets: true,
      orderedTransitions: true, snapshotCoverage: true, versionedNotices: true,
      humanSendDedupe: true, authoritativeTurnProvenance: true,
    } };
    const runtime = createTightbeamAdapter(transport, profile).open(sessionKey);
    vi.useFakeTimers();
    try {
      await runtime.rebuild();
      for (let step = 0; step < 100 && runtime.getSnapshot().liveConnectionState !== 'connected'; step++) {
        await vi.advanceTimersByTimeAsync(50);
      }
      expect(runtime.getSnapshot().liveConnectionState).toBe('connected');
      expect(runtime.getSnapshot().records.filter((record) => record.id === target!.id)).toHaveLength(1);
      callbacks?.onNotice({ operation: 'upsert', record: target! });
      callbacks?.onDoubt('synthetic captured-feed disconnect');
      for (let step = 0; step < 100 && runtime.getSnapshot().liveConnectionState !== 'connected'; step++) {
        await vi.advanceTimersByTimeAsync(50);
      }
      expect(runtime.getSnapshot().liveConnectionState).toBe('connected');
      await runtime.rebuild({ restart: true });
      const matching = runtime.getSnapshot().records.filter((record) => record.id === target!.id);
      expect(matching).toHaveLength(1);
      expect(matching[0].kind).toBe('message');
      if (matching[0].kind === 'message') {
        expect(matching[0].raw.harness).toBe('Archive.Adapter+7');
        expect(matching[0].raw.provider).toBe('Archive.Provider/1');
      }
    } finally { runtime.dispose(); vi.useRealTimers(); }
  });
});
