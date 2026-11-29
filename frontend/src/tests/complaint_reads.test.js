import { beforeEach, expect, it, vi } from 'vitest';
import { createClient } from '@supabase/supabase-js';
import { fetchAdminComplaintDetails, fetchAdminDepartments, isComplaintOverdue } from '../services/adminService';
import { fetchComplaintDetails } from '../services/complaintService';
import { supabase } from '../lib/supabase.js';

vi.mock('../lib/supabase.js', () => ({ supabase: { from: vi.fn() } }));

const request = vi.fn();
const client = createClient('https://test.invalid', 'test-key', {
  auth: { persistSession: false, autoRefreshToken: false },
  global: { fetch: request },
});

function reply(rows) {
  request.mockResolvedValueOnce(new Response(JSON.stringify(rows), { status: 200 }));
}

function query() {
  expect(request).toHaveBeenCalledTimes(1);
  return new URL(request.mock.calls[0][0]).searchParams;
}

beforeEach(() => {
  request.mockReset();
  supabase.from.mockImplementation((name) => client.from(name));
});

it('loads citizen notes and safe timeline together by complaint number', async () => {
  reply([{ resolution_description: 'Light replaced', history: [{ stage_title: 'Report Registered' }] }]);
  const { data, error } = await fetchComplaintDetails({
    identifier: 'RU-2026-0001',
    supabaseClient: { ...supabase, auth: { getSession: async () => ({ data: { session: { user: { id: 'citizen' } } } }) } },
  });
  expect(error).toBeNull();
  expect(data.resolution_description).toBe('Light replaced');
  expect(data.timeline[0].title).toBe('Report Registered');
  const params = query();
  expect(params.get('complaint_number')).toBe('eq.RU-2026-0001');
  expect(params.get('select')).toContain('history:complaint_timeline(');
  expect(params.get('select')).not.toContain('internal_note');
  expect(params.get('history.order')).toBe('created_at.asc,id.asc');
});

it('loads admin histories and the newest completed evidence in one request', async () => {
  const id = '11111111-1111-4111-8111-111111111111';
  reply([{ id, evidence: [{ id: 'latest' }], statusHistory: [], assignmentAudit: [] }]);
  const { data, error } = await fetchAdminComplaintDetails(id);
  expect(error).toBeNull();
  expect(data.resolutionEvidence.id).toBe('latest');
  const params = query();
  expect(params.get('id')).toBe(`eq.${id}`);
  expect(params.get('select')).toContain('statusHistory:complaint_status_history!complaint_id(');
  expect(params.get('select')).toContain('assignmentAudit:complaint_assignment_audit!complaint_id(');
  expect(params.get('evidence.upload_status')).toBe('eq.completed');
  expect(params.get('evidence.limit')).toBe('1');
  expect(params.get('evidence.order')).toBe('created_at.desc,id.desc');
});

it('uses database counts for departments and excludes closed complaints from overdue', async () => {
  reply([{ id: 'roads', allCases: [{ count: 1500 }], openCases: [{ count: 21 }], allStaff: [], activeStaff: [] }]);
  const { data, error } = await fetchAdminDepartments();
  expect(error).toBeNull();
  expect(data[0]).toMatchObject({ totalComplaints: 1500, activeComplaints: 21, totalOfficers: 0 });
  expect(query().get('openCases.status')).toBe('in.(submitted,under_review,in_progress)');
  expect(isComplaintOverdue({ status: 'not_confirmed_by_citizen', sla_deadline: '2020-01-01' })).toBe(false);
});

it('uses the citizen-safe history view when the timeline relationship is missing', async () => {
  request.mockResolvedValueOnce(Response.json({
    code: 'PGRST200', message: "Could not find a relationship between complaints and complaint_timeline",
  }, { status: 400 }));
  reply([{ id: 'c1', status: 'resolved' }]);
  reply([{ stage_title: 'Issue Resolved', status: 'resolved' }]);
  const { data, error } = await fetchComplaintDetails({
    identifier: 'RU-2026-0001',
    supabaseClient: { ...supabase, auth: { getSession: async () => ({ data: { session: { user: { id: 'citizen' } } } }) } },
  });
  expect(error).toBeNull();
  expect(data.timeline[0].title).toBe('Issue Resolved');
  const history = new URL(request.mock.calls[2][0]);
  expect(history.pathname).toBe('/rest/v1/public_complaint_history');
  expect(history.searchParams.get('complaint_id')).toBe('eq.c1');
});
