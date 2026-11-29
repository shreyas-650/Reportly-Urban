import { afterEach, expect, it, vi } from 'vitest';
import { fetchPublicDashboard } from '../services/publicService';

afterEach(() => vi.unstubAllGlobals());

it('loads dashboard metrics in one request on upgraded installations', async () => {
  const data = { stats: { total: 12 }, wards: [], departments: [] };
  const fetch = vi.fn().mockResolvedValue(Response.json(data));
  vi.stubGlobal('fetch', fetch);
  expect(await fetchPublicDashboard()).toEqual(data);
  expect(fetch).toHaveBeenCalledTimes(1);
});

it.each([404, 503])('loads the existing public metrics when the combined endpoint returns %s', async (status) => {
  const responses = {
    dashboard: new Response(null, { status }),
    stats: Response.json({ total: 0 }),
    wards: Response.json([]),
    departments: Response.json([]),
  };
  const fetch = vi.fn(async url => responses[new URL(url).pathname.split('/').pop()]);
  vi.stubGlobal('fetch', fetch);
  expect(await fetchPublicDashboard()).toEqual({ stats: { total: 0 }, wards: [], departments: [] });
  expect(fetch).toHaveBeenCalledTimes(4);
});

it('respects rate limits without making more requests', async () => {
  const fetch = vi.fn().mockResolvedValue(new Response(null, { status: 429 }));
  vi.stubGlobal('fetch', fetch);
  await expect(fetchPublicDashboard()).rejects.toMatchObject({ status: 429 });
  expect(fetch).toHaveBeenCalledTimes(1);
});
