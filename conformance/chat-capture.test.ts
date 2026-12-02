import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';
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
});
