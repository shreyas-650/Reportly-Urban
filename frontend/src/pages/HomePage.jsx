import React, { useCallback, useEffect, useRef, useState } from 'react';
import { Link, useNavigate } from 'react-router-dom';
import { PlusCircle, Search, ShieldCheck, CheckCircle2, Clock, MapPinned, Building2, LocateFixed, Layers3, Camera, ClipboardList, AlertTriangle, AlertCircle, RefreshCw } from 'lucide-react';
import Button from '../components/common/Button';
import StatisticsCard from '../components/dashboard/StatisticsCard';
import IssueCategoryCard from '../components/issues/IssueCategoryCard';
import IssueCard from '../components/issues/IssueCard';
import { useAuth } from '../context/AuthContext';
import { ISSUE_CATEGORIES } from '../data/categories';
import {
  fetchPublicComplaints,
  fetchPublicStats,
  formatResolutionDuration,
  formatResolutionRate,
} from '../services/publicService';

export default function HomePage() {
  const navigate = useNavigate();
  const { isAuthenticated, isCitizen } = useAuth();
  const canReportIssue = !isAuthenticated || isCitizen;
  const canAccessCitizenDashboard = !isAuthenticated || isCitizen;

  const [publicStats, setPublicStats] = useState(null);
  const [statsLoading, setStatsLoading] = useState(true);
  const [statsError, setStatsError] = useState('');
  const statsAbortRef = useRef(null);

  const [recentComplaints, setRecentComplaints] = useState([]);
  const [recentLoading, setRecentLoading] = useState(true);
  const [recentError, setRecentError] = useState('');
  const recentAbortRef = useRef(null);

  const loadStats = useCallback(async () => {
    if (statsAbortRef.current) {
      statsAbortRef.current.abort();
    }
    const controller = new AbortController();
    statsAbortRef.current = controller;

    setStatsLoading(true);
    setStatsError('');
    try {
      const data = await fetchPublicStats({ signal: controller.signal });
      if (!controller.signal.aborted) {
        setPublicStats(data);
      }
    } catch (err) {
      if (err.name === 'AbortError') return;
      setStatsError(err.message || 'Unable to load citywide accountability metrics.');
    } finally {
      if (!controller.signal.aborted) {
        setStatsLoading(false);
      }
    }
  }, []);

  const loadRecentComplaints = useCallback(async () => {
    if (recentAbortRef.current) {
      recentAbortRef.current.abort();
    }
    const controller = new AbortController();
    recentAbortRef.current = controller;

    setRecentLoading(true);
    setRecentError('');
    try {
      const data = await fetchPublicComplaints(
        { page: 1, pageSize: 3 },
        { signal: controller.signal }
      );
      if (!controller.signal.aborted) {
        setRecentComplaints(Array.isArray(data?.items) ? data.items.slice(0, 3) : []);
      }
    } catch (err) {
      if (err.name === 'AbortError') return;
      if (err.status === 429) {
        setRecentError('Too many requests, try again shortly.');
      } else if (err.status === 503) {
        setRecentError('Public complaints service is temporarily unavailable. Please try again shortly.');
      } else {
        setRecentError(err.message || 'Unable to load recent public complaints.');
      }
    } finally {
      if (!controller.signal.aborted) {
        setRecentLoading(false);
      }
    }
  }, []);

  useEffect(() => {
    loadStats();
    loadRecentComplaints();
    return () => {
      if (statsAbortRef.current) {
        statsAbortRef.current.abort();
      }
      if (recentAbortRef.current) {
        recentAbortRef.current.abort();
      }
    };
  }, [loadStats, loadRecentComplaints]);

  const handleCategorySelect = (categoryId) => {
    navigate(`/issues?category=${categoryId}`);
  };

  return (
    <div className="portal-home max-w-7xl mx-auto px-4 sm:px-6 lg:px-8">
      <section className="city-hero" aria-labelledby="city-heading">
        <picture className="city-scene">
          <source media="(max-width: 639px)" srcSet="/civic-city-small.webp" />
          <img className="city-photo" src="/civic-city.webp" alt="" width="760" height="507" fetchPriority="high" />
        </picture>
        <div className="city-hero-copy">
          <div className="hero-context"><Building2 size={16} aria-hidden="true" /> Resident services</div>
          <h1 id="city-heading">Spot an issue? <em>Pin it here.</em></h1>
          <p>Report a problem on your street and follow the repair from submission to verification.</p>
          <div className="hero-actions">
            {canReportIssue && <Link className="hero-primary" to="/report"><PlusCircle size={18} />Start a report</Link>}
            <Link className="hero-secondary" to="/issues"><Search size={18} />Explore Issues</Link>
          </div>
        </div>
        <Link className="hero-map" to="/map"><MapPinned size={22} /><span>View issue map</span></Link>
      </section>

      <section aria-labelledby="services-heading" className="home-block service-panel">
        <div className="section-heading">
          <div>
            <h2 id="services-heading">What needs attention?</h2>
          </div>
          {canReportIssue && <Link className="section-link" to="/report"><PlusCircle size={16} />File Custom Report</Link>}
        </div>
        <div className="service-grid">
          {ISSUE_CATEGORIES.map((category) => (
            <IssueCategoryCard key={category.id} category={category} onClick={handleCategorySelect} />
          ))}
        </div>
      </section>

      <section className="home-block" aria-labelledby="stats-heading">
        <div className="section-heading">
          <div>
            <p className="section-label">Public accountability</p>
            <h2 id="stats-heading">Citywide activity</h2>
          </div>
          <Link className="section-link" to="/accountability"><Layers3 size={16} />View dashboard</Link>
        </div>
        {statsLoading && !publicStats ? (
          <div className="grid grid-cols-2 lg:grid-cols-4 gap-4 sm:gap-6" aria-busy="true">
            {[...Array(4)].map((_, idx) => (
              <div
                key={idx}
                className="bg-white rounded-2xl border border-slate-200/90 p-5 h-32 animate-pulse"
              >
                <div className="h-3 w-24 bg-slate-200 rounded mb-4" />
                <div className="h-7 w-16 bg-slate-200 rounded mb-2" />
                <div className="h-3 w-full max-w-32 bg-slate-100 rounded" />
              </div>
            ))}
          </div>
        ) : statsError && !publicStats ? (
          <div className="bg-white rounded-2xl border border-rose-200 p-5 shadow-2xs flex flex-col sm:flex-row sm:items-center justify-between gap-4">
            <div className="flex items-start gap-3">
              <AlertTriangle className="w-5 h-5 text-rose-600 shrink-0 mt-0.5" />
              <div>
                <p className="text-sm font-semibold text-slate-900">
                  Citywide statistics temporarily unavailable
                </p>
                <p className="text-xs text-slate-500 mt-0.5">{statsError}</p>
              </div>
            </div>
            <Button variant="outline" size="sm" onClick={loadStats}>
              Retry
            </Button>
          </div>
        ) : (
          <div className="space-y-3">
            <div className="grid grid-cols-2 lg:grid-cols-4 gap-4 sm:gap-6">
              <StatisticsCard
                title="Total Reports"
                value={Number(publicStats?.total ?? 0).toLocaleString()}
                subtitle="Non-rejected public reports"
                icon={ShieldCheck}
                colorScheme="blue"
              />
              <StatisticsCard
                title="Issues Resolved"
                value={Number(publicStats?.resolved ?? 0).toLocaleString()}
                subtitle="Marked resolved by municipal teams"
                icon={CheckCircle2}
                colorScheme="emerald"
                trend={
                  publicStats?.resolution_rate !== null &&
                  publicStats?.resolution_rate !== undefined
                    ? `${formatResolutionRate(publicStats.resolution_rate)} Rate`
                    : undefined
                }
              />
              <StatisticsCard
                title="Open reports"
                value={Number(publicStats?.pending ?? 0).toLocaleString()}
                subtitle={`${Number(publicStats?.overdue ?? 0).toLocaleString()} overdue (${Number(
                  publicStats?.no_deadline_count ?? 0
                ).toLocaleString()} no deadline)`}
                icon={Clock}
                colorScheme="amber"
              />
              <StatisticsCard
                title="Avg. Resolution"
                value={formatResolutionDuration(publicStats?.avg_resolution_hours)}
                subtitle="From submission to resolved"
                icon={Clock}
                colorScheme="slate"
              />
            </div>
          </div>
        )}
      </section>

      <section className="home-block" aria-labelledby="recent-heading">
        <div className="section-heading">
          <div>
            <p className="section-label">Across the wards</p>
            <h2 id="recent-heading">Recently reported issues</h2>
          </div>
          <Link className="section-link" to="/issues"><Search size={16} />View all reports</Link>
        </div>

        {recentLoading ? (
          <div className="grid grid-cols-1 md:grid-cols-3 gap-6" aria-busy="true">
            {[...Array(3)].map((_, idx) => (
              <div
                key={idx}
                className="bg-white rounded-xl border border-slate-200 p-5 h-44 animate-pulse space-y-3"
              >
                <div className="flex justify-between">
                  <div className="h-4 w-24 bg-slate-200 rounded" />
                  <div className="h-5 w-20 bg-slate-200 rounded-full" />
                </div>
                <div className="h-5 w-3/4 bg-slate-200 rounded" />
                <div className="h-4 w-1/2 bg-slate-100 rounded" />
              </div>
            ))}
          </div>
        ) : recentError ? (
          <div
            role="alert"
            className="bg-rose-50 border border-rose-200 rounded-2xl p-5 flex flex-col sm:flex-row sm:items-center justify-between gap-4"
          >
            <div className="flex items-start gap-3">
              <AlertTriangle className="w-5 h-5 text-rose-600 shrink-0 mt-0.5" />
              <div>
                <p className="text-sm font-semibold text-rose-950">
                  Unable to load recent public complaints
                </p>
                <p className="text-xs text-rose-800 mt-0.5">{recentError}</p>
              </div>
            </div>
            <Button variant="outline" size="sm" icon={RefreshCw} onClick={loadRecentComplaints}>
              Retry
            </Button>
          </div>
        ) : recentComplaints.length === 0 ? (
          <div className="bg-white rounded-2xl border border-slate-200 p-8 text-center space-y-2">
            <AlertCircle className="w-6 h-6 text-slate-500 mx-auto" />
            <p className="text-sm font-semibold text-slate-900">
              No public complaints recorded yet
            </p>
            <p className="text-xs text-slate-500">
              Reports will appear here once they are available to the public.
            </p>
          </div>
        ) : (
          <div className="grid grid-cols-1 md:grid-cols-3 gap-6">
            {recentComplaints.map((complaint) => (
              <IssueCard key={complaint.public_reference} complaint={complaint} />
            ))}
          </div>
        )}
      </section>

      <section id="how-it-works" className="home-block scroll-mt-24" aria-labelledby="how-heading">
        <div className="section-heading"><h2 id="how-heading">How reporting works</h2></div>
        <ol className="how-grid">
          {[
            [Camera, 'Report an issue', 'Share a photo and pin the location so the municipal team can find it.'],
            [ClipboardList, 'Track the response', 'Use your complaint ID to see status updates and the responsible department.'],
            [LocateFixed, 'Verify the repair', 'Review the completion photo and confirm the repair or raise a dispute.'],
          ].map(([Icon, title, description]) => (
            <li key={title}><Icon size={22} aria-hidden="true" /><div><h3>{title}</h3><p>{description}</p></div></li>
          ))}
        </ol>
        {canAccessCitizenDashboard && <Link to="/dashboard" className="section-link mt-4"><ClipboardList size={16} />Citizen Dashboard</Link>}
      </section>
    </div>
  );
}
